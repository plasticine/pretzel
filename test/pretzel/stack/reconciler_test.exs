defmodule Pretzel.Stack.ReconcilerTest do
  use ExUnit.Case, async: true

  alias Pretzel.Config.Process, as: ProcessConfig
  alias Pretzel.Stack.Reconciler
  alias Pretzel.Stack.Reconciler.Plan
  alias Pretzel.Stack.State

  describe "an empty stack" do
    test "plans nothing without an installed definition" do
      assert %Plan{starts: [], blocks: []} = Reconciler.plan(%State{})
      assert Reconciler.stop_plan(%State{}) == []
      assert Reconciler.stop_plan(%State{}, ["web"]) == []
    end
  end

  describe "plan/2" do
    test "starts a desired process with no dependencies" do
      state = state([process("web", desired: true)])

      assert %Plan{starts: ["web"], blocks: []} = Reconciler.plan(state)
    end

    test "leaves an undesired process alone" do
      state = state([process("web", desired: false)])

      assert %Plan{starts: [], blocks: []} = Reconciler.plan(state)
    end

    test "leaves a process that already owns a daemon alone" do
      state = state([process("web", desired: true, daemon_pid: self(), state: :running)])

      assert %Plan{starts: [], blocks: []} = Reconciler.plan(state)
    end

    test "leaves a stopping process alone" do
      state = state([process("web", desired: true, state: :stopping)])

      assert %Plan{starts: [], blocks: []} = Reconciler.plan(state)
    end

    test "blocks a process whose dependency is not healthy" do
      state =
        state([
          process("db", desired: true, state: :starting, daemon_pid: self()),
          process("web", desired: true, depends_on: ["db"])
        ])

      assert %Plan{starts: [], blocks: ["web"]} = Reconciler.plan(state)
    end

    test "starts a process once its dependency is healthy" do
      state =
        state([
          process("db", desired: true, state: :healthy, daemon_pid: self()),
          process("web", desired: true, depends_on: ["db"])
        ])

      assert %Plan{starts: ["web"], blocks: []} = Reconciler.plan(state)
    end

    test "blocks a process when any one dependency is unhealthy" do
      state =
        state([
          process("db", desired: true, state: :healthy, daemon_pid: self()),
          process("cache", desired: true, state: :unhealthy, daemon_pid: self()),
          process("web", desired: true, depends_on: ["db", "cache"])
        ])

      assert %Plan{starts: [], blocks: ["web"]} = Reconciler.plan(state)
    end
  end

  describe "failed processes" do
    test "stay failed so an unrelated reconcile never retries them" do
      state = state([process("web", desired: true, state: :failed)])

      assert %Plan{starts: [], blocks: []} = Reconciler.plan(state)
    end

    test "restart only when named for retry" do
      state = state([process("web", desired: true, state: :failed)])

      assert %Plan{starts: ["web"]} = Reconciler.plan(state, MapSet.new(["web"]))
    end

    test "retrying one name does not retry another" do
      state =
        state([
          process("web", desired: true, state: :failed),
          process("worker", desired: true, state: :failed)
        ])

      assert %Plan{starts: ["web"]} = Reconciler.plan(state, MapSet.new(["web"]))
    end
  end

  describe "determinism" do
    test "plans in declaration order regardless of map ordering" do
      names = Enum.map(1..30, &"process-#{&1}")
      state = state(Enum.map(names, &process(&1, desired: true)))

      assert %Plan{starts: ^names} = Reconciler.plan(state)
      assert Reconciler.plan(state) == Reconciler.plan(state)
    end

    test "the same state always produces the same plan" do
      state =
        state([
          process("db", desired: true, state: :healthy, daemon_pid: self()),
          process("web", desired: true, depends_on: ["db"]),
          process("worker", desired: true, depends_on: ["missing-health"]),
          process("missing-health", desired: true, state: :starting, daemon_pid: self())
        ])

      plan = Reconciler.plan(state)

      assert plan.starts == ["web"]
      assert plan.blocks == ["worker"]
      assert Enum.map(1..5, fn _attempt -> Reconciler.plan(state) end) |> Enum.uniq() == [plan]
    end
  end

  describe "purity" do
    test "planning changes nothing" do
      state =
        state([
          process("db", desired: true, state: :healthy, daemon_pid: self()),
          process("web", desired: true, depends_on: ["db"])
        ])

      assert %Plan{} = Reconciler.plan(state)
      assert state == state
      assert State.fetch!(state, "web").state == :stopped
      assert State.fetch!(state, "web").daemon_pid == nil
    end
  end

  defp state(processes) do
    order = Enum.map(processes, & &1.spec.name)

    %State{
      definition: :installed,
      order: order,
      processes: Map.new(processes, &{&1.spec.name, &1})
    }
  end

  defp process(name, opts) do
    spec = %ProcessConfig{
      name: name,
      command: "true",
      cwd: ".",
      depends_on: Keyword.get(opts, :depends_on, [])
    }

    %State.Process{
      spec: spec,
      desired: Keyword.get(opts, :desired, false),
      state: Keyword.get(opts, :state, :stopped),
      daemon_pid: Keyword.get(opts, :daemon_pid)
    }
  end
end
