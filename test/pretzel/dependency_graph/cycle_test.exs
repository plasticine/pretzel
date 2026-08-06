defmodule Pretzel.DependencyGraph.CycleTest do
  use ExUnit.Case, async: true

  alias Pretzel.DependencyGraph.Cycle

  test "returns nil for an acyclic graph" do
    names = ["database", "api", "web"]
    dependencies = %{"database" => [], "api" => ["database"], "web" => ["api"]}

    assert Cycle.find(names, dependencies) == nil
  end

  test "returns one deterministic closed path using declaration and dependency order" do
    names = ["alpha", "beta", "gamma", "delta"]

    dependencies = %{
      "alpha" => ["beta", "delta"],
      "beta" => ["alpha"],
      "gamma" => ["delta"],
      "delta" => ["gamma"]
    }

    assert Cycle.find(names, dependencies) == ["alpha", "beta", "alpha"]
  end

  test "closes the path at the first repeated node rather than the traversal root" do
    names = ["worker", "database", "cache"]

    dependencies = %{
      "worker" => ["database"],
      "database" => ["cache"],
      "cache" => ["database"]
    }

    assert Cycle.find(names, dependencies) == ["database", "cache", "database"]
  end

  test "reports a self edge as a closed path" do
    assert Cycle.find(["web"], %{"web" => ["web"]}) == ["web", "web"]
  end
end
