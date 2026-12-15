defmodule Asciinema.Asciicast.V2 do
  alias Asciinema.Asciicast.{EventStream, Reader}
  alias Asciinema.Colors

  @max_cols 720
  @max_rows 200

  defmodule Writer do
    @enforce_keys [:file]
    defstruct [:file]
  end

  def event_stream(path, opts \\ []) when is_binary(path) and is_list(opts) do
    ["{" <> _ = header_line] =
      path
      |> Reader.stream_lines!(opts)
      |> Stream.take(1)
      |> Enum.to_list()

    header = Jason.decode!(header_line)
    2 = header["version"]

    path
    |> Reader.stream_lines!(opts)
    |> Stream.drop(1)
    |> Stream.reject(fn line -> line == "\n" end)
    |> Stream.map(&Jason.decode!/1)
    |> Stream.flat_map(&parse_event/1)
    |> EventStream.to_relative_time()
    |> EventStream.cap_relative_time(header["idle_time_limit"])
    |> EventStream.to_absolute_time()
  end

  defp parse_event([time, "r", data]) when is_number(time) and time >= 0 and is_binary(data) do
    with [cols, rows] <- String.split(data, "x"),
         {cols, ""} when cols > 0 <- Integer.parse(cols),
         {rows, ""} when rows > 0 <- Integer.parse(rows) do
      [{time, "r", {min(cols, @max_cols), min(rows, @max_rows)}}]
    else
      _ -> []
    end
  end

  defp parse_event([time, code, data])
       when is_number(time) and time >= 0 and is_binary(code) and is_binary(data) do
    [{time, code, data}]
  end

  def fetch_metadata(path, opts \\ []) when is_binary(path) and is_list(opts) do
    with {:ok, header} <- parse_header(path, opts),
         {:ok, stats} <- get_event_stats(path, opts) do
      metadata = %{
        version: 2,
        term_cols: header["width"],
        term_rows: header["height"],
        term_type: get_in(header, ["env", "TERM"]),
        term_theme_fg: get_in(header, ["theme", "fg"]),
        term_theme_bg: get_in(header, ["theme", "bg"]),
        term_theme_palette: get_in(header, ["theme", "palette"]),
        command: header["command"],
        duration: stats.duration,
        event_count: stats.event_count,
        recorded_at: from_unix(header["timestamp"]),
        title: header["title"],
        env: header["env"] || %{},
        idle_time_limit: header["idle_time_limit"],
        shell: get_in(header, ["env", "SHELL"])
      }

      {:ok,
       if(opts[:upload], do: Map.merge(metadata, Map.take(stats, [:has_input])), else: metadata)}
    end
  end

  defp parse_header(path, opts) do
    with [line] when is_binary(line) <-
           path
           |> Reader.stream_lines!(opts)
           |> Stream.take(1)
           |> Enum.to_list(),
         {:ok, %{"version" => 2} = header} <- Jason.decode(line),
         :ok <- validate_theme(header["theme"]) do
      {:ok, header}
    else
      [] ->
        {:error, :invalid_format}

      {:ok, %{"version" => 1} = attrs} ->
        if opts[:upload] &&
             Enum.all?(Stream.drop(Reader.stream_lines!(path, opts), 1), &blank?/1),
           do: {:v1, attrs},
           else: {:error, {:invalid_version, 1}}

      {:ok, %{"version" => version}} ->
        {:error, {:invalid_version, version}}

      {:ok, _} ->
        {:error, :invalid_format}

      {:error, %Jason.DecodeError{}} ->
        {:error, :invalid_format}

      {:error, :invalid_theme} ->
        {:error, :invalid_format}
    end
  end

  defp blank?(line), do: Regex.match?(~r/\A[ \t\r\n]*\z/, line)

  defp validate_theme(nil), do: :ok

  defp validate_theme(%{"fg" => _, "bg" => _, "palette" => _}), do: :ok

  defp validate_theme(_theme), do: {:error, :invalid_theme}

  defp get_event_stats(path, opts) do
    {:ok, path |> event_stream(opts) |> EventStream.stats()}
  rescue
    Jason.DecodeError ->
      {:error, :invalid_format}

    MatchError ->
      {:error, :invalid_format}

    FunctionClauseError ->
      {:error, :invalid_format}
  end

  def create(path, {cols, rows}, fields \\ []) do
    file = File.open!(path, [:write, :utf8])
    timestamp = Keyword.get(fields, :timestamp)
    term_theme = Keyword.get(fields, :term_theme)
    env = Keyword.get(fields, :env) || %{}

    header =
      [
        version: 2,
        width: cols,
        height: rows,
        timestamp: timestamp,
        env: drop_empty(env),
        theme: format_theme(term_theme)
      ]
      |> drop_empty()
      |> Jason.OrderedObject.new()

    with :ok <- IO.write(file, Jason.encode!(header) <> "\n") do
      {:ok, %Writer{file: file}}
    end
  end

  def write_event(%Writer{file: file} = writer, time, type, data) when type in ["o", "i", "m"] do
    time = format_time(time)
    data = Jason.encode!(data)
    event = "[#{time}, \"#{type}\", #{data}]"

    with :ok <- IO.write(file, event <> "\n") do
      {:ok, writer}
    end
  end

  def write_event(%Writer{file: file} = writer, time, "r", {cols, rows}) do
    time = format_time(time)
    data = Jason.encode!("#{cols}x#{rows}")
    event = "[#{time}, \"r\", #{data}]"

    with :ok <- IO.write(file, event <> "\n") do
      {:ok, writer}
    end
  end

  defp format_theme(nil), do: nil

  defp format_theme(theme) do
    palette = Enum.map_join(theme.palette, ":", &Colors.hex/1)

    Jason.OrderedObject.new(
      fg: Colors.hex(theme.fg),
      bg: Colors.hex(theme.bg),
      palette: palette
    )
  end

  defp format_time(time) do
    whole = div(time, 1_000_000)

    decimal =
      time
      |> rem(1_000_000)
      |> to_string()
      |> String.pad_leading(6, "0")
      |> String.trim_trailing("0")

    decimal =
      case decimal do
        "" -> "0"
        d -> d
      end

    "#{whole}.#{decimal}"
  end

  defp drop_empty(map) when is_map(map) do
    map
    |> Enum.filter(fn {_k, v} -> v != nil and v != "" and v != %{} end)
    |> Enum.into(%{})
  end

  defp drop_empty(kv) when is_list(kv) do
    Enum.filter(kv, fn {_k, v} -> v != nil and v != "" and v != %{} end)
  end

  def close(%Writer{file: file}), do: File.close(file)

  defp from_unix(ts) when is_integer(ts) do
    case DateTime.from_unix(ts) do
      {:ok, time} -> time
      {:error, _} -> nil
    end
  end

  defp from_unix(_), do: nil
end
