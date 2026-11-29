defmodule Asciinema.Streaming.StreamServerTest do
  use Asciinema.DataCase
  use Oban.Testing, repo: Asciinema.Repo

  import Asciinema.Factory
  import Asciinema.StreamingTestHelpers

  alias Asciinema.FileStore
  alias Asciinema.Streaming
  alias Asciinema.Streaming.{StreamServer, StreamSupervisor}
  alias Asciinema.Workers.CreateStreamRecording

  describe "recording finalization" do
    test "stages the completed capture to FileStore and enqueues CreateStreamRecording" do
      user = insert(:user, stream_recording_enabled: true)
      stream = insert(:stream, user: user, live: true, run_token: "recording-run")

      {:ok, pid} = StreamSupervisor.start_child(stream.id)
      ref = Process.monitor(pid)

      :ok =
        StreamServer.reset(
          stream.id,
          stream.run_token,
          %{time: 0, last_id: 1, term_size: {80, 24}, term_init: nil, term_theme: nil},
          "test/agent"
        )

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

  test "an inactivity timeout releases pending admission without revoking its token" do
    user = insert(:user, live_stream_limit: 1)
    stream = insert(:stream, user: user, live: true, run_token: "run", offline_grace_period: 1)

    {:ok, _pid} = StreamSupervisor.start_child(stream.id)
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
      assert {:ok, _pid} = StreamSupervisor.ensure_child(stream.id)
      assert :ok = StreamServer.reset(stream.id, token, reset_args(), "next/agent")
    end)

    assert :ok =
             StreamServer.event(stream.id, :output, %{id: 2, time: 5_100_000, text: "resumed"})

    StreamServer.stop(stream.id)
  end

  test "a canceled timeout cannot stop a newly reset broadcaster" do
    stream = insert(:stream, live: true, run_token: "run")
    {:ok, pid} = StreamSupervisor.start_child(stream.id)
    :ok = StreamServer.reset(stream.id, stream.run_token, reset_args(), "agent")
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
      {:ok, pid} = StreamSupervisor.start_child(stream.id)
      ref = Process.monitor(pid)

      assert :ok = Streaming.disconnect_stream(stream)

      assert %{live: false, run_token: nil, current_viewer_count: 0} =
               Streaming.get_stream(stream.id)

      assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}, 2_000
    end

    test "revokes pending admission and stops a different active run" do
      stream = insert(:stream, live: true, run_token: "active-run")
      {:ok, pid} = StreamSupervisor.start_child(stream.id)
      ref = Process.monitor(pid)
      :ok = StreamServer.reset(stream.id, stream.run_token, reset_args(), "agent")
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
      stream = insert(:stream, live: true, run_token: "run")

      {:ok, pid} = StreamSupervisor.start_child(stream.id)
      ref = Process.monitor(pid)

      Streaming.delete_stream(stream)

      assert :ok = StreamServer.stop(stream.id, :normal)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    end
  end

  defp reset_args(attrs \\ []) do
    [time: 5_000_000, last_id: 1, term_size: {80, 24}, term_init: nil, term_theme: nil]
    |> Keyword.merge(attrs)
    |> Map.new()
  end

  defp file_in_store?(path) do
    "file://" <> abs_path = FileStore.uri(path)
    File.exists?(abs_path)
  end
end
