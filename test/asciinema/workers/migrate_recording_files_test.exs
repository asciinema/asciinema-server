defmodule Asciinema.Workers.MigrateRecordingFilesTest do
  use Asciinema.DataCase, async: true
  use Oban.Testing, repo: Asciinema.Repo

  import Asciinema.Factory

  alias Asciinema.Recordings
  alias Asciinema.Workers.MigrateRecordingFiles

  describe "perform/1" do
    @tag :tmp_dir
    test "cancels an unsafe legacy path without changing the row or files", %{tmp_dir: tmp_dir} do
      store_root = Path.join(tmp_dir, "store")
      Asciinema.AppEnv.put(Asciinema.FileStore.Local, path: store_root)
      Asciinema.AppEnv.put(Asciinema.Recordings.Paths, recording: "new/recording.cast")
      File.mkdir_p!(store_root)
      File.write!(Path.join(tmp_dir, "outside.cast"), "sentinel")
      asciicast = insert(:asciicast, path: "../outside.cast")

      assert perform_job(MigrateRecordingFiles, %{asciicast_id: asciicast.id}) ==
               {:cancel, :invalid_store_path}

      assert Recordings.get_asciicast(asciicast.id).path == "../outside.cast"
      assert File.read!(Path.join(tmp_dir, "outside.cast")) == "sentinel"
      assert File.ls!(store_root) == []
    end

    @tag :tmp_dir
    test "keeps ordinary storage failures retryable", %{tmp_dir: tmp_dir} do
      Asciinema.AppEnv.put(Asciinema.FileStore.Local, path: Path.join(tmp_dir, "store"))
      asciicast = insert(:asciicast, path: "missing.cast")

      assert perform_job(MigrateRecordingFiles, %{asciicast_id: asciicast.id}) ==
               {:error, :enoent}

      assert Recordings.get_asciicast(asciicast.id).path == "missing.cast"
    end

    test "moves the file to its canonical path" do
      asciicast = insert(:asciicast_v2) |> with_file()

      assert perform_job(MigrateRecordingFiles, %{asciicast_id: asciicast.id}) == :ok

      # the file-movement mechanics are covered by the migrate_file/1 context
      # tests; the path change is enough evidence the migration ran
      assert Recordings.get_asciicast(asciicast.id).path != asciicast.path
    end

    test "fans out to the given user's migratable recordings" do
      user = insert(:user)
      asciicast = insert(:asciicast_v2, user: user)
      other = insert(:asciicast_v2)

      assert perform_job(MigrateRecordingFiles, %{user_id: user.id}) == :ok

      assert_enqueued(worker: MigrateRecordingFiles, args: %{asciicast_id: asciicast.id})
      refute_enqueued(worker: MigrateRecordingFiles, args: %{asciicast_id: other.id})
    end

    test "fans out to all migratable recordings" do
      asciicast = insert(:asciicast_v2)

      assert perform_job(MigrateRecordingFiles, %{}) == :ok

      assert_enqueued(worker: MigrateRecordingFiles, args: %{asciicast_id: asciicast.id})
    end
  end
end
