defmodule Asciinema.Streaming.Parser.AsciicastV3 do
  @moduledoc """
  asciicast v3 compatible stream protocol parser.
  """

  alias Asciinema.Colors

  @behaviour Asciinema.Streaming.Parser

  def name, do: "v3.asciicast"

  def init, do: %{first: true, last_event_id: 0, time_offset: 0}

  def parse({:text, "\n"}, state, _now_us), do: {:ok, nil, state}
  def parse({:text, "#" <> _}, state, _now_us), do: {:ok, nil, state}

  def parse({:text, payload}, state, _now_us) do
    case Jason.decode(payload) do
      {:ok, message} ->
        # a malformed payload inside valid JSON must close the connection,
        # not crash the socket process
        try do
          handle_message(message, state)
        rescue
          _ -> {:error, :message_invalid}
        end

      {:error, %Jason.DecodeError{} = reason} ->
        {:error, "JSON decode error: #{Jason.DecodeError.message(reason)}"}
    end
  end

  def supported_commands, do: [:init, :output, :input, :resize, :marker, :exit]

  def handle_message(%{"term" => %{"cols" => cols, "rows" => rows}} = header, state)
      when is_integer(cols) and is_integer(rows) do
    command =
      {:init,
       %{
         last_id: state.last_event_id,
         time: 0,
         term_size: {cols, rows},
         term_theme: parse_theme(get_in(header, ["term", "theme"]))
       }}

    {:ok, command, %{state | first: false}}
  end

  def handle_message(_message, %{first: true}) do
    {:error, :init_expected}
  end

  def handle_message([delta_seconds, type, data], state)
      when is_number(delta_seconds) and is_binary(type) and is_binary(data) do
    elapsed_us = state.time_offset + time_as_micros(delta_seconds)
    state = %{state | time_offset: elapsed_us}

    case parse_event(type, data) do
      nil ->
        {:ok, nil, state}

      {command, args} ->
        {id, state} = get_next_id(state)
        {:ok, {command, Map.merge(args, %{id: id, time: elapsed_us})}, state}
    end
  end

  def handle_message(_message, _state) do
    {:error, :message_invalid}
  end

  defp parse_event("o", text), do: {:output, %{text: text}}
  defp parse_event("i", text), do: {:input, %{text: text}}

  defp parse_event("r", data) do
    [cols, rows] = String.split(data, "x")

    {:resize, %{term_size: {String.to_integer(cols), String.to_integer(rows)}}}
  end

  defp parse_event("m", label), do: {:marker, %{label: label}}
  defp parse_event("x", status), do: {:exit, %{status: String.to_integer(status)}}
  defp parse_event(_type, _data), do: nil

  defp parse_theme(nil), do: nil

  defp parse_theme(%{"fg" => fg, "bg" => bg, "palette" => palette}) do
    palette =
      palette
      |> String.split(":")
      |> Enum.map(&parse_color/1)

    true = length(palette) in [8, 16]

    %{
      fg: parse_color(fg),
      bg: parse_color(bg),
      palette: palette
    }
  end

  # Colors.parse can return a malformed tuple (e.g. for rgb() with two
  # components); checking the shape here turns that into a protocol error
  defp parse_color(color) do
    {_r, _g, _b} = Colors.parse(color)
  end

  defp get_next_id(state) do
    id = state.last_event_id + 1

    {id, %{state | last_event_id: id}}
  end

  defp time_as_micros(time), do: round(time * 1_000_000)
end
