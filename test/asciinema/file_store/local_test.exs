defmodule Asciinema.FileStore.LocalTest do
  use ExUnit.Case, async: true
  alias Asciinema.AppEnv
  alias Asciinema.FileStore.Local

  setup :set_local_path

  defp set_local_path(%{tmp_dir: tmp_dir}) do
    store_root = Path.join(tmp_dir, "store")
    AppEnv.put(Local, path: store_root)

    {:ok, store_root: store_root}
  end

  describe "put_file/3" do
    @tag :tmp_dir
    test "rejects a destination outside the store without overwriting it", %{tmp_dir: tmp_dir} do
      src_path = Path.join(tmp_dir, "source.txt")
      outside_path = Path.join(tmp_dir, "outside.txt")
      File.write!(src_path, "upload")
      File.write!(outside_path, "sentinel")

      assert {:error, :invalid_store_path} =
               Local.put_file("../outside.txt", src_path, "text/plain")

      assert File.read!(outside_path) == "sentinel"
    end

    @tag :tmp_dir
    test "copies a file into the local store", %{tmp_dir: tmp_dir, store_root: store_root} do
      src_path = Path.join(tmp_dir, "source.txt")
      File.write!(src_path, "hello")

      assert :ok = Local.put_file("dst/hello.txt", src_path, "text/plain")
      assert File.read!(Path.join(store_root, "dst/hello.txt")) == "hello"
    end
  end

  describe "move_file/2" do
    @tag :tmp_dir
    test "moves a file inside the local store", %{store_root: store_root} do
      src_path = Path.join(store_root, "src.txt")
      File.mkdir_p!(Path.dirname(src_path))
      File.write!(src_path, "hello")

      assert :ok = Local.move_file("src.txt", "dst/moved.txt")
      refute File.exists?(src_path)
      assert File.read!(Path.join(store_root, "dst/moved.txt")) == "hello"
    end
  end

  describe "delete_file/1" do
    @tag :tmp_dir
    test "removes a file from the local store", %{store_root: store_root} do
      path = Path.join(store_root, "file.txt")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "hello")

      assert :ok = Local.delete_file("file.txt")
      refute File.exists?(path)
    end
  end

  describe "uri/1" do
    @tag :tmp_dir
    test "returns an absolute file URI", %{store_root: store_root} do
      assert Local.uri("nested/hello.txt") == "file://#{store_root}/nested/hello.txt"
    end
  end

  describe "unsafe paths" do
    @describetag :tmp_dir

    for path <- [
          "../outside.txt",
          "nested/../inside.txt",
          "nested/./inside.txt",
          "",
          "nul\0byte"
        ] do
      test "rejects #{inspect(path)}" do
        assert {:error, :invalid_store_path} = Local.uri(unquote(path))
      end
    end

    test "rejects absolute paths", %{tmp_dir: tmp_dir} do
      assert {:error, :invalid_store_path} = Local.uri(Path.join(tmp_dir, "outside.txt"))
    end

    test "guards deletes and both sides of moves before changing files", %{
      tmp_dir: tmp_dir,
      store_root: store_root
    } do
      File.mkdir_p!(store_root)
      File.write!(Path.join(store_root, "inside.txt"), "inside")
      File.write!(Path.join(tmp_dir, "outside.txt"), "outside")
      unsafe_path = "../outside.txt"

      assert {:error, :invalid_store_path} = Local.delete_file(unsafe_path)
      assert {:error, :invalid_store_path} = Local.move_file(unsafe_path, "new/destination.txt")
      assert {:error, :invalid_store_path} = Local.move_file("inside.txt", unsafe_path)

      assert File.read!(Path.join(store_root, "inside.txt")) == "inside"
      assert File.read!(Path.join(tmp_dir, "outside.txt")) == "outside"
      assert File.ls!(store_root) == ["inside.txt"]
    end

    test "rejects a directory symlink escaping the root",
         %{tmp_dir: tmp_dir, store_root: store_root} do
      File.mkdir_p!(store_root)
      File.write!(Path.join(tmp_dir, "outside.txt"), "outside")
      File.ln_s!(tmp_dir, Path.join(store_root, "link"))

      assert {:error, :invalid_store_path} = Local.uri("link/outside.txt")
      assert {:error, :invalid_store_path} = Local.uri("link/new/file.txt")
    end

    test "rejects a file symlink escaping the root",
         %{tmp_dir: tmp_dir, store_root: store_root} do
      File.mkdir_p!(store_root)
      File.write!(Path.join(tmp_dir, "outside.txt"), "outside")
      File.ln_s!(Path.join(tmp_dir, "outside.txt"), Path.join(store_root, "link"))

      assert {:error, :invalid_store_path} = Local.uri("link")
    end
  end
end
