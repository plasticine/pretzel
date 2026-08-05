defmodule Pretzel.DependencyGraphTest do
  use ExUnit.Case, async: true

  alias Pretzel.Config.HealthCheck
  alias Pretzel.Config.Process
  alias Pretzel.DependencyGraph

  describe "new/1" do
    test "rejects duplicate process names" do
      processes = [process("web"), process("web")]

      assert {:error, {:duplicate_process, "web"}} = DependencyGraph.new(processes)
    end

    test "rejects duplicate dependency names" do
      processes = [
        healthy_process("database"),
        process("web", ["database", "database"])
      ]

      assert {:error, {:duplicate_dependency, "web", "database"}} =
               DependencyGraph.new(processes)
    end

    test "rejects missing dependencies" do
      processes = [process("web", ["database"])]

      assert {:error, {:missing_dependency, "web", "database"}} =
               DependencyGraph.new(processes)
    end

    test "rejects self-dependencies" do
      processes = [healthy_process("web", ["web"])]

      assert {:error, {:self_dependency, "web"}} = DependencyGraph.new(processes)
    end

    test "rejects dependency cycles with a deterministic cycle path" do
      processes = [
        healthy_process("database", ["api"]),
        healthy_process("api", ["web"]),
        healthy_process("web", ["database"])
      ]

      assert {:error, {:cycle, ["database", "api", "web", "database"]}} =
               DependencyGraph.new(processes)
    end

    test "rejects depended-on processes without health checks" do
      processes = [process("database"), process("web", ["database"])]

      assert {:error, {:dependency_without_health_check, "database", "web"}} =
               DependencyGraph.new(processes)
    end
  end

  describe "lifecycle ordering" do
    test "topological order is stable with declaration order breaking ties" do
      graph =
        graph!([
          process("web", ["database"]),
          process("worker", ["database"]),
          healthy_process("database"),
          process("metrics")
        ])

      assert DependencyGraph.topological_order(graph) == [
               "database",
               "web",
               "worker",
               "metrics"
             ]
    end

    test "shutdown order reverses the stable topological order" do
      graph =
        graph!([
          process("web", ["database"]),
          process("worker", ["database"]),
          healthy_process("database"),
          process("metrics")
        ])

      assert DependencyGraph.shutdown_order(graph) == [
               "metrics",
               "worker",
               "web",
               "database"
             ]
    end
  end

  describe "dependency_closure/2" do
    test "returns only transitive dependencies and the target in startup order" do
      graph = closure_graph()

      assert DependencyGraph.dependency_closure(graph, "web") == [
               "database",
               "cache",
               "api",
               "web"
             ]
    end

    test "returns only the target when it has no dependencies" do
      graph = closure_graph()

      assert DependencyGraph.dependency_closure(graph, "metrics") == ["metrics"]
    end
  end

  describe "dependant_closure/2" do
    test "returns only transitive dependants and the target in shutdown order" do
      graph = closure_graph()

      assert DependencyGraph.dependant_closure(graph, "database") == [
               "web",
               "worker",
               "api",
               "database"
             ]
    end

    test "returns only the target when it has no dependants" do
      graph = closure_graph()

      assert DependencyGraph.dependant_closure(graph, "metrics") == ["metrics"]
    end
  end

  defp closure_graph do
    graph!([
      healthy_process("database"),
      healthy_process("cache"),
      healthy_process("api", ["database", "cache"]),
      process("worker", ["database"]),
      process("web", ["api"]),
      process("metrics")
    ])
  end

  defp graph!(processes) do
    assert {:ok, graph} = DependencyGraph.new(processes)
    graph
  end

  defp healthy_process(name, depends_on \\ []) do
    process(name, depends_on, %HealthCheck{command: "true"})
  end

  defp process(name, depends_on \\ [], health_check \\ nil) do
    %Process{
      name: name,
      command: "true",
      cwd: ".",
      depends_on: depends_on,
      health_check: health_check
    }
  end
end
