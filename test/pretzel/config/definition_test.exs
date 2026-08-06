defmodule Pretzel.Config.DefinitionTest do
  use ExUnit.Case, async: true

  alias Pretzel.Config
  alias Pretzel.Config.Definition
  alias Pretzel.Config.Settings
  alias Pretzel.DependencyGraph
  alias Pretzel.Error

  setup do
    directory =
      Path.join(
        System.tmp_dir!(),
        "pretzel-definition-test-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)

    %{directory: directory}
  end

  test "loads one complete immutable definition after schema and graph validation", %{
    directory: directory
  } do
    path =
      write_toml(directory, """
      version = 1

      [settings.logs]
      format = "json"

      [settings.tui]
      theme = "light"

      [[processes]]
      name = "database"
      command = "postgres"

      [processes.ready]

      [[processes.ready.checks]]
      type = "delay"
      duration = "1s"

      [[processes]]
      name = "web"
      command = "server"
      depends_on = ["database"]
      """)

    assert {:ok, %Definition{} = definition} = Config.load(path)
    assert definition.path == Path.expand(path)
    assert definition.directory == directory
    assert is_integer(definition.generation) and definition.generation > 0
    assert Enum.map(definition.processes, & &1.name) == ["database", "web"]
    assert Map.keys(definition.process_by_name) |> Enum.sort() == ["database", "web"]

    Enum.each(definition.processes, fn process ->
      assert Map.fetch!(definition.process_by_name, process.name) == process
    end)

    assert DependencyGraph.topological_order(definition.graph) == ["database", "web"]
    assert %Settings{} = definition.settings
    assert definition.settings.logs.format == :json
    assert definition.settings.tui.theme == "light"
    assert Enum.all?(definition.processes, &(&1.logs.format == :json))
  end

  test "each successful load creates a new monotonic stack generation", %{directory: directory} do
    path = write_toml(directory, "version = 1\nprocesses = []\n")

    assert {:ok, first} = Config.load(path)
    assert {:ok, second} = Config.load(path)

    assert second.generation > first.generation
    assert first.path == second.path
    assert first.graph != nil
    assert second.graph != nil
  end

  test "returns an error instead of a partial definition when graph validation fails", %{
    directory: directory
  } do
    path =
      write_toml(directory, """
      version = 1

      [[processes]]
      name = "web"
      command = "server"

      [[processes]]
      name = "web"
      command = "worker"
      """)

    assert {:error, %Error{field: "name"} = error} = Config.load(path)
    assert error.message =~ "unique"
  end

  defp write_toml(directory, contents) do
    path = Path.join(directory, "pretzel.toml")
    File.write!(path, contents)
    path
  end
end
