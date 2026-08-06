defmodule Pretzel.ConfigTest do
  use ExUnit.Case, async: true

  alias Pretzel.Config
  alias Pretzel.Config.Definition
  alias Pretzel.Config.Process
  alias Pretzel.Config.ReadyCheck
  alias Pretzel.Config.ReadyCheck.Delay
  alias Pretzel.Error

  setup do
    directory =
      Path.join(
        System.tmp_dir!(),
        "pretzel-config-test-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(Path.join(directory, "services/web"))
    on_exit(fn -> File.rm_rf!(directory) end)

    %{directory: directory}
  end

  describe "load/1" do
    test "decodes TOML and returns ordered validated process records", %{directory: directory} do
      path =
        write_toml(directory, """
        version = 1

        [[processes]]
        name = "database"
        command = "postgres"

        [processes.ready]

        [[processes.ready.checks]]
        type = "delay"
        duration = "1s"

        [[processes]]
        name = "web"
        command = "mix"
        args = ["phx.server"]
        cwd = "services/web"
        unset_env = ["DATABASE_URL"]
        depends_on = ["database"]

        [processes.env]
        MIX_ENV = "dev"
        """)

      assert {:ok, %Definition{} = config} = Config.load(path)
      assert config.path == Path.expand(path)
      assert [database, web] = config.processes

      assert %Process{
               name: "database",
               command: "postgres",
               args: [],
               cwd: directory,
               env: %{},
               unset_env: [],
               depends_on: [],
               ready: %ReadyCheck{timeout_ms: 30_000, checks: [%Delay{duration_ms: 1_000}]}
             } = database

      assert %Process{
               name: "web",
               command: "mix",
               args: ["phx.server"],
               cwd: web_directory,
               env: %{"MIX_ENV" => "dev"},
               unset_env: ["DATABASE_URL"],
               depends_on: ["database"],
               ready: nil
             } = web

      assert web_directory == Path.join(directory, "services/web")
    end

    test "returns the first deterministic schema error", %{directory: directory} do
      path =
        write_toml(directory, """
        version = 1
        zeta = true
        alpha = true
        processes = []
        """)

      assert {:error, %Error{} = error} = Config.load(path)
      assert error.path == Path.expand(path)
      assert error.field == "alpha"
      assert error.message =~ "unknown field"
    end

    test "rejects unsupported schema versions", %{directory: directory} do
      path = write_toml(directory, "version = 2\nprocesses = []\n")

      assert {:error, %Error{field: "version"} = error} = Config.load(path)
      assert error.message =~ "integer 1"
      assert error.correction == "Set version = 1."
    end

    test "rejects Elixir configuration without evaluating it", %{directory: directory} do
      marker = Path.join(directory, "evaluated")
      path = Path.join(directory, "pretzel.exs")
      File.write!(path, "File.write!(#{inspect(marker)}, \"evaluated\")\n%{processes: []}\n")

      assert {:error, %Error{} = error} = Config.load(path)
      assert error.path == Path.expand(path)
      refute File.exists?(marker)
    end

    test "reports unreadable and invalid TOML files through the TOML boundary", %{
      directory: directory
    } do
      missing = Path.join(directory, "missing.toml")
      assert {:error, %Error{path: ^missing} = missing_error} = Config.load(missing)
      assert missing_error.message =~ "could not read"

      invalid = write_toml(directory, "version = [\n")
      assert {:error, %Error{path: ^invalid} = invalid_error} = Config.load(invalid)
      assert invalid_error.message =~ "not valid TOML"
    end

    test "rejects non-string paths actionably" do
      assert {:error, %Error{} = error} = Config.load(:pretzel)
      assert error.path == ":pretzel"
      assert error.field == nil
      assert error.message =~ "path must be a string"
      assert error.correction =~ "TOML"
    end
  end

  defp write_toml(directory, contents) do
    path = Path.join(directory, "pretzel.toml")
    File.write!(path, contents)
    path
  end
end
