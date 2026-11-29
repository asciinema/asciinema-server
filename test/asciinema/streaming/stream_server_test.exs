defmodule Asciinema.Streaming.StreamServerTest do
  use Asciinema.DataCase
  use Oban.Testing, repo: Asciinema.Repo

  import Asciinema.Factory
  import Asciinema.StreamingTestHelpers

  alias Asciinema.FileStore
  alias Asciinema.Streaming
  alias Asciinema.Streaming.StreamServer
  alias Asciinema.Workers.CreateStreamRecording

  describe "recording finalization" do
    test "stages the completed capture to FileStore and enqueues CreateStreamRecording" do
      user = insert(:user, stream_recording_enabled: true)
      stream = insert(:stream, user: user, live: true, run_token: "recording-run")

      :ok =
        StreamServer.reset(
          stream.id,
          stream.run_token,
          %{time: 0, last_id: 1, term_size: {80, 24}, term_init: nil, term_theme: nil},
          "test/agent"
        )

      pid = stream_pid(stream)
      ref = Process.monitor(pid)
      :ok = StreamServer.event(stream.id, :output, %{id: 2, time: 100_000, text: "hello"})
      :ok = StreamServer.stop(stream.id, :normal)

      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000

      stream_id = stream.id
      user_id = user.id

      assert_enqueued(
        worker: CreateStreamRecording,
        args: %{user_id: user_id, stream_id: stream_id, user_agent: "test/agent"}
      )

      [job] = all_enqueued(worker: CreateStreamRecording)
      file_store_path = job.args["file_store_path"]
      assert is_binary(file_store_path)

      assert file_store_path =~
               ~r"^tmp/stream-recordings/\d{4}/\d{2}/\d{2}/#{stream_id}-.+\.cast$"

      assert file_in_store?(file_store_path)
    end
  end

  test "finish allows more than five seconds for the broadcaster to respond" do
    stream = insert(:stream, live: true, run_token: "run")
    parent = self()

    on_exit(fn ->
      if stream_pid(stream), do: StreamServer.stop(stream.id)
    end)

    producer =
      Task.async(fn ->
        :ok = StreamServer.reset(stream.id, stream.run_token, reset_args(), "agent")
        send(parent, :initialized)

        receive do
          :finish ->
            send(parent, :finishing)
            StreamServer.finish(stream.id)
        end
      end)

    assert_receive :initialized, 2_000
    pid = stream_pid(stream)
    ref = producer.ref
    :ok = :sys.suspend(pid)

    try do
      send(producer.pid, :finish)
      assert_receive :finishing
      refute_receive {^ref, _}, 5_100
    after
      :sys.resume(pid)
    end

    assert Task.await(producer) == :ok
  end

  test "an unowned server timeout leaves a newly admitted run live" do
    stream = insert(:stream, live: true, run_token: "run", offline_grace_period: 2)
    StreamServer.subscribe(stream.id, [:reset, :metadata, :end])

    on_exit(fn ->
      if stream_pid(stream), do: StreamServer.stop(stream.id)
    end)

    for token <- [nil, "invalid-run"] do
      assert {:error, :invalid_run_token} =
               StreamServer.reset(stream.id, token, reset_args(), "rejected/agent")
    end

    pid = stream_pid(stream)
    ref = Process.monitor(pid)
    assert %{live: true, run_token: "run", user_agent: nil} = Streaming.get_stream(stream.id)
    refute_receive %StreamServer.Update{}
    refute_enqueued(worker: CreateStreamRecording)

    assert {:ok, next} = Streaming.update_stream(stream, %{"live" => true})
    token = next.run_token

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 4_000
    assert %{live: true, run_token: ^token} = Streaming.get_stream(stream.id)
    refute_receive %StreamServer.Update{}

    assert :ok = StreamServer.reset(stream.id, token, reset_args(), "next/agent")
    assert_receive %StreamServer.Update{event: :reset}
    assert :ok = StreamServer.event(stream.id, :output, %{id: 2, time: 5_100_000, text: "hello"})
    assert :ok = StreamServer.stop(stream.id)
  end

  test "offline or deleted streams cannot accept a producer" do
    stream = insert(:stream, live: false, run_token: "run")
    StreamServer.subscribe(stream.id, [:reset, :metadata, :end])

    on_exit(fn ->
      if stream_pid(stream), do: StreamServer.stop(stream.id)
    end)

    assert {:error, :stream_not_found} =
             StreamServer.reset(stream.id, stream.run_token, reset_args(), "agent")

    assert :ok = StreamServer.stop(stream.id)
    Streaming.delete_stream(stream)

    assert {:error, :stream_not_found} =
             StreamServer.reset(stream.id, stream.run_token, reset_args(), "agent")

    assert stream_pid(stream) == nil
    refute_receive %StreamServer.Update{}
  end

  test "starting a server does not assign a producer or broadcast stream state" do
    stream = insert(:stream, live: true, run_token: "run")
    StreamServer.subscribe(stream.id, [:reset, :metadata, :end])

    {:ok, _pid} =
      DynamicSupervisor.start_child(
        Asciinema.Streaming.StreamSupervisor,
        {StreamServer, stream.id}
      )

    on_exit(fn ->
      if stream_pid(stream), do: StreamServer.stop(stream.id)
    end)

    StreamServer.request_info(stream.id)

    assert {:error, :ownership_lost} =
             StreamServer.event(stream.id, :output, %{id: 2, time: 5_100_000, text: "unowned"})

    assert {:error, :ownership_lost} = StreamServer.heartbeat(stream.id)
    assert {:error, :ownership_lost} = StreamServer.finish(stream.id)
    refute_receive %StreamServer.Update{}, 1_500
    assert %{live: true, last_started_at: nil, snapshot: nil} = Streaming.get_stream(stream.id)

    assert :ok = StreamServer.reset(stream.id, stream.run_token, reset_args(), "agent")
    assert :ok = StreamServer.event(stream.id, :output, %{id: 2, time: 5_100_000, text: "owned"})
  end

  test "resetting an existing server does not wait for the supervisor" do
    stream = insert(:stream, live: true, run_token: "run")
    :ok = StreamServer.reset(stream.id, stream.run_token, reset_args(), "agent")

    on_exit(fn ->
      if stream_pid(stream), do: StreamServer.stop(stream.id)
    end)

    supervisor = Asciinema.Streaming.StreamSupervisor
    :ok = :sys.suspend(supervisor)

    try do
      assert :ok = StreamServer.reset(stream.id, stream.run_token, reset_args(), "agent")
    after
      :sys.resume(supervisor)
    end
  end

  test "concurrent first resets share a broadcaster with one producer owner" do
    stream = insert(:stream, live: true, run_token: "run")
    parent = self()

    on_exit(fn ->
      if stream_pid(stream), do: StreamServer.stop(stream.id)
    end)

    producers =
      for _ <- 1..2 do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :reset ->
              assert :ok = StreamServer.reset(stream.id, stream.run_token, reset_args(), "agent")
              send(parent, {:reset, self()})
          end

          receive do
            :output ->
              StreamServer.event(stream.id, :output, %{id: 2, time: 5_100_000, text: "hello"})
          end
        end)
      end

    for %{pid: pid} <- producers, do: assert_receive({:ready, ^pid})
    for producer <- producers, do: send(producer.pid, :reset)
    for _ <- producers, do: assert_receive({:reset, _pid}, 2_000)
    for producer <- producers, do: send(producer.pid, :output)
    results = Enum.map(producers, &Task.await/1)
    assert :ok in results
    assert {:error, :ownership_lost} in results
  end

  test "concurrent rejected and valid first resets preserve admission" do
    stream = insert(:stream, live: true, run_token: "run")
    parent = self()

    on_exit(fn ->
      if stream_pid(stream), do: StreamServer.stop(stream.id)
    end)

    [rejected, valid] =
      for token <- ["invalid-run", stream.run_token] do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :reset -> StreamServer.reset(stream.id, token, reset_args(), "agent")
          end
        end)
      end

    for %{pid: pid} <- [rejected, valid], do: assert_receive({:ready, ^pid})
    for producer <- [rejected, valid], do: send(producer.pid, :reset)
    assert Task.await(rejected) == {:error, :invalid_run_token}
    assert Task.await(valid) == :ok
    assert %{live: true, run_token: "run"} = Streaming.get_stream(stream.id)

    assert :ok = StreamServer.reset(stream.id, stream.run_token, reset_args(), "agent")
    assert :ok = StreamServer.event(stream.id, :output, %{id: 2, time: 5_100_000, text: "hello"})
  end

  test "an inactivity timeout releases pending admission without revoking its token" do
    user = insert(:user, live_stream_limit: 1)
    stream = insert(:stream, user: user, live: true, run_token: "run", offline_grace_period: 1)

    StreamServer.subscribe(stream.id, :end)
    :ok = StreamServer.reset(stream.id, stream.run_token, reset_args(), "agent")

    assert {:ok, next} = Streaming.update_stream(stream, %{"live" => true})

    assert_receive %StreamServer.Update{event: :end}, 2_000
    assert %{live: false, run_token: token} = await_offline(stream)
    assert token == next.run_token
    assert {:ok, occupied} = Streaming.create_stream(user, %{"live" => true})
    assert {:ok, _} = Streaming.update_stream(occupied, %{"live" => false})
    assert {:ok, _} = Streaming.update_stream(stream, %{"live" => true, "run_token" => token})

    assert_eventually(fn ->
      assert :ok = StreamServer.reset(stream.id, token, reset_args(), "next/agent")
    end)

    assert :ok =
             StreamServer.event(stream.id, :output, %{id: 2, time: 5_100_000, text: "resumed"})

    StreamServer.stop(stream.id)
  end

  test "a canceled timeout cannot stop a newly reset broadcaster" do
    stream = insert(:stream, live: true, run_token: "run")
    :ok = StreamServer.reset(stream.id, stream.run_token, reset_args(), "agent")
    pid = stream_pid(stream)
    %{shutdown_timer: old_timer} = :sys.get_state(pid)
    assert {:ok, next} = Streaming.update_stream(stream, %{"live" => true})
    :ok = StreamServer.reset(stream.id, next.run_token, reset_args(), "next/agent")
    send(pid, {:timeout, old_timer, :shutdown})

    assert :ok =
             StreamServer.event(stream.id, :output, %{id: 2, time: 5_100_000, text: "current"})

    StreamServer.stop(stream.id)
  end

  describe "disconnecting a stream" do
    test "revocation marks the stream offline and stops the stream server" do
      stream = insert(:stream, live: true, run_token: "run", current_viewer_count: 3)

      {:ok, pid} =
        DynamicSupervisor.start_child(
          Asciinema.Streaming.StreamSupervisor,
          {StreamServer, stream.id}
        )

      ref = Process.monitor(pid)

      assert :ok = Streaming.disconnect_stream(stream)

      assert %{live: false, run_token: nil, current_viewer_count: 0} =
               Streaming.get_stream(stream.id)

      assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}, 2_000
    end

    test "revokes pending admission and stops a different active run" do
      stream = insert(:stream, live: true, run_token: "active-run")
      :ok = StreamServer.reset(stream.id, stream.run_token, reset_args(), "agent")
      pid = stream_pid(stream)
      ref = Process.monitor(pid)
      assert {:ok, pending} = Streaming.update_stream(stream, %{"live" => true})
      assert pending.run_token != stream.run_token

      assert :ok = Streaming.disconnect_stream(pending)
      assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}, 2_000
      assert %{live: false, run_token: nil} = Streaming.get_stream(stream.id)
      assert :ok = Streaming.disconnect_stream(pending)

      assert {:error, :run_superseded} =
               Streaming.update_stream(stream, %{"live" => true, "run_token" => pending.run_token})
    end
  end

  describe "terminate/2" do
    test "terminates cleanly when the stream row was deleted while running" do
      user = insert(:user, stream_recording_enabled: true)
      stream = insert(:stream, user: user, live: true, run_token: "run")
      :ok = StreamServer.reset(stream.id, stream.run_token, reset_args(), "agent")
      :ok = StreamServer.event(stream.id, :output, %{id: 2, time: 5_100_000, text: "hello"})
      StreamServer.subscribe(stream.id, :end)

      pid = stream_pid(stream)
      ref = Process.monitor(pid)

      Streaming.delete_stream(stream)

      assert :ok = StreamServer.stop(stream.id, :normal)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
      assert_receive %StreamServer.Update{event: :end}
      assert_enqueued(worker: CreateStreamRecording, args: %{stream_id: stream.id})
    end
  end

  defp reset_args(attrs \\ []) do
    [time: 5_000_000, last_id: 1, term_size: {80, 24}, term_init: nil, term_theme: nil]
    |> Keyword.merge(attrs)
    |> Map.new()
  end

  defp stream_pid(stream) do
    GenServer.whereis({:via, Horde.Registry, {Asciinema.Streaming.StreamRegistry, stream.id}})
  end

  defp file_in_store?(path) do
    "file://" <> abs_path = FileStore.uri(path)
    File.exists?(abs_path)
  end
end
