defmodule Asciinema.Workers.UpdateFtsContentTest do
  use Asciinema.DataCase, async: true
  use Oban.Testing, repo: Asciinema.Repo

  import Asciinema.Factory

  alias Asciinema.Recordings
  alias Asciinema.Recordings.Query
  alias Asciinema.Workers.UpdateFtsContent

  describe "perform/1" do
    @tag :tmp_dir
    test "cancels an unsafe stored path", %{tmp_dir: tmp_dir} do
      Asciinema.AppEnv.put(Asciinema.FileStore.Local, path: Path.join(tmp_dir, "store"))
      asciicast = insert(:asciicast, path: "../outside.cast")

      assert perform_job(UpdateFtsContent, %{asciicast_id: asciicast.id}) ==
               {:cancel, :invalid_store_path}
    end

    test "makes the recording content searchable" do
      asciicast = insert(:asciicast_v3) |> with_file()

      assert perform_job(UpdateFtsContent, %{asciicast_id: asciicast.id}) == :ok

      results =
        %Query{scope: :system, filters: [{:full_text, {:search, "foo"}}]}
        |> Recordings.list(10)

      assert Enum.map(results, & &1.id) == [asciicast.id]
    end

    test "discards the job when the recording is gone" do
      assert perform_job(UpdateFtsContent, %{asciicast_id: -1}) == :discard
    end
  end
end
