defmodule Asciinema.FileStore.Local do
  use Asciinema.Config

  @behaviour Asciinema.FileStore

  @impl true
  def uri(path) do
    with {:ok, abs_path} <- full_path(path) do
      "file://" <> abs_path
    end
  end

  @impl true
  def put_file(dst_path, src_local_path, _content_type) do
    with {:ok, full_dst_path} <- full_path(dst_path),
         :ok <- File.mkdir_p(Path.dirname(full_dst_path)) do
      # Temp file in same directory ensures same filesystem for atomic rename
      tmp_path = "#{full_dst_path}.#{System.unique_integer([:positive])}.tmp"

      try do
        with {:ok, _} <- File.copy(src_local_path, tmp_path) do
          File.rename(tmp_path, full_dst_path)
        end
      after
        # Clean up temp file if it still exists
        File.rm(tmp_path)
      end
    end
  end

  @impl true
  def move_file(from_path, to_path) do
    with {:ok, full_from_path} <- full_path(from_path),
         {:ok, full_to_path} <- full_path(to_path),
         :ok <- File.mkdir_p(Path.dirname(full_to_path)) do
      File.rename(full_from_path, full_to_path)
    end
  end

  @impl true
  def delete_file(path) do
    with {:ok, full_path} <- full_path(path) do
      File.rm(full_path)
    end
  end

  defp full_path(path) do
    root = Path.expand(config(:path))

    # Reject dot segments rather than letting safe_relative/2 normalize them.
    with :relative <- Path.type(path),
         false <- String.contains?(path, "\0"),
         false <- Enum.any?(Path.split(path), &(&1 in [".", ".."])),
         {:ok, relative_path} when relative_path != "" <- Path.safe_relative(path, root) do
      {:ok, Path.join(root, relative_path)}
    else
      _ -> {:error, :invalid_store_path}
    end
  end
end
