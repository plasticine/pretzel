defmodule Pretzel.DependencyGraphTest do
  use ExUnit.Case, async: true

  alias Pretzel.Config.Process
  alias Pretzel.DependencyGraph

  describe "new/1" do
    test "rejects duplicate process names" do
      processes = [process("web"), process("web")]

      assert {:error, {:duplicate_process, "web"}} = DependencyGraph.new(processes)
    end

    test "rejects duplicate dependency names" do
      processes = [
        ready_process("database"),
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
      processes = [ready_process("web", ["web"])]

      assert {:error, {:self_dependency, "web"}} = DependencyGraph.new(processes)
    end

    test "rejects dependency cycles with a deterministic cycle path" do
      processes = [
        ready_process("database", ["api"]),
        ready_process("api", ["web"]),
        ready_process("web", ["database"])
      ]

      assert {:error, {:cycle, ["database", "api", "web", "database"]}} =
               DependencyGraph.new(processes)
    end

    test "rejects depended-on processes without readiness" do
      processes = [process("database"), process("web", ["database"])]

      assert {:error, {:dependency_without_readiness, "database", "web"}} =
               DependencyGraph.new(processes)
    end
  end

  describe "lifecycle ordering" do
    test "topological order is stable with declaration order breaking ties" do
      graph =
        graph!([
          process("web", ["database"]),
          process("worker", ["database"]),
          ready_process("database"),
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
          ready_process("database"),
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

  describe "direct adjacency queries" do
    test "returns direct dependencies and dependants in declaration order" do
      graph = closure_graph()

      assert DependencyGraph.dependencies(graph, "api") == ["database", "cache"]
      assert DependencyGraph.dependants(graph, "database") == ["api", "worker"]
      assert DependencyGraph.dependencies(graph, "metrics") == []
      assert DependencyGraph.dependants(graph, "metrics") == []
    end

    test "queries leave the immutable graph unchanged" do
      graph = closure_graph()
      original = graph

      _ = DependencyGraph.topological_order(graph)
      _ = DependencyGraph.dependencies(graph, "api")
      _ = DependencyGraph.dependant_closure(graph, "database")

      assert graph == original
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
      ready_process("database"),
      ready_process("cache"),
      ready_process("api", ["database", "cache"]),
      process("worker", ["database"]),
      process("web", ["api"]),
      process("metrics")
    ])
  end

  defp graph!(processes) do
    assert {:ok, graph} = DependencyGraph.new(processes)
    graph
  end

  defp ready_process(name, depends_on \\ []) do
    process(name, depends_on, %{})
  end

  defp process(name, depends_on \\ [], ready \\ nil) do
    %Process{
      name: name,
      command: "true",
      cwd: ".",
      depends_on: depends_on,
      ready: ready
    }
  end
end
