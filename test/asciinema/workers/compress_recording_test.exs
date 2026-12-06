defmodule Asciinema.Workers.CompressRecordingTest do
  use Asciinema.DataCase, async: true
  use Oban.Testing, repo: Asciinema.Repo

  import Asciinema.Factory

  alias Asciinema.Recordings
  alias Asciinema.Workers.CompressRecording

  describe "perform/1" do
    @tag :tmp_dir
    test "cancels an unsafe stored path", %{tmp_dir: tmp_dir} do
      Asciinema.AppEnv.put(Asciinema.FileStore.Local, path: Path.join(tmp_dir, "store"))
      asciicast = insert(:asciicast_v2, path: "../outside.cast", compressed: false)

      assert perform_job(CompressRecording, %{asciicast_id: asciicast.id}) ==
               {:cancel, :invalid_store_path}
    end

    test "compresses the recording file" do
      asciicast = insert(:asciicast_v2, compressed: false) |> with_file()

      assert perform_job(CompressRecording, %{asciicast_id: asciicast.id}) == :ok

      assert Recordings.get_asciicast(asciicast.id).compressed
    end

    @tag :tmp_dir
    test "cancels a rejected destination without changing the source", %{tmp_dir: tmp_dir} do
      Asciinema.AppEnv.put(Asciinema.FileStore.Local, path: Path.join(tmp_dir, "store"))
      Asciinema.AppEnv.put(Asciinema.Recordings.Paths, recording: "../outside.cast")
      asciicast = insert(:asciicast_v2, compressed: false) |> with_file()
      source_path = Recordings.get_cast_path!(asciicast)
      original = File.read!(source_path)

      assert perform_job(CompressRecording, %{asciicast_id: asciicast.id}) ==
               {:cancel, :invalid_store_path}

      assert Recordings.get_asciicast(asciicast.id).path == asciicast.path
      assert File.read!(source_path) == original
      refute File.exists?(Path.join(tmp_dir, "outside.cast"))
    end

    test "discards the job when the recording is gone" do
      assert perform_job(CompressRecording, %{asciicast_id: -1}) == :discard
    end
  end
end
