defmodule Asciinema.Recordings.PathsTest do
  use ExUnit.Case, async: true
  import Asciinema.Factory
  alias Asciinema.AppEnv
  alias Asciinema.Recordings.Paths

  describe "path/1" do
    test "returns path with json ext for asciicast v1" do
      now = DateTime.utc_now()
      date = Calendar.strftime(now, "%Y/%m/%d")
      asciicast = build_asciicast(version: 1, inserted_at: now)

      path = Paths.path(asciicast)

      assert path == "recordings/foo/#{date}/123.json"
    end

    test "returns path with json.zst ext for compressed asciicast v1" do
      now = DateTime.utc_now()
      date = Calendar.strftime(now, "%Y/%m/%d")
      asciicast = build_asciicast(version: 1, compressed: true, inserted_at: now)

      path = Paths.path(asciicast)

      assert path == "recordings/foo/#{date}/123.json.zst"
    end

    test "returns path with cast ext for asciicast v2" do
      now = DateTime.utc_now()
      date = Calendar.strftime(now, "%Y/%m/%d")
      asciicast = build_asciicast(version: 2, inserted_at: now)

      path = Paths.path(asciicast)

      assert path == "recordings/foo/#{date}/123.cast"
    end

    test "returns path with cast.zst ext for compressed asciicast v2" do
      now = DateTime.utc_now()
      date = Calendar.strftime(now, "%Y/%m/%d")
      asciicast = build_asciicast(version: 2, compressed: true, inserted_at: now)

      path = Paths.path(asciicast)

      assert path == "recordings/foo/#{date}/123.cast.zst"
    end

    test "uses last 4 digits (reversed) for {shard} token - short id" do
      AppEnv.put(Paths, recording: "asciicasts/{shard}/{id}.{ext}")
      asciicast = build_asciicast(id: 1)

      path = Paths.path(asciicast)

      assert path == "asciicasts/10/00/1.cast"
    end

    test "uses last 4 digits (reversed) for {shard} token - long id" do
      AppEnv.put(Paths, recording: "asciicasts/{shard}/{id}.{ext}")
      asciicast = build_asciicast(id: 12_345)

      path = Paths.path(asciicast)

      assert path == "asciicasts/54/32/12345.cast"
    end

    test "interpolates env vars" do
      AppEnv.put(Paths,
        recording: "recordings/{env:A_YES}-{env:A_NOPE?nope}-{env:NADA?}/{id}.{ext}"
      )

      asciicast = build_asciicast(env: %{"A_YES" => "yes"})

      path = Paths.path(asciicast)

      assert path == "recordings/yes-nope-/123.cast"
    end

    for {value, encoded} <- [
          {"team%2Fapi", "team%252Fapi"},
          {"../../outside", "..%2F..%2Foutside"},
          {".", "%2E"},
          {"..", "%2E%2E"},
          {"team\\api", "team%5Capi"},
          {"nul\0byte", "nul%00byte"},
          {"release.1", "release.1"},
          {"not?set", "not%3Fset"},
          {" a ", "%20a%20"}
        ] do
      test "encodes env value #{inspect(value)} as a single path component" do
        AppEnv.put(Paths, recording: "recordings/{env:PROJECT}/{id}.{ext}")
        asciicast = build_asciicast(env: %{"PROJECT" => unquote(value)})

        assert Paths.path(asciicast) == "recordings/#{unquote(encoded)}/123.cast"
      end
    end

    test "uses the default directory for missing and blank env values" do
      AppEnv.put(Paths, recording: "recordings/{env:PROJECT}/{id}.{ext}")

      for env <- [nil, %{}, %{"PROJECT" => ""}, %{"PROJECT" => " \t\n\u00A0"}] do
        asciicast = build_asciicast(env: env)
        assert Paths.path(asciicast) == "recordings/_/123.cast"
      end
    end

    test "uses an explicit fallback for missing and blank env values" do
      AppEnv.put(Paths, recording: "recordings/{env:PROJECT?other}/{id}.{ext}")

      for env <- [%{}, %{"PROJECT" => " \t"}] do
        assert Paths.path(build_asciicast(env: env)) == "recordings/other/123.cast"
      end
    end

    test "preserves a literal fallback but encodes the equivalent supplied value" do
      AppEnv.put(Paths, recording: "recordings/{env:PROJECT?team/api}/{id}.{ext}")

      assert Paths.path(build_asciicast(env: %{})) == "recordings/team/api/123.cast"

      assert Paths.path(build_asciicast(env: %{"PROJECT" => "team/api"})) ==
               "recordings/team%2Fapi/123.cast"
    end
  end

  describe "validate_config!/0" do
    test "accepts the default template" do
      assert :ok = Paths.validate_config!()
    end

    for template <- [
          "recordings/{env:PROJECT}/{id}.{ext}",
          "recordings/{env:PROJECT?team/api}/{id}.{ext}",
          "recordings/build-{env:LABEL?}/{id}.{ext}",
          "recordings/{shard}/{id}.{ext}"
        ] do
      test "accepts #{inspect(template)}" do
        AppEnv.put(Paths, recording: unquote(template))
        assert :ok = Paths.validate_config!()
      end
    end

    for template <- [
          "",
          "/recordings/{id}.{ext}",
          "recordings/./{id}.{ext}",
          "recordings/\0/{id}.{ext}",
          "recordings/{env:LABEL?}/{id}.{ext}",
          "recordings/{env:PROJECT?team/../other}/{id}.{ext}",
          "recordings/{env:TEAM?not?set}/{id}.{ext}",
          "recordings/{env:TEAM-NAME}/{id}.{ext}",
          "recordings/{env:project}/{id}.{ext}",
          "recordings/{env:TEAM?{id}}/{id}.{ext}",
          "recordings/{env:TEAM/{id}.{ext}"
        ] do
      test "rejects #{inspect(template)}" do
        AppEnv.put(Paths, recording: unquote(template))

        assert_raise ArgumentError, ~r/invalid upload path template/, fn ->
          Paths.validate_config!()
        end
      end
    end
  end

  defp build_asciicast(overrides) do
    attrs =
      Keyword.merge(
        [
          id: 123,
          version: 2,
          inserted_at: DateTime.utc_now(),
          user: build(:user, username: "foo")
        ],
        overrides
      )

    build(:asciicast, attrs)
  end
end
