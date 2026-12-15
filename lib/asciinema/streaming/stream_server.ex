defmodule Asciinema.Streaming.StreamServer do
  use GenServer, restart: :temporary
  use Asciinema.Config
  alias Asciinema.Asciicast.V3
  alias Asciinema.{Colors, FileStore, PubSub, Streaming, Vt}
  alias Asciinema.Streaming.ViewerTracker
  alias Asciinema.Workers.CreateStreamRecording
  require Logger

  defmodule Update do
    defstruct [:stream_id, :event, :data]
  end

  # Client

  def start_link(stream_id) do
    GenServer.start_link(__MODULE__, stream_id, name: via_tuple(stream_id))
  end

  @doc "Ensures a broadcaster exists and resets it after validating the producer's admission."
  def reset(stream_id, run_token, args, user_agent, protocol \\ nil) do
    with {:ok, pid} <- ensure_server(stream_id) do
      call(pid, {:reset, run_token, args, user_agent, protocol})
    end
  end

  def event(stream_id, event_type, payload) do
    if event_type == :input and Asciinema.AppEnv.get(:stream_reject_input, false),
      do: call(via_tuple(stream_id), :reject_input, :infinity),
      else: call(via_tuple(stream_id), {:event, {event_type, payload}})
  end

  def heartbeat(stream_id) do
    call(via_tuple(stream_id), :heartbeat)
  end

  # Finishing waits for terminate/2 to stage the recording.
  def finish(stream_id), do: call(via_tuple(stream_id), :finish, 60_000)

  defp call(server, message, timeout \\ 5_000) do
    GenServer.call(server, message, timeout)
  catch
    :exit, {reason, _} when reason in [:noproc, :normal, :shutdown, :stream_not_found] ->
      {:error, :stream_unavailable}
  end

  def subscribe(stream_id, types) when is_list(types) do
    Enum.each(types, &subscribe(stream_id, &1))
  end

  def subscribe(stream_id, type)
      when type in [:reset, :output, :input, :resize, :marker, :end, :metadata] do
    PubSub.subscribe(topic_name(stream_id, type))
  end

  def request_info(stream_id) do
    GenServer.cast(via_tuple(stream_id), {:info, self()})
  end

  def stop(stream_id, reason \\ :normal), do: GenServer.stop(via_tuple(stream_id), reason)

  # Callbacks

  @impl true
  def init(stream_id) do
    Logger.info("stream/#{stream_id}: init")

    case Streaming.get_stream_startup_info(stream_id) do
      nil ->
        {:stop, :stream_not_found}

      stream ->
        ViewerTracker.subscribe(stream_id)
        Process.send_after(self(), :update_schema, 1_000)
        {:ok, reschedule_shutdown(new_state(stream))}
    end
  end

  defp new_state(stream) do
    %{
      # The full stream is loaded only after a reset is accepted.
      stream: stream,
      # The last accepted run, not the database's pending admission.
      run_token: nil,
      stream_id: stream.id,
      producer: nil,
      vt: nil,
      vt_size: nil,
      theme: nil,
      last_event_id: 0,
      base_stream_time: 0,
      last_stream_time: nil,
      last_event_time: nil,
      path: nil,
      writer: nil,
      recording_metadata: nil,
      shutdown_timer: nil,
      viewer_count: ViewerTracker.count(stream.id)
    }
  end

  @impl true
  def handle_call({:reset, run_token, args, user_agent, protocol}, {pid, _}, state) do
    %{time: time, last_id: last_id, term_size: {cols, rows}} = args
    theme = args[:term_theme]

    fields = [
      {:protocol, protocol}
      | schema_changes_for_reset(time, {cols, rows}, user_agent, theme)
    ]

    case Streaming.reset_stream(state.stream_id, run_token, fields) do
      {:ok, stream} ->
        continue_recording? =
          last_id != 0 and run_token == state.run_token and last_id == state.last_event_id

        base_stream_time =
          cond do
            continue_recording? -> state.base_stream_time
            is_nil(state.producer) and last_id == 0 -> 0
            true -> time
          end

        state = if continue_recording?, do: state, else: end_recording(state)

        state =
          %{
            state
            | stream: stream,
              producer: pid,
              run_token: run_token,
              theme: theme,
              base_stream_time: base_stream_time,
              last_event_id: last_id
          }
          |> reset_vt(cols, rows, args[:term_init])
          |> update_last_stream_time(time)

        state =
          if continue_recording? do
            state
          else
            start_recording(state, cols, rows, args[:term_init], theme)
          end

        state = reschedule_shutdown(state)

        publish(state.stream_id, :metadata, state.stream)
        publish(state.stream_id, :reset, args)

        {:reply, :ok, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(_message, {pid1, _}, %{producer: pid2} = state) when pid1 != pid2 do
    Logger.info("stream/#{state.stream_id}: rejecting call from non-owner producer")

    {:reply, {:error, :ownership_lost}, state}
  end

  def handle_call(:reject_input, from, state) do
    if state.writer, do: V3.close(state.writer)
    if state.path, do: File.rm(state.path)
    Streaming.reject_run(state.stream_id, state.run_token, from)
    publish(state.stream_id, :end, %{})
    {:noreply, %{state | producer: nil, writer: nil, path: nil, run_token: nil}}
  end

  def handle_call({:event, {:output, data}}, _from, state) do
    %{id: id, time: time, text: text} = data
    Vt.feed(state.vt, text)
    publish(state.stream_id, :output, data)

    state =
      state
      |> write_asciicast_event(time, "o", text)
      |> update_last_stream_time(time)
      |> save_event_id(id)

    {:reply, :ok, state}
  end

  def handle_call({:event, {:input, data}}, _from, state) do
    %{id: id, time: time, text: text} = data
    publish(state.stream_id, :input, data)

    state =
      state
      |> write_asciicast_event(time, "i", text)
      |> update_last_stream_time(time)
      |> save_event_id(id)

    {:reply, :ok, state}
  end

  def handle_call({:event, {:resize, data}}, _from, state) do
    %{id: id, time: time, term_size: {cols, rows} = vt_size} = data
    Vt.resize(state.vt, cols, rows)
    publish(state.stream_id, :resize, data)

    state =
      state
      |> write_asciicast_event(time, "r", {cols, rows})
      |> update_last_stream_time(time)
      |> Map.put(:vt_size, vt_size)
      |> save_event_id(id)

    {:reply, :ok, state}
  end

  def handle_call({:event, {:marker, data}}, _from, state) do
    %{id: id, time: time, label: label} = data
    publish(state.stream_id, :marker, data)

    state =
      state
      |> write_asciicast_event(time, "m", label)
      |> update_last_stream_time(time)
      |> save_event_id(id)

    {:reply, :ok, state}
  end

  def handle_call({:event, {:exit, data}}, _from, state) do
    %{id: id, time: time, status: status} = data
    publish(state.stream_id, :exit, data)

    state =
      state
      |> write_asciicast_event(time, "x", to_string(status))
      |> update_last_stream_time(time)
      |> save_event_id(id)

    {:reply, :ok, state}
  end

  def handle_call(:heartbeat, _from, state) do
    {:reply, :ok, reschedule_shutdown(state)}
  end

  def handle_call(:finish, _from, state) do
    {:stop, :normal, :ok, state}
  end

  @impl true
  def handle_cast({:info, _pid}, %{producer: nil} = state), do: {:noreply, state}

  def handle_cast({:info, pid}, state) do
    stream_time = current_stream_time(state.last_stream_time, state.last_event_time)

    send(pid, %Update{
      stream_id: state.stream_id,
      event: :info,
      data: %{
        last_id: state.last_event_id,
        term_size: state.vt_size,
        term_init: Vt.dump(state.vt),
        term_theme: state.theme,
        time: stream_time
      }
    })

    {:noreply, state}
  end

  @update_schema_interval 5_000

  @impl true
  def handle_info(%ViewerTracker.Update{viewer_count: c}, state) do
    {:noreply, %{state | viewer_count: c}}
  end

  def handle_info(:update_schema, %{producer: nil} = state) do
    Process.send_after(self(), :update_schema, @update_schema_interval)

    {:noreply, state}
  end

  def handle_info(:update_schema, %{vt_size: {cols, rows}} = state) do
    Process.send_after(self(), :update_schema, @update_schema_interval)

    state =
      update_schema(state,
        current_viewer_count: state.viewer_count,
        term_cols: cols,
        term_rows: rows,
        snapshot: Vt.dump_screen(state.vt)
      )

    publish(state.stream_id, :metadata, state.stream)
    {:noreply, state}
  end

  def handle_info({:timeout, timer, :shutdown}, %{shutdown_timer: timer} = state) do
    Logger.info("stream/#{state.stream_id}: shutting down due to missing heartbeats")
    {:stop, :normal, state}
  end

  def handle_info({:timeout, _timer, :shutdown}, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    Logger.info("stream/#{state.stream_id}: terminating (#{inspect(reason)})")

    # A server whose first reset was rejected never hosted a broadcast.
    if state.producer do
      publish(state.stream_id, :end, %{})
      update_schema(state, live: false, current_viewer_count: 0)
      end_recording(state)
    end

    :ok
  end

  def recording_mode, do: config(:recording, :allowed)

  # Private

  defp via_tuple(stream_id),
    do: {:via, Horde.Registry, {Asciinema.Streaming.StreamRegistry, stream_id}}

  defp ensure_server(stream_id) do
    case GenServer.whereis(via_tuple(stream_id)) do
      nil ->
        case DynamicSupervisor.start_child(
               Asciinema.Streaming.StreamSupervisor,
               {__MODULE__, stream_id}
             ) do
          {:error, {:already_started, pid}} -> {:ok, pid}
          result -> result
        end

      pid ->
        {:ok, pid}
    end
  end

  defp update_last_stream_time(state, time) do
    %{state | last_stream_time: time, last_event_time: DateTime.utc_now()}
  end

  defp update_schema(state, fields) do
    stream = Streaming.persist_broadcast_state!(state.stream, fields)
    %{state | stream: stream}
  rescue
    Ecto.StaleEntryError -> state
  end

  defp publish(stream_id, event, data) do
    update = %Update{
      stream_id: stream_id,
      event: event,
      data: data
    }

    PubSub.broadcast(topic_name(stream_id, event), update)
  end

  defp topic_name(stream_id, type), do: "stream:#{stream_id}:#{type}"

  defp reset_vt(state, cols, rows, term_init) do
    {:ok, vt} = Vt.new(cols, rows, 100)

    if term_init do
      Vt.feed(vt, term_init)
    end

    %{state | vt: vt, vt_size: {cols, rows}}
  end

  defp start_recording(state, cols, rows, term_init, theme) do
    mode = recording_mode()
    user = state.stream.user

    if mode == :forced or (mode == :allowed && user.stream_recording_enabled) do
      create_asciicast_file(
        state,
        cols,
        rows,
        term_init,
        theme
      )
    else
      state
    end
  end

  defp end_recording(%{writer: nil} = state), do: state

  defp end_recording(%{writer: writer} = state) do
    Logger.info("stream/#{state.stream_id}: staging recording capture")

    :ok = V3.close(writer)

    file_store_path = staging_path(state.stream_id)

    with :ok <-
           FileStore.put_file(file_store_path, state.path, "application/x-asciicast") do
      enqueue_finalization(state, file_store_path)
      File.rm(state.path)
      Logger.info("stream/#{state.stream_id}: capture staged at #{file_store_path}")
    else
      {:error, reason} ->
        Logger.error(
          "stream/#{state.stream_id}: failed to finalize capture (#{inspect(reason)}); " <>
            "local=#{state.path}, staged=#{file_store_path}"
        )
    end

    %{state | path: nil, writer: nil, recording_metadata: nil}
  end

  defp enqueue_finalization(state, file_store_path) do
    Map.merge(state.recording_metadata, %{
      user_id: state.stream.user_id,
      stream_id: state.stream_id,
      file_store_path: file_store_path,
      user_agent: state.stream.user_agent
    })
    |> CreateStreamRecording.new()
    |> Oban.insert!()
  end

  defp staging_path(stream_id) do
    today = Date.utc_today()
    year = Integer.to_string(today.year)
    month = today.month |> Integer.to_string() |> String.pad_leading(2, "0")
    day = today.day |> Integer.to_string() |> String.pad_leading(2, "0")
    random = Crypto.random_token(12)

    "tmp/stream-recordings/#{year}/#{month}/#{day}/#{stream_id}-#{random}.cast"
  end

  defp create_asciicast_file(
         state,
         cols,
         rows,
         term_init,
         theme
       ) do
    path = Briefly.create!()
    timestamp = DateTime.to_unix(DateTime.utc_now())

    {:ok, writer} =
      V3.create(path, {cols, rows},
        term_type: state.stream.term_type,
        term_version: state.stream.term_version,
        term_theme: theme,
        env: state.stream.env,
        title: state.stream.title,
        timestamp: timestamp
      )

    writer =
      if term_init in [nil, ""] do
        writer
      else
        {:ok, writer} = V3.write_event(writer, 0, "o", term_init)
        writer
      end

    metadata =
      Map.take(state.stream, [
        :term_bold_is_bright,
        :term_adaptive_palette,
        :term_cursor_mode,
        :keystroke_overlay
      ])

    %{state | path: path, writer: writer, recording_metadata: metadata}
  end

  defp write_asciicast_event(%{writer: nil} = state, _time, _type, _data), do: state

  defp write_asciicast_event(%{writer: writer} = state, time, type, data) do
    {:ok, writer} = V3.write_event(writer, time - state.base_stream_time, type, data)

    %{state | writer: writer}
  end

  defp save_event_id(state, id), do: %{state | last_event_id: id}

  defp reschedule_shutdown(state) do
    if state.shutdown_timer do
      Process.cancel_timer(state.shutdown_timer)
    end

    timer =
      :erlang.start_timer(state.stream.offline_grace_period * 1000, self(), :shutdown)

    %{state | shutdown_timer: timer}
  end

  defp current_stream_time(last_stream_time, last_event_time) do
    last_stream_time + DateTime.diff(DateTime.utc_now(), last_event_time, :microsecond)
  end

  defp schema_changes_for_reset(time, {cols, rows}, user_agent, theme) do
    fields = [
      [
        last_started_at: DateTime.add(DateTime.utc_now(), -time, :microsecond),
        term_cols: cols,
        term_rows: rows,
        user_agent: user_agent
      ],
      schema_theme_fields(theme)
    ]

    Enum.reduce(fields, &Keyword.merge/2)
  end

  defp schema_theme_fields(nil),
    do: [term_theme_fg: nil, term_theme_bg: nil, term_theme_palette: nil]

  defp schema_theme_fields(theme) do
    palette = Enum.map_join(theme.palette, ":", &Colors.hex/1)

    [
      term_theme_fg: Colors.hex(theme.fg),
      term_theme_bg: Colors.hex(theme.bg),
      term_theme_palette: palette
    ]
  end
end
