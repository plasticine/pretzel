defmodule Pretzel.Stack.RuntimeTest do
  use ExUnit.Case, async: true

  alias Pretzel.Stack.Runtime

  describe "lifecycle transitions" do
    test "a process may start from stopped, blocked, or failed" do
      assert {:ok, :starting} = Runtime.transition(:stopped, :starting)
      assert {:ok, :starting} = Runtime.transition(:blocked, :starting)
      assert {:ok, :starting} = Runtime.transition(:failed, :starting)
    end

    test "a stopping process may only settle or fail" do
      assert {:ok, :stopped} = Runtime.transition(:stopping, :stopped)
      assert {:ok, :failed} = Runtime.transition(:stopping, :failed)

      assert {:error, {:illegal_transition, :stopping, :running}} =
               Runtime.transition(:stopping, :running)

      assert {:error, {:illegal_transition, :stopping, :healthy}} =
               Runtime.transition(:stopping, :healthy)
    end

    test "health verdicts move a live process between healthy and unhealthy" do
      assert {:ok, :healthy} = Runtime.transition(:starting, :healthy)
      assert {:ok, :unhealthy} = Runtime.transition(:healthy, :unhealthy)
      assert {:ok, :healthy} = Runtime.transition(:unhealthy, :healthy)
    end

    test "a stopped process cannot become healthy without starting" do
      assert {:error, {:illegal_transition, :stopped, :healthy}} =
               Runtime.transition(:stopped, :healthy)

      assert {:error, {:illegal_transition, :stopped, :stopping}} =
               Runtime.transition(:stopped, :stopping)
    end

    test "staying in the same state is always legal" do
      for state <- Runtime.states() do
        assert {:ok, ^state} = Runtime.transition(state, state)
      end
    end

    test "reports which states own a running daemon" do
      assert Runtime.live?(:starting)
      assert Runtime.live?(:running)
      assert Runtime.live?(:healthy)
      assert Runtime.live?(:unhealthy)

      refute Runtime.live?(:stopped)
      refute Runtime.live?(:blocked)
      refute Runtime.live?(:stopping)
      refute Runtime.live?(:failed)
    end
  end

  describe "readiness and health are separate dimensions" do
    test "readiness is answered once and health repeatedly" do
      assert {:ok, :waiting} = Runtime.readiness(:unknown, :waiting)
      assert {:ok, :ready} = Runtime.readiness(:waiting, :ready)
      assert {:ok, :timed_out} = Runtime.readiness(:waiting, :timed_out)

      assert {:ok, :passing} = Runtime.health(:unknown, :passing)
      assert {:ok, :failing} = Runtime.health(:passing, :failing)
      assert {:ok, :passing} = Runtime.health(:failing, :passing)
    end

    test "a ready process cannot un-ready itself without a new run" do
      assert {:error, {:illegal_readiness, :ready, :waiting}} =
               Runtime.readiness(:ready, :waiting)

      assert {:error, {:illegal_readiness, :ready, :timed_out}} =
               Runtime.readiness(:ready, :timed_out)

      # Restarting resets the dimension, which is the only way back.
      assert {:ok, :unknown} = Runtime.readiness(:ready, :unknown)
    end

    test "a failing health check does not retract readiness" do
      # The two dimensions never constrain each other: this is exactly the case a
      # single status field would lose.
      assert {:ok, :failing} = Runtime.health(:passing, :failing)
      assert {:ok, :ready} = Runtime.readiness(:ready, :ready)
    end
  end

  describe "started_state/1" do
    test "waits for a first verdict only when a health check exists" do
      assert Runtime.started_state(true) == :starting
      assert Runtime.started_state(false) == :running
    end
  end
end
