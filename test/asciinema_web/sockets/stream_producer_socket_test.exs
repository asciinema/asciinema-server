defmodule AsciinemaWeb.StreamProducerSocketTest do
  # Drives the real socket callbacks, some against a running StreamServer
  # stack, hence not async.
  use Asciinema.DataCase

  import Asciinema.Factory
  import Asciinema.StreamingTestHelpers
  import Plug.Conn
  import Plug.Test
  import Phoenix.ConnTest, only: [build_conn: 0, post: 3, json_response: 2]

  alias Asciinema.AppEnv
  alias Asciinema.Leb128
  alias Asciinema.Streaming
  alias Asciinema.Streaming.{Alis, StreamServer}
  alias AsciinemaWeb.{StreamConsumerSocket, StreamProducerSocket}

  @magic "ALiS\x01"
  @endpoint AsciinemaWeb.Endpoint

  describe "connection" do
    test "negotiates a supported sub-protocol" do
      conn =
        "s3kr1t"
        |> build_upgrade_request(%{"sec-websocket-protocol" => "v1.alis"})
        |> upgrade()

      assert conn.state == :upgraded
      assert get_resp_header(conn, "sec-websocket-protocol") == ["v1.alis"]
    end

    test "rejects an unsupported sub-protocol" do
      conn =
        "s3kr1t"
        |> build_upgrade_request(%{"sec-websocket-protocol" => "lol"})
        |> upgrade()

      assert conn.state == :sent
      assert conn.status == 400
    end

    test "accepts a connection without a sub-protocol" do
      conn = "s3kr1t" |> build_upgrade_request(%{}) |> upgrade()

      assert conn.state == :upgraded
      assert get_resp_header(conn, "sec-websocket-protocol") == []
    end

    test "initializes the socket when the stream is found" do
      stream = insert(:stream, live: true, run_token: "current-run")

      assert {:ok, _} =
               StreamProducerSocket.init(socket_params(stream.producer_token, stream.run_token))
    end

    test "the API producer URL can initialize a broadcast unchanged" do
      cli = insert(:cli)

      response =
        build_conn()
        |> put_req_header("authorization", "Basic " <> Base.encode64(":" <> cli.token))
        |> post("/api/v1/streams", %{"live" => true})
        |> json_response(200)

      %{"id" => id, "ws_producer_url" => url} = response
      stream = Streaming.get_stream(id)
      StreamServer.subscribe(id, :output)

      on_exit(fn ->
        if stream_pid(stream), do: StreamServer.stop(stream.id)
      end)

      conn =
        url
        |> build_websocket_request(%{"sec-websocket-protocol" => "v1.alis"})
        |> AsciinemaWeb.Router.call(AsciinemaWeb.Router.init([]))

      assert conn.state == :upgraded
      assert [{:websocket, {handler, params, _opts}}] = sent_upgrades(conn)
      assert {:ok, state} = handler.init(params)
      {:ok, state} = handle(state, @magic)
      {:ok, state} = handle(state, init_frame())
      assert {:ok, _} = handle(state, output_frame(1, 100, "from API URL"))
      assert_receive %StreamServer.Update{event: :output, data: %{text: "from API URL"}}
      assert :ok = StreamServer.stop(stream.id)
    end

    test "rejects a missing or superseded run token" do
      stream = insert(:stream, live: true, run_token: "current-run")

      for run_token <- [nil, "old-run"] do
        {_, state} = open_socket(stream: stream, run_token: run_token)

        {:ok, state} = handle(state, @magic)

        assert {:stop, :invalid_run_token, {4002, "invalid run token"}, _} =
                 handle(state, init_frame())
      end
    end

    test "rejects a run token revoked before Init" do
      {stream, state} = open_socket()
      {:ok, state} = handle(state, @magic)
      assert :ok = Streaming.disconnect_stream(stream)

      assert {:stop, :invalid_run_token, {4002, "invalid run token"}, ^state} =
               handle(state, init_frame())
    end

    test "closes when the stream is not found" do
      assert {:stop, :stream_not_found, {4040, "stream not found"}, _} =
               StreamProducerSocket.init(socket_params("nope", "unknown-run"))
    end

    test "closes with 4040 on Init when the current run is offline" do
      stream = insert(:stream, live: false, run_token: "current-run")
      {_, state} = open_socket(stream: stream)
      {:ok, state} = handle(state, @magic)

      assert {:stop, :stream_not_found, {4040, _}, _} =
               handle(state, init_frame())
    end

    test "a socket opened offline can initialize after same-run readmission" do
      stream = insert(:stream, live: false, run_token: "run")
      {_, state} = open_socket(stream: stream)
      {:ok, state} = handle(state, @magic)

      assert {:ok, _} =
               Streaming.update_stream(stream, %{"live" => true, "run_token" => stream.run_token})

      assert {:ok, _} = handle(state, init_frame())
    end

    test "rejects a delayed Init after the stream goes offline" do
      {stream, state} = open_socket()
      {:ok, state} = handle(state, @magic)
      assert {:ok, _} = Streaming.update_stream(stream, %{"live" => false})
      assert {:stop, :stream_not_found, {4040, _}, _} = handle(state, init_frame())
    end

    test "rejects a delayed stream initialization after a newer start" do
      {stream, state} = open_socket()
      {:ok, state} = handle(state, @magic)

      assert {:ok, new_run} = Streaming.update_stream(stream, %{"live" => true})
      assert new_run.run_token != stream.run_token

      assert {:stop, :invalid_run_token, {4002, "invalid run token"}, _} =
               handle(state, init_frame())
    end

    test "an old producer's EOT leaves the newly admitted token available for readmission" do
      {stream, state} = open_socket()
      {:ok, state} = handle(state, @magic)
      {:ok, state} = handle(state, init_frame())
      assert {:ok, new_run} = Streaming.update_stream(stream, %{"live" => true})

      assert {:ok, _} = handle(state, eot_frame(1, 100))
      assert %{live: false, run_token: token} = await_offline(stream)
      assert token == new_run.run_token

      assert {:ok, resumed} =
               Streaming.update_stream(stream, %{"live" => true, "run_token" => token})

      {_, next} = open_socket(stream: resumed)
      {:ok, next} = handle(next, @magic)
      assert {:ok, _} = handle(next, init_frame())
    end
  end

  describe "ALiS message flow" do
    test "EOT ends the broadcast but keeps the producer socket open with pings" do
      {stream, state} = open_socket()
      StreamServer.subscribe(stream.id, [:reset, :output, :end])

      {:ok, state} = handle(state, @magic)
      {:ok, state} = handle(state, init_frame(time: 500))

      assert_receive %StreamServer.Update{event: :reset, data: %{term_size: {80, 24}}}

      {:ok, state} = handle(state, output_frame(1, 100, "hello"))

      # relative wire time is accumulated onto the init time
      assert_receive %StreamServer.Update{
        event: :output,
        data: %{id: 1, time: 600, text: "hello"}
      }

      {:ok, state} = handle(state, eot_frame(2, 50))

      assert_receive %StreamServer.Update{event: :end, data: _}, 2_000
      refute await_offline(stream).live

      assert {:ok, ^state} = StreamProducerSocket.handle_info(:server_heartbeat, state)
      assert {:push, {:ping, ""}, ^state} = StreamProducerSocket.handle_info(:client_ping, state)
      assert :ok = StreamProducerSocket.terminate(:remote, state)
    end

    test "EOT releases live capacity and a subsequent Init closes the producer" do
      user = insert(:user, live_stream_limit: 1)
      stream = insert(:stream, user: user, live: true, run_token: "run")
      {_, state} = open_socket(stream: stream)
      {:ok, state} = handle(state, @magic)
      {:ok, state} = handle(state, init_frame())
      {:ok, state} = handle(state, eot_frame(1, 100))
      assert %{live: false, run_token: "run"} = await_offline(stream)
      assert {:ok, _} = Streaming.create_stream(user, %{"live" => true})

      assert {:stop, :message_parsing_error, {4005, _}, ^state} = handle(state, init_frame())
    end

    test "a heartbeat keeps the broadcast alive past its original inactivity deadline" do
      stream = insert(:stream, live: true, run_token: "run", offline_grace_period: 2)
      {_, state} = open_socket(stream: stream)
      StreamServer.subscribe(stream.id, [:output, :end])
      assert {:ok, ^state} = StreamProducerSocket.handle_info(:server_heartbeat, state)
      {:ok, state} = handle(state, @magic)
      {:ok, state} = handle(state, init_frame())

      refute_receive %StreamServer.Update{event: :end}, 1_200
      assert {:ok, ^state} = StreamProducerSocket.handle_info(:server_heartbeat, state)
      refute_receive %StreamServer.Update{event: :end}, 1_200

      assert {:ok, state} = handle(state, output_frame(1, 100, "still online"))
      assert_receive %StreamServer.Update{event: :output, data: %{text: "still online"}}
      assert {:ok, _} = handle(state, eot_frame(2, 100))
      assert_receive %StreamServer.Update{event: :end}, 2_000
      refute await_offline(stream).live
    end

    test "a consumer stays connected across broadcasts from separate producer connections" do
      {stream, producer} = open_socket()

      assert {:push, {:binary, @magic}, consumer} =
               StreamConsumerSocket.init(%{
                 token: stream.public_token,
                 user_id: nil,
                 protocol: "v1.alis"
               })

      {:ok, producer} = handle(producer, @magic)
      {:ok, producer} = handle(producer, init_frame())
      assert_receive %StreamServer.Update{event: :reset} = reset

      assert {:push, {:binary, <<1, _::binary>>}, consumer} =
               StreamConsumerSocket.handle_info(reset, consumer)

      {:ok, producer} = handle(producer, eot_frame(1, 100))
      assert_receive %StreamServer.Update{event: :end} = ended, 2_000
      refute await_offline(stream).live

      assert {:push, {:binary, <<4>>}, consumer} =
               StreamConsumerSocket.handle_info(ended, consumer)

      assert {:ok, next_run} = Streaming.update_stream(stream, %{"live" => true})
      {_, next_producer} = open_socket(stream: next_run)
      {:ok, next_producer} = handle(next_producer, @magic)
      {:ok, next_producer} = handle(next_producer, init_frame(time: 1_000))
      assert_receive %StreamServer.Update{event: :reset} = reset

      assert {:push, {:binary, <<1, _::binary>>}, consumer} =
               StreamConsumerSocket.handle_info(reset, consumer)

      # Closing the finished producer must not stop the next broadcast.
      assert :ok = StreamProducerSocket.terminate(:remote, producer)
      assert {:ok, _} = handle(next_producer, output_frame(1, 100, "next broadcast"))
      assert_receive %StreamServer.Update{event: :output} = output

      assert {:push, {:binary, frame}, consumer} =
               StreamConsumerSocket.handle_info(output, consumer)

      assert frame ==
               Alis.V1.encode_frame({:output, %{id: 1, rel_time: 100, text: "next broadcast"}})

      assert :ok = StreamConsumerSocket.terminate(:remote, consumer)
    end

    test "the negotiated protocol is persisted only on reset" do
      {stream, state} = open_socket()
      assert Streaming.get_stream(stream.id).protocol == nil
      {:ok, state} = handle(state, @magic)
      assert Streaming.get_stream(stream.id).protocol == nil
      assert {:ok, _} = handle(state, init_frame())

      assert Streaming.get_stream(stream.id).protocol == "v1.alis"
    end

    test "losing the stream process allows a reconnect without readmission" do
      {stream, state} = open_socket()
      StreamServer.subscribe(stream.id, :output)
      {:ok, state} = handle(state, @magic)
      {:ok, state} = handle(state, init_frame())
      pid = stream_pid(stream)
      ref = Process.monitor(pid)

      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 2_000

      assert {:stop, :stream_unavailable, {4103, _}, _} =
               handle(state, output_frame(1, 100, "output during process loss"))

      {_, state} = open_socket(stream: stream)
      {:ok, state} = handle(state, @magic)
      {:ok, state} = handle(state, init_frame())
      assert {:ok, _} = handle(state, output_frame(1, 100, "output after reconnect"))
      assert_receive %StreamServer.Update{event: :output, data: %{text: "output after reconnect"}}
    end

    test "a producer keeps updating until a new run resets, then loses ownership" do
      {stream, state} = open_socket()
      test = self()

      old =
        Task.async(fn ->
          {:ok, state} = handle(state, @magic)
          {:ok, state} = handle(state, init_frame())
          send(test, :initialized)

          receive do
            :continue ->
              assert {:ok, state} = handle(state, output_frame(1, 100, "still broadcasting"))
              assert {:ok, ^state} = StreamProducerSocket.handle_info(:server_heartbeat, state)
              send(test, :continued)

              receive do
                :after_reset ->
                  assert {:stop, :ownership_lost, {4002, "ownership lost"}, _} =
                           handle(state, output_frame(2, 100, "displaced"))
              end
          end
        end)

      assert_receive :initialized, 2_000
      assert {:ok, next} = Streaming.update_stream(stream, %{"live" => true})
      send(old.pid, :continue)
      assert_receive :continued, 2_000
      StreamServer.subscribe(stream.id, :metadata)
      token = next.run_token

      assert_receive %StreamServer.Update{
                       event: :metadata,
                       data: %{live: true, run_token: ^token, snapshot: snapshot}
                     },
                     7_000

      assert Asciinema.Recordings.Snapshot.to_ansi(snapshot) =~ "still broadcasting"

      {_, state} = open_socket(stream: next)
      {:ok, state} = handle(state, @magic)
      assert {:ok, state} = handle(state, init_frame())
      send(old.pid, :after_reset)
      Task.await(old)
      StreamServer.subscribe(stream.id, :output)
      assert {:ok, _} = handle(state, output_frame(1, 100, "new broadcast"))
      assert_receive %StreamServer.Update{event: :output, data: %{text: "new broadcast"}}
    end

    test "a displaced connection cannot end another connection of the same run" do
      {stream, state} = open_socket()
      test = self()

      old =
        Task.async(fn ->
          {:ok, state} = handle(state, @magic)
          {:ok, state} = handle(state, init_frame())
          send(test, :claimed)

          receive do
            :end_stream ->
              assert {:stop, :ownership_lost, {4002, "ownership lost"}, ^state} =
                       handle(state, eot_frame(1, 100))
          end
        end)

      assert_receive :claimed, 2_000
      {_, state} = open_socket(stream: stream)
      {:ok, state} = handle(state, @magic)
      {:ok, state} = handle(state, init_frame())

      send(old.pid, :end_stream)
      assert {:stop, :ownership_lost, {4002, "ownership lost"}, _} = Task.await(old)
      assert {:ok, _} = handle(state, output_frame(1, 100, "current output"))
      assert Streaming.get_stream(stream.id).live
    end

    test "invalid init dimensions close with 4003" do
      {_stream, state} = open_socket()

      {:ok, state} = handle(state, @magic)

      assert {:stop, :invalid_terminal_size, {4003, _}, _} =
               handle(state, init_frame(cols: 0))
    end

    test "unsupported ALiS version closes with 4005" do
      {_stream, state} = open_socket()

      assert {:stop, :message_parsing_error, {4005, _}, _} = handle(state, "ALiS\x02")
    end
  end

  describe "protocol auto-detection" do
    test "ALiS magic detects the protocol and Init persists it" do
      {stream, state} = open_socket(protocol: nil)

      {:ok, state} = handle(state, @magic)
      assert Streaming.get_stream(stream.id).protocol == nil
      assert {:ok, _} = handle(state, init_frame())

      assert Streaming.get_stream(stream.id).protocol == "v1.alis"
    end

    test "an asciicast v2 header detects and persists, and the header initializes the stream" do
      {stream, state} = open_socket(protocol: nil)
      StreamServer.subscribe(stream.id, [:reset])

      header = Jason.encode!(%{version: 2, width: 96, height: 25})
      {:ok, state} = StreamProducerSocket.handle_in({header, opcode: :text}, state)

      assert Streaming.get_stream(stream.id).protocol == "v2.asciicast"
      assert_receive %StreamServer.Update{event: :reset, data: %{term_size: {96, 25}}}

      # a repeated header while online closes instead of crashing
      assert {:stop, :invalid_command, {4005, _}, _} =
               StreamProducerSocket.handle_in({header, opcode: :text}, state)
    end
  end

  describe "rate limiting" do
    test "an over-budget frame is rejected before parsing" do
      AppEnv.put(:stream_producer_bucket_size, 10)
      {_stream, state} = open_socket()

      {:ok, state} = handle(state, @magic)

      # this frame would close 4005 (unsupported ALiS version) if it were
      # parsed; over budget it closes 4004, proving no parsing happens
      assert {:stop, :bandwidth_exceeded, {4004, _}, _} =
               handle(state, "ALiS\x02 with some padding")
    end

    test "an over-budget first frame is rejected before parsing and validation" do
      {stream, state} = open_socket(protocol: nil)
      header = Jason.encode!(%{version: 2, width: 0, height: 24})

      assert {:stop, :invalid_terminal_size, {4003, _}, ^state} =
               StreamProducerSocket.handle_in({header, opcode: :text}, state)

      AppEnv.put(:stream_producer_bucket_size, 3)
      {_, state} = open_socket(stream: stream, protocol: nil)

      # The same invalid header must hit the byte budget before dimension validation.
      assert {:stop, :bandwidth_exceeded, {4004, _}, ^state} =
               StreamProducerSocket.handle_in({header, opcode: :text}, state)
    end
  end

  describe "terminate" do
    test "stops the server on remote close when the protocol calls for it" do
      {stream, state} = open_socket(protocol: "raw")
      StreamServer.subscribe(stream.id, [:reset, :end])

      {:ok, state} = handle(state, "raw output")
      assert_receive %StreamServer.Update{event: :reset, data: _}

      assert :ok = StreamProducerSocket.terminate(:remote, state)
      assert_receive %StreamServer.Update{event: :end, data: _}, 2_000
    end

    test "keeps the server when the protocol keeps it" do
      {stream, state} = open_socket()
      StreamServer.subscribe(stream.id, [:end])

      {:ok, state} = handle(state, @magic)
      {:ok, state} = handle(state, init_frame())

      assert :ok = StreamProducerSocket.terminate(:remote, state)
      refute_receive %StreamServer.Update{event: :end, data: _}, 500
    end

    test "keeps the server on non-remote close reasons" do
      {stream, state} = open_socket(protocol: "raw")
      StreamServer.subscribe(stream.id, [:reset, :end])

      {:ok, state} = handle(state, "raw output")
      assert_receive %StreamServer.Update{event: :reset, data: _}

      assert :ok = StreamProducerSocket.terminate(:closed, state)
      refute_receive %StreamServer.Update{event: :end, data: _}, 500
    end
  end

  # Helpers

  defp stream_pid(stream) do
    GenServer.whereis({:via, Horde.Registry, {Asciinema.Streaming.StreamRegistry, stream.id}})
  end

  defp build_upgrade_request(producer_token, headers) do
    build_websocket_request("/ws/S/#{producer_token}", headers)
  end

  defp build_websocket_request(url, headers) do
    host = "localhost"

    required_headers = %{
      "connection" => "upgrade",
      "upgrade" => "websocket",
      "sec-websocket-key" => "dGhlIHNhbXBsZSBub25jZQ==",
      "sec-websocket-version" => "13",
      "user-agent" => "asciinema/3.0"
    }

    merged_headers = Map.merge(required_headers, headers)

    conn =
      Enum.reduce(merged_headers, conn(:get, url), fn {name, value}, conn ->
        put_req_header(conn, name, value)
      end)

    %{conn | host: host, req_headers: [{"host", host} | conn.req_headers]}
  end

  defp upgrade(conn) do
    path_params = Map.put_new(conn.path_params, "producer_token", List.last(conn.path_info))

    StreamProducerSocket.upgrade(conn, path_params)
  end

  defp socket_params(token, run_token) do
    %{token: token, run_token: run_token, protocol: "v1.alis", user_agent: "test/agent"}
  end

  defp open_socket(opts \\ []) do
    protocol = Keyword.get(opts, :protocol, "v1.alis")

    stream =
      Keyword.get_lazy(opts, :stream, fn -> insert(:stream, live: true, run_token: "run") end)

    on_exit({:stream, stream.id}, fn ->
      if stream_pid(stream), do: StreamServer.stop(stream.id)
    end)

    {:ok, state} =
      StreamProducerSocket.init(%{
        socket_params(stream.producer_token, Keyword.get(opts, :run_token, stream.run_token))
        | protocol: protocol
      })

    {stream, state}
  end

  defp handle(state, payload) do
    StreamProducerSocket.handle_in({payload, opcode: :binary}, state)
  end

  defp init_frame(opts \\ []) do
    <<1>> <>
      varint(opts[:last_id] || 0) <>
      varint(opts[:time] || 0) <>
      varint(opts[:cols] || 80) <>
      varint(opts[:rows] || 24) <>
      <<0>> <>
      varint(0)
  end

  defp output_frame(id, rel_time, text) do
    <<?o>> <> varint(id) <> varint(rel_time) <> varint(byte_size(text)) <> text
  end

  # legacy id + time EOT, as the CLI emits it
  defp eot_frame(id, rel_time) do
    <<0x04>> <> varint(id) <> varint(rel_time)
  end

  defp varint(n), do: Leb128.encode(n)
end
