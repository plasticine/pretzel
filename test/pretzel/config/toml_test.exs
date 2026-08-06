defmodule Pretzel.Config.TomlTest do
  use ExUnit.Case, async: true

  alias Pretzel.Config.Toml
  alias Pretzel.Error

  @moduletag :toml

  setup do
    directory =
      Path.join(
        System.tmp_dir!(),
        "pretzel-toml-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)

    %{directory: directory}
  end

  describe "path resolution" do
    test "names pretzel.toml inside the given directory", %{directory: directory} do
      assert Toml.default_path(directory) == Path.join(directory, "pretzel.toml")
    end

    test "expands a relative default path" do
      assert Toml.default_path(".") == Path.join(File.cwd!(), "pretzel.toml")
    end

    test "expands a relative selected path against the working directory" do
      resolved = Toml.resolve("stack/pretzel.toml", "/projects/demo")

      assert resolved.path == "/projects/demo/stack/pretzel.toml"
      assert resolved.directory == "/projects/demo/stack"
    end

    test "keeps an absolute selected path" do
      resolved = Toml.resolve("/projects/demo/pretzel.toml", "/somewhere/else")

      assert resolved.path == "/projects/demo/pretzel.toml"
      assert resolved.directory == "/projects/demo"
    end

    test "accepts another file name" do
      resolved = Toml.resolve("/projects/demo/staging.toml", "/projects")

      assert resolved.path == "/projects/demo/staging.toml"
      assert resolved.directory == "/projects/demo"
    end

    test "removes traversal segments", %{directory: directory} do
      resolved = Toml.resolve("nested/../pretzel.toml", directory)

      assert resolved.path == Path.join(directory, "pretzel.toml")
    end
  end

  describe "decoding" do
    test "decodes a document with string keys", %{directory: directory} do
      path =
        write(directory, """
        version = 1

        [[processes]]
        name = "api"
        command = "server"
        args = ["--port", "4000"]

        [processes.env]
        MIX_ENV = "dev"
        """)

      assert {:ok, document} = Toml.decode_file(path)

      assert document == %{
               "version" => 1,
               "processes" => [
                 %{
                   "name" => "api",
                   "command" => "server",
                   "args" => ["--port", "4000"],
                   "env" => %{"MIX_ENV" => "dev"}
                 }
               ]
             }
    end

    test "reports a missing file with its absolute path", %{directory: directory} do
      path = Path.join(directory, "pretzel.toml")

      assert {:error, %Error{} = error} = Toml.decode_file(path)
      assert error.path == path
      assert error.message =~ "could not read"
      assert error.correction != nil
    end

    test "reports an unreadable file", %{directory: directory} do
      path = Path.join(directory, "pretzel.toml")
      File.mkdir_p!(path)

      assert {:error, %Error{} = error} = Toml.decode_file(path)
      assert error.path == path
      assert error.message =~ "could not read"
    end

    test "reports invalid TOML with the absolute path and source coordinates", %{
      directory: directory
    } do
      path = write(directory, "version = \n")

      assert {:error, %Error{} = error} = Toml.decode_file(path)
      assert error.path == path
      assert error.message =~ path
      assert error.message =~ "line 2"
    end

    test "reports a duplicate key without promising coordinates", %{directory: directory} do
      path = write(directory, "version = 1\nversion = 2\n")

      assert {:error, %Error{} = error} = Toml.decode_file(path)
      assert error.path == path
      assert error.message =~ "cannot redefine key"
    end
  end

  describe "rejected value types" do
    test "rejects a bare date", %{directory: directory} do
      path = write(directory, "released = 2026-08-06\n")

      assert {:error, %Error{} = error} = Toml.decode_file(path)
      assert error.field == "released"
      assert error.message =~ "date"
      assert error.correction =~ "Quote the value"
    end

    test "rejects a bare time", %{directory: directory} do
      path = write(directory, "starts = 07:32:00\n")

      assert {:error, %Error{field: "starts"}} = Toml.decode_file(path)
    end

    test "rejects a local date and time", %{directory: directory} do
      path = write(directory, "at = 2026-08-06T07:32:00\n")

      assert {:error, %Error{field: "at"}} = Toml.decode_file(path)
    end

    test "rejects an offset date and time", %{directory: directory} do
      path = write(directory, "at = 2026-08-06T07:32:00Z\n")

      assert {:error, %Error{field: "at"}} = Toml.decode_file(path)
    end

    test "rejects positive infinity", %{directory: directory} do
      path = write(directory, "ratio = inf\n")

      assert {:error, %Error{} = error} = Toml.decode_file(path)
      assert error.field == "ratio"
      assert error.message =~ "infinite"
    end

    test "rejects negative infinity", %{directory: directory} do
      path = write(directory, "ratio = -inf\n")

      assert {:error, %Error{field: "ratio", message: message}} = Toml.decode_file(path)
      assert message =~ "infinite"
    end

    test "rejects a not-a-number value", %{directory: directory} do
      path = write(directory, "ratio = nan\n")

      assert {:error, %Error{} = error} = Toml.decode_file(path)
      assert error.field == "ratio"
      assert error.message =~ "not-a-number"
    end

    test "names the key path of a rejected value inside an array of tables", %{
      directory: directory
    } do
      path =
        write(directory, """
        version = 1

        [[processes]]
        name = "api"
        released = 2026-08-06
        """)

      assert {:error, %Error{field: "processes[0].released"}} = Toml.decode_file(path)
    end

    test "names the key path of a rejected value inside a nested table", %{directory: directory} do
      path =
        write(directory, """
        [settings.logs]
        time_retention = 2026-08-06
        """)

      assert {:error, %Error{field: "settings.logs.time_retention"}} = Toml.decode_file(path)
    end

    test "names the index of a rejected value inside an array", %{directory: directory} do
      path = write(directory, "args = [\"--port\", 2026-08-06]\n")

      assert {:error, %Error{field: "args[1]"}} = Toml.decode_file(path)
    end

    test "accepts a quoted value that looks like a date", %{directory: directory} do
      path = write(directory, ~s(released = "2026-08-06"\n))

      assert {:ok, %{"released" => "2026-08-06"}} = Toml.decode_file(path)
    end

    test "accepts an ordinary float", %{directory: directory} do
      path = write(directory, "ratio = 1.5\n")

      assert {:ok, %{"ratio" => 1.5}} = Toml.decode_file(path)
    end
  end

  describe "decoder safety" do
    test "creates no atom from a document key or value", %{directory: directory} do
      key = "pretzel_novel_key_#{System.unique_integer([:positive])}"
      value = "pretzel_novel_value_#{System.unique_integer([:positive])}"
      path = write(directory, ~s(#{key} = "#{value}"\n))

      assert {:ok, document} = Toml.decode_file(path)
      assert document == %{key => value}

      assert_raise ArgumentError, fn -> String.to_existing_atom(key) end
      assert_raise ArgumentError, fn -> String.to_existing_atom(value) end
    end

    test "stores Elixir source in a value as text", %{directory: directory} do
      path = write(directory, ~s|command = "System.halt(99)"\n|)

      assert {:ok, %{"command" => "System.halt(99)"}} = Toml.decode_file(path)
    end

    test "rejects an Elixir configuration file instead of evaluating it", %{directory: directory} do
      path = Path.join(directory, "pretzel.exs")
      File.write!(path, ~s(%{processes: [%{name: "api"}]}\n))

      assert {:error, %Error{}} = Toml.decode_file(path)
    end
  end

  defp write(directory, contents) do
    path = Path.join(directory, "pretzel.toml")
    File.write!(path, contents)
    path
  end
end
