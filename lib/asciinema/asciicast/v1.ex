defmodule Asciinema.Asciicast.V1 do
  alias Asciinema.Asciicast.{EventStream, Reader}

  def event_stream(path, opts \\ []) when is_binary(path) and is_list(opts) do
    asciicast =
      path
      |> Reader.read_iodata!(opts)
      |> Jason.decode!()

    1 = asciicast["version"]

    events(asciicast)
  end

  defp events(%{"stdout" => stdout}) when is_list(stdout) do
    stdout
    |> Stream.map(&parse_event/1)
    |> EventStream.to_absolute_time()
  end

  defp parse_event([time, data]) when is_number(time) and time >= 0 and is_binary(data) do
    {time, "o", data}
  end

  def fetch_metadata(source, opts \\ []) do
    with {:ok, attrs} <- parse_file(source, opts),
         {:ok, stats} <- get_event_stats(attrs) do
      metadata = %{
        version: 1,
        term_cols: attrs["width"],
        term_rows: attrs["height"],
        term_type: get_in(attrs, ["env", "TERM"]),
        command: attrs["command"],
        duration: stats.duration,
        event_count: stats.event_count,
        title: attrs["title"],
        shell: get_in(attrs, ["env", "SHELL"]),
        env: attrs["env"] || %{}
      }

      {:ok,
       if(Map.has_key?(attrs, "stdin"), do: Map.put(metadata, :has_input, true), else: metadata)}
    end
  end

  defp parse_file(%{"version" => 1} = attrs, _opts), do: {:ok, attrs}

  defp parse_file(path, opts) do
    json = Reader.read_iodata!(path, opts)

    with {:ok, %{"version" => 1} = attrs} <- Jason.decode(json) do
      {:ok, attrs}
    else
      {:ok, %{"version" => version}} ->
        {:error, {:invalid_version, version}}

      {:error, %Jason.DecodeError{}} ->
        {:error, :invalid_format}
    end
  end

  defp get_event_stats(attrs) do
    {:ok, attrs |> events() |> EventStream.stats()}
  rescue
    FunctionClauseError ->
      {:error, :invalid_format}
  end
end
