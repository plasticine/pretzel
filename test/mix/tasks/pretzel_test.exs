defmodule Mix.Tasks.PretzelTest do
  use ExUnit.Case, async: false

  alias Pretzel.Error

  defmodule FakeBoundary do
    @moduledoc false

    def load(path) do
      record({:load, path})
      Process.get({__MODULE__, :load_result}, :ok)
    end

    def start_all do
      record(:start_all)
      Process.get({__MODULE__, :start_all_result}, :ok)
    end

    def shutdown do
      record(:shutdown)
      :ok
    end

    defp record(event) do
      events = Process.get({__MODULE__, :events}, [])
      Process.put({__MODULE__, :events}, events ++ [event])
      :ok
    end
  end

  setup do
    Process.delete({FakeBoundary, :events})
    Process.delete({FakeBoundary, :load_result})
    Process.delete({FakeBoundary, :start_all_result})
    :ok
  end

  test "parses the default and explicit config paths" do
    assert {:ok, "./pretzel.toml"} = Mix.Tasks.Pretzel.parse_args([])

    assert {:ok, "examples/pretzel.toml"} =
             Mix.Tasks.Pretzel.parse_args(["--config", "examples/pretzel.toml"])
  end

  test "rejects unknown options, missing option values, and positional arguments actionably" do
    assert {:error, unknown} = Mix.Tasks.Pretzel.parse_args(["--unknown"])
    assert unknown =~ "unknown option"
    assert unknown =~ "mix pretzel"

    assert {:error, missing} = Mix.Tasks.Pretzel.parse_args(["--config"])
    assert missing =~ "--config"
    assert missing =~ "PATH"

    assert {:error, positional} = Mix.Tasks.Pretzel.parse_args(["pretzel.toml"])
    assert positional =~ "unexpected positional argument"
    assert positional =~ "--config"
  end

  test "run rejects invalid options before starting the application" do
    assert_raise Mix.Error, ~r/unknown option/, fn ->
      Mix.Tasks.Pretzel.run(["--unknown"],
        ensure_started: fn -> flunk("invalid options must fail before app startup") end,
        boundary: FakeBoundary,
        runner: fn -> flunk("invalid options must fail before the TUI") end
      )
    end

    assert events() == []
  end

  test "run ensures the app, loads config, starts all, runs the TUI, then always shuts down" do
    test_process = self()

    assert :ok =
             Mix.Tasks.Pretzel.run([],
               ensure_started: fn ->
                 record(:ensure_started)
                 :ok
               end,
               boundary: FakeBoundary,
               runner: fn ->
                 send(test_process, :runner_called)
                 record(:runner)
                 :final_model
               end
             )

    assert_receive :runner_called

    assert events() == [
             :ensure_started,
             {:load, "./pretzel.toml"},
             :start_all,
             :runner,
             :shutdown
           ]
  end

  test "an explicit config path is loaded before the runner" do
    assert :ok =
             Mix.Tasks.Pretzel.run(["--config", "custom.toml"],
               ensure_started: fn -> :ok end,
               boundary: FakeBoundary,
               runner: fn -> record(:runner) end
             )

    assert events() == [{:load, "custom.toml"}, :start_all, :runner, :shutdown]
  end

  test "invalid config raises actionably before start-all, raw input, or shutdown" do
    error = %Error{
      message: "/workspace/bad.toml: expected a process array. Define processes = []",
      path: "/workspace/bad.toml",
      process: nil,
      field: "processes",
      correction: "Define processes = []"
    }

    Process.put({FakeBoundary, :load_result}, {:error, error})

    exception =
      assert_raise Mix.Error, fn ->
        Mix.Tasks.Pretzel.run(["--config", "/workspace/bad.toml"],
          ensure_started: fn ->
            record(:ensure_started)
            :ok
          end,
          boundary: FakeBoundary,
          runner: fn -> flunk("invalid config must fail before raw terminal input") end
        )
      end

    assert Exception.message(exception) =~ "/workspace/bad.toml"
    assert Exception.message(exception) =~ "Define processes = []"
    assert events() == [:ensure_started, {:load, "/workspace/bad.toml"}]
  end

  test "shutdown runs when the TUI runner raises" do
    assert_raise RuntimeError, "runner failed", fn ->
      Mix.Tasks.Pretzel.run([],
        ensure_started: fn -> :ok end,
        boundary: FakeBoundary,
        runner: fn ->
          record(:runner)
          raise "runner failed"
        end
      )
    end

    assert events() == [{:load, "./pretzel.toml"}, :start_all, :runner, :shutdown]
  end

  test "a recoverable start-all error skips the runner and still shuts down" do
    error = %Error{
      message: "no stack is loaded",
      path: "./pretzel.toml",
      process: nil,
      field: nil,
      correction: "load a stack"
    }

    Process.put({FakeBoundary, :start_all_result}, {:error, error})

    assert_raise Mix.Error, ~r/no stack is loaded/, fn ->
      Mix.Tasks.Pretzel.run([],
        ensure_started: fn -> :ok end,
        boundary: FakeBoundary,
        runner: fn -> flunk("start-all errors must skip the TUI") end
      )
    end

    assert events() == [{:load, "./pretzel.toml"}, :start_all, :shutdown]
  end

  defp events, do: Process.get({FakeBoundary, :events}, [])

  defp record(event) do
    current = events()
    Process.put({FakeBoundary, :events}, current ++ [event])
    :ok
  end
end
