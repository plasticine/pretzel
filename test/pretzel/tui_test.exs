defmodule Pretzel.TUITest do
  use ExUnit.Case, async: true

  alias Elui.Backend.Test, as: TestBackend
  alias Elui.Buffer
  alias Elui.Terminal
  alias Elui.Text.Width
  alias Elui.Theme
  alias Pretzel.Error
  alias Pretzel.TUI

  @states ~w(stopped blocked starting running healthy unhealthy stopping failed)a

  test "initializes without reading data and polls only bounded selected-process data on ticks" do
    test_process = self()

    snapshot = %{
      path: "/workspace/pretzel.exs",
      processes: [
        %{name: "database", state: :healthy, desired: true, depends_on: []},
        %{name: "web", state: :running, desired: true, depends_on: ["database"]}
      ]
    }

    snapshot_reader = fn ->
      send(test_process, :snapshot_polled)
      snapshot
    end

    logs_reader = fn name, limit ->
      send(test_process, {:logs_polled, name, limit})
      Enum.map(1..1_005, &"line #{&1}")
    end

    model = TUI.init(snapshot_reader: snapshot_reader, logs_reader: logs_reader)

    assert model.path == nil
    assert model.processes == []
    assert model.selected == nil
    assert model.logs == []
    assert model.follow?
    assert model.log_scroll == 0
    assert model.last_error == nil
    assert model.viewport == %{width: 80, height: 24}
    refute_receive :snapshot_polled
    refute_receive {:logs_polled, _, _}

    assert {:ok, model} = TUI.update(model, :tick)

    assert_receive :snapshot_polled
    assert_receive {:logs_polled, "database", 1_000}
    assert model.path == "/workspace/pretzel.exs"
    assert Enum.map(model.processes, & &1.name) == ["database", "web"]
    assert model.selected == 0
    assert length(model.logs) == 1_000
    assert hd(model.logs) == "line 6"
    assert List.last(model.logs) == "line 1005"
    assert model.log_scroll == 985

    assert {:ok, ^model} = TUI.update(model, {:message, {:log_line, "not accepted"}})
    refute_receive :snapshot_polled
    refute_receive {:logs_polled, _, _}
  end

  test "an empty stack remains safe for polling and every navigation event" do
    test_process = self()

    model =
      TUI.init(
        snapshot_reader: fn ->
          send(test_process, :empty_snapshot_polled)
          %{path: nil, processes: []}
        end,
        logs_reader: fn name, limit ->
          flunk("unexpected log read for #{inspect(name)} with limit #{limit}")
        end
      )

    assert {:ok, model} = TUI.update(model, :tick)
    assert_receive :empty_snapshot_polled

    model =
      [
        {:key, {:char, "j"}, []},
        {:key, {:char, "k"}, []},
        {:key, :down, []},
        {:key, :up, []},
        {:key, :page_up, []},
        {:key, :page_down, []},
        {:key, :end, []}
      ]
      |> Enum.reduce(model, fn event, current ->
        assert {:ok, next} = TUI.update(current, event)
        next
      end)

    assert model.selected == nil
    assert model.logs == []
    assert model.log_scroll == 0
    assert model.follow?
  end

  test "j/k and arrow keys wrap selection and defer the new log read until a tick" do
    test_process = self()

    snapshot = %{
      path: "/workspace/pretzel.exs",
      processes: [
        %{name: "database", state: :healthy, desired: true, depends_on: []},
        %{name: "web", state: :running, desired: true, depends_on: ["database"]},
        %{name: "worker", state: :stopped, desired: false, depends_on: ["database"]}
      ]
    }

    model =
      TUI.init(
        snapshot_reader: fn -> snapshot end,
        logs_reader: fn name, _limit ->
          send(test_process, {:logs_polled, name})
          ["#{name} log"]
        end
      )

    assert {:ok, model} = TUI.update(model, :tick)
    assert_receive {:logs_polled, "database"}

    assert {:ok, model} = TUI.update(model, {:key, {:char, "j"}, []})
    assert model.selected == 1
    assert model.logs == []
    refute_receive {:logs_polled, "web"}

    assert {:ok, model} = TUI.update(model, :tick)
    assert_receive {:logs_polled, "web"}
    assert model.logs == ["web log"]

    assert {:ok, model} = TUI.update(model, {:key, :down, []})
    assert model.selected == 2
    assert {:ok, model} = TUI.update(model, {:key, :down, []})
    assert model.selected == 0
    assert {:ok, model} = TUI.update(model, {:key, {:char, "k"}, []})
    assert model.selected == 2
    assert {:ok, model} = TUI.update(model, {:key, :up, []})
    assert model.selected == 1
  end

  test "selected lifecycle keys invoke injectable actions with the selected process name" do
    test_process = self()
    model = lifecycle_model(recording_actions(test_process))

    assert {:ok, model} = TUI.update(model, {:key, {:char, "j"}, []})
    assert model.selected == 1

    for {key, action} <- [{"s", :start_process}, {"x", :stop_process}, {"r", :restart_process}] do
      assert {:ok, model} = TUI.update(model, {:key, {:char, key}, []})
      assert_receive {:action, ^action, "web"}
      assert model.last_error == nil
    end
  end

  test "a and uppercase X invoke global start-all and stop-all actions" do
    test_process = self()
    model = lifecycle_model(recording_actions(test_process))

    assert {:ok, model} = TUI.update(model, {:key, {:char, "a"}, []})
    assert_receive {:action, :start_all}
    assert model.last_error == nil

    assert {:ok, model} = TUI.update(model, {:key, {:char, "X"}, []})
    assert_receive {:action, :stop_all}
    assert model.last_error == nil
  end

  test "recoverable lifecycle errors are bounded, rendered in the footer, and cleared by success" do
    test_process = self()
    message = "web cannot start: " <> String.duplicate("fix configuration ", 30)

    error = %Error{
      message: message,
      path: "/workspace/pretzel.exs",
      process: "web",
      field: :command,
      correction: "fix configuration"
    }

    actions =
      test_process
      |> recording_actions()
      |> Map.put(:start_process, fn name ->
        send(test_process, {:action, :start_process, name})
        {:error, error}
      end)

    model = lifecycle_model(actions)
    assert {:ok, model} = TUI.update(model, {:key, {:char, "j"}, []})
    assert {:ok, model} = TUI.update(model, {:key, {:char, "s"}, []})
    assert_receive {:action, :start_process, "web"}

    assert String.starts_with?(model.last_error, "web cannot start")
    assert String.length(model.last_error) <= 240

    {_terminal, lines} = render(model, 160, 16)
    rendered = Enum.join(lines, "\n")

    assert rendered =~ "Error: web cannot start"
    assert rendered =~ "s start"
    assert rendered =~ "x stop"
    assert rendered =~ "r restart"
    assert rendered =~ "a start-all"
    assert rendered =~ "X stop-all"
    assert rendered =~ "q/Esc quit"

    assert {:ok, model} = TUI.update(model, {:key, {:char, "x"}, []})
    assert_receive {:action, :stop_process, "web"}
    assert model.last_error == nil
  end

  test "q and Escape synchronously shut down before returning the Elui quit tuple" do
    for event <- [{:key, {:char, "q"}, []}, {:key, :esc, []}] do
      Process.delete(:tui_shutdown_called)

      actions =
        self()
        |> recording_actions()
        |> Map.put(:shutdown, fn ->
          Process.put(:tui_shutdown_called, true)
          :ok
        end)

      model = lifecycle_model(actions)

      assert {:quit, final_model} = TUI.update(model, event)
      assert Process.get(:tui_shutdown_called)
      assert final_model.last_error == nil
    end
  end

  test "page keys scroll within the bounded log viewport, End follows, and resize adjusts it" do
    Process.put(:tui_test_logs, Enum.map(1..20, &"line #{&1}"))

    model =
      TUI.init(
        snapshot_reader: fn ->
          %{
            path: "/workspace/pretzel.exs",
            processes: [%{name: "web", state: :running, desired: true, depends_on: []}]
          }
        end,
        logs_reader: fn "web", 1_000 -> Process.get(:tui_test_logs) end
      )

    assert {:ok, model} = TUI.update(model, {:resize, 80, 12})
    assert {:ok, model} = TUI.update(model, :tick)
    assert model.follow?
    assert model.log_scroll == 17

    assert {:ok, model} = TUI.update(model, {:key, :page_up, []})
    refute model.follow?
    assert model.log_scroll == 14

    model =
      Enum.reduce(1..5, model, fn _, current ->
        {:ok, next} = TUI.update(current, {:key, :page_up, []})
        next
      end)

    assert model.log_scroll == 0

    assert {:ok, model} = TUI.update(model, {:key, :page_down, []})
    assert model.log_scroll == 3
    refute model.follow?

    model =
      Enum.reduce(1..5, model, fn _, current ->
        {:ok, next} = TUI.update(current, {:key, :page_down, []})
        next
      end)

    assert model.log_scroll == 17
    refute model.follow?

    assert {:ok, model} = TUI.update(model, {:key, :end, []})
    assert model.follow?
    assert model.log_scroll == 17

    Process.put(:tui_test_logs, Enum.map(1..23, &"line #{&1}"))
    assert {:ok, model} = TUI.update(model, :tick)
    assert model.log_scroll == 20

    assert {:ok, model} = TUI.update(model, {:resize, 100, 16})
    assert model.viewport == %{width: 100, height: 16}
    assert model.log_scroll == 16
  end

  test "fixed-size rendering includes header, declaration-ordered processes, selected logs, and footer" do
    snapshot = %{
      path: "/workspace/pretzel.exs",
      processes: [
        %{name: "database", state: :healthy, desired: true, depends_on: []},
        %{name: "web", state: :blocked, desired: true, depends_on: ["database"]},
        %{
          name: "worker",
          state: :stopped,
          desired: false,
          depends_on: ["database", "web"]
        }
      ]
    }

    logs = %{
      "database" => ["database ready"],
      "web" => ["GET /health 200", "Listening on localhost:4000"],
      "worker" => ["worker idle"]
    }

    model =
      TUI.init(
        snapshot_reader: fn -> snapshot end,
        logs_reader: fn name, _limit -> Map.fetch!(logs, name) end
      )

    assert {:ok, model} = TUI.update(model, {:resize, 120, 24})
    assert {:ok, model} = TUI.update(model, :tick)
    assert {:ok, model} = TUI.update(model, {:key, {:char, "j"}, []})
    assert {:ok, model} = TUI.update(model, :tick)

    {_terminal, lines} = render(model, 120, 24)
    rendered = Enum.join(lines, "\n")

    assert rendered =~ "Config: /workspace/pretzel.exs"
    assert rendered =~ "Aggregate: blocked (3 processes)"
    assert rendered =~ "Processes (3)"
    assert rendered =~ "database [healthy]  deps: none"
    assert rendered =~ "> web [blocked]  deps: database"
    assert rendered =~ "worker [stopped]  deps: database, web"
    assert rendered =~ "Logs: web · following"
    assert rendered =~ "GET /health 200"
    assert rendered =~ "Listening on localhost:4000"
    assert rendered =~ "j/k ↑/↓ select"
    assert rendered =~ "s start"
    assert rendered =~ "x stop"
    assert rendered =~ "r restart"
    assert rendered =~ "a start-all"
    assert rendered =~ "X stop-all"
    assert rendered =~ "PgUp/PgDn scroll"
    assert rendered =~ "End follow"
    assert rendered =~ "q/Esc quit"
  end

  test "fixed-size rendering follows newest logs and shows paged older logs" do
    logs = Enum.map(1..20, &"log line #{&1}")

    model =
      TUI.init(
        snapshot_reader: fn ->
          %{
            path: "/workspace/pretzel.exs",
            processes: [%{name: "web", state: :running, desired: true, depends_on: []}]
          }
        end,
        logs_reader: fn _name, _limit -> logs end
      )

    assert {:ok, model} = TUI.update(model, {:resize, 80, 12})
    assert {:ok, model} = TUI.update(model, :tick)

    {_terminal, following_lines} = render(model, 80, 12)
    following = Enum.join(following_lines, "\n")

    assert following =~ "log line 18"
    assert following =~ "log line 20"
    refute following =~ "log line 17"

    assert {:ok, model} = TUI.update(model, {:key, :page_up, []})
    {_terminal, paused_lines} = render(model, 80, 12)
    paused = Enum.join(paused_lines, "\n")

    assert paused =~ "Logs: web · paused"
    assert paused =~ "log line 15"
    assert paused =~ "log line 17"
    refute paused =~ "log line 18"
  end

  test "all lifecycle states remain text-readable and use restrained semantic theme colors" do
    processes =
      @states
      |> Enum.with_index(1)
      |> Enum.map(fn {state, index} ->
        %{
          name: "process-#{index}",
          state: state,
          desired: state != :stopped,
          depends_on: if(index == 1, do: [], else: ["process-1"])
        }
      end)

    model =
      TUI.init(
        snapshot_reader: fn -> %{path: "/workspace/all-states.exs", processes: processes} end,
        logs_reader: fn _name, _limit -> [] end
      )

    assert {:ok, model} = TUI.update(model, {:resize, 160, 20})
    assert {:ok, model} = TUI.update(model, :tick)

    {terminal, lines} = render(model, 160, 20)
    rendered = Enum.join(lines, "\n")
    buffer = terminal |> Terminal.backend_state() |> TestBackend.buffer()
    theme = Theme.default()

    roles = %{
      stopped: :muted,
      blocked: :warning,
      starting: :accent,
      running: :success,
      healthy: :success,
      unhealthy: :warning,
      stopping: :accent,
      failed: :danger
    }

    Enum.each(@states, fn state ->
      label = "[#{state}]"
      assert rendered =~ label

      {line, y} =
        lines
        |> Enum.with_index()
        |> Enum.find(fn {line, _index} -> String.contains?(line, label) end)

      prefix = line |> String.split(label, parts: 2) |> hd()
      x = Width.of(prefix)

      assert Buffer.get(buffer, x, y).style.fg == Theme.style(theme, Map.fetch!(roles, state)).fg
    end)
  end

  test "fixed-size rendering gives an empty stack useful non-blank panes" do
    model =
      TUI.init(
        snapshot_reader: fn -> %{path: nil, processes: []} end,
        logs_reader: fn _name, _limit -> flunk("empty stacks do not read logs") end
      )

    assert {:ok, model} = TUI.update(model, {:resize, 72, 12})
    assert {:ok, model} = TUI.update(model, :tick)

    {_terminal, lines} = render(model, 72, 12)
    rendered = Enum.join(lines, "\n")

    assert rendered =~ "Config: not loaded"
    assert rendered =~ "Aggregate: empty (0 processes)"
    assert rendered =~ "Processes (0)"
    assert rendered =~ "No processes configured."
    assert rendered =~ "Select a process to view logs."
    assert rendered =~ "s start"
    assert rendered =~ "q/Esc quit"
  end

  defp lifecycle_model(actions) do
    model =
      TUI.init(
        snapshot_reader: fn ->
          %{
            path: "/workspace/pretzel.exs",
            processes: [
              %{name: "database", state: :healthy, desired: true, depends_on: []},
              %{name: "web", state: :running, desired: true, depends_on: ["database"]}
            ]
          }
        end,
        logs_reader: fn name, _limit -> ["#{name} log"] end,
        actions: actions
      )

    {:ok, model} = TUI.update(model, :tick)
    model
  end

  defp recording_actions(test_process) do
    %{
      start_process: fn name ->
        send(test_process, {:action, :start_process, name})
        :ok
      end,
      stop_process: fn name ->
        send(test_process, {:action, :stop_process, name})
        :ok
      end,
      restart_process: fn name ->
        send(test_process, {:action, :restart_process, name})
        :ok
      end,
      start_all: fn ->
        send(test_process, {:action, :start_all})
        :ok
      end,
      stop_all: fn ->
        send(test_process, {:action, :stop_all})
        :ok
      end,
      shutdown: fn ->
        send(test_process, {:action, :shutdown})
        :ok
      end
    }
  end

  defp render(model, width, height) do
    terminal =
      Terminal.new(
        backend: TestBackend,
        backend_opts: [width: width, height: height]
      )

    {terminal, nil} = Terminal.draw(terminal, &TUI.view(model, &1))
    {terminal, terminal |> Terminal.backend_state() |> TestBackend.to_lines()}
  end
end
