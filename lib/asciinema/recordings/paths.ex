defmodule Asciinema.Recordings.Paths do
  @moduledoc """
  Builds storage keys for both uploads and recording file migrations.

  Nonblank `{env:NAME}` values are encoded as filename components, without
  changing the recording metadata. Missing or whitespace-only values use `_`,
  or the literal template text supplied by `{env:NAME?fallback}`. An explicit
  empty fallback is allowed only where it cannot leave an empty path component.

  Startup validation rejects malformed env placeholders and literal `?` in
  rendered keys, which the S3 client would interpret as a query delimiter.
  Env names use the same `[A-Z0-9_]+` rule as recording metadata.
  """

  use Asciinema.Config

  @default_asciicast_tpl "recordings/{username}/{year}/{month}/{day}/{id}.{ext}"
  @env_var ~r/\{env:[A-Z0-9_]+(?:\?[^{}]*)?\}/

  @doc "Rejects invalid upload path templates before application supervision starts."
  def validate_config! do
    tpl = config(:recording, @default_asciicast_tpl)

    # Check before other substitutions so nested placeholders cannot hide malformed syntax.
    if tpl |> String.replace(@env_var, "") |> String.contains?("{env:") do
      raise ArgumentError, "invalid upload path template: malformed env placeholder"
    end

    # Fallbacks are the only substitutions that can introduce empty or dot segments.
    # Nonblank env values are encoded; the other placeholders are always nonempty.
    vars =
      ~w({username} {id} {year} {month} {day} {ext})
      |> Map.new(&{&1, "_"})
      |> Map.put("{shard}", "_/_")

    path = interpolate(tpl, vars, %{})

    if Path.type(path) != :relative or String.contains?(path, ["\0", "?"]) or
         Enum.any?(String.split(path, "/"), &(&1 in ["", ".", ".."])) do
      raise ArgumentError,
            "invalid upload path template: must produce a relative file path without " <>
              "empty, '.' or '..' components, NUL bytes or literal '?'"
    end

    :ok
  end

  def path(asciicast) do
    :recording
    |> config(@default_asciicast_tpl)
    |> path(asciicast)
  end

  defp path(tpl, asciicast) do
    time = asciicast.inserted_at

    vars = %{
      "{username}" => asciicast.user.username || "_user#{asciicast.user_id}",
      "{id}" => to_string(asciicast.id),
      "{year}" => to_string(time.year),
      "{month}" => String.pad_leading(to_string(time.month), 2, "0"),
      "{day}" => String.pad_leading(to_string(time.day), 2, "0"),
      "{shard}" => shard(asciicast.id),
      "{ext}" => ext(asciicast.version, asciicast.compressed)
    }

    interpolate(tpl, vars, asciicast.env || %{})
  end

  defp interpolate(tpl, vars, env) do
    tpl
    |> String.replace(Map.keys(vars), &Map.get(vars, &1))
    |> String.replace(@env_var, &resolve_env_var(&1, env))
  end

  defp shard(id) do
    <<a::binary-size(2), b::binary-size(2)>> =
      id
      |> Integer.to_string(10)
      |> String.pad_leading(4, "0")
      |> String.reverse()
      |> String.slice(0, 4)

    "#{a}/#{b}"
  end

  defp ext(1, compressed), do: if(compressed, do: "json.zst", else: "json")
  defp ext(_, compressed), do: if(compressed, do: "cast.zst", else: "cast")

  defp resolve_env_var(match, env) do
    rest = String.slice(match, 5..-2//1)

    {name, fallback} =
      case String.split(rest, "?", parts: 2) do
        [name, fallback] ->
          {name, fallback}

        [name] ->
          {name, "_"}
      end

    value = Map.get(env, name, "")

    if String.trim(value) == "" do
      fallback
    else
      encode_component(value)
    end
  end

  # Env values are filename components, not paths. Encode literal percent signs too.
  defp encode_component("."), do: "%2E"
  defp encode_component(".."), do: "%2E%2E"
  defp encode_component(value), do: URI.encode(value, &URI.char_unreserved?/1)
end
