defmodule Pretzel.TUI do
  @moduledoc """
  Renders and controls one loaded development stack.

  The app polls the top-level `Pretzel` boundary on ticks and invokes lifecycle
  requests only for key events. Pass injected readers and actions to `init/1` to
  test the model without starting subprocesses or a raw terminal.
  """

  @behaviour Elui.App

  alias Elui.Frame
  alias Elui.Layout
  alias Elui.Text
  alias Elui.Text.{Line, Span}
  alias Elui.Theme
  alias Elui.Widgets.{Block, Paragraph}
  alias Elui.Widgets.List, as: UIList
  alias Elui.Widgets.List.State, as: ListState
  alias Pretzel.Error

  @log_limit 1_000
  @error_limit 240
  @header_height 3
  @footer_height 4
  @pane_border_height 2

  @type process_summary :: Pretzel.process_summary()

  @type actions :: %{
          start_process: (String.t() -> :ok | {:error, Error.t()}),
          stop_process: (String.t() -> :ok | {:error, Error.t()}),
          restart_process: (String.t() -> :ok | {:error, Error.t()}),
          start_all: (-> :ok | {:error, Error.t()}),
          stop_all: (-> :ok),
          shutdown: (-> :ok)
        }

  @type model :: %{
          path: String.t() | nil,
          processes: [process_summary()],
          selected: non_neg_integer() | nil,
          logs: [String.t()],
          log_scroll: non_neg_integer(),
          follow?: boolean(),
          last_error: String.t() | nil,
          viewport: %{width: non_neg_integer(), height: non_neg_integer()},
          snapshot_reader: (-> Pretzel.snapshot()),
          logs_reader: (String.t(), non_neg_integer() -> [String.t()]),
          actions: actions(),
          theme: Theme.t()
        }

  @impl true
  @spec init(keyword()) :: model()
  def init(opts) do
    %{
      path: nil,
      processes: [],
      selected: nil,
      logs: [],
      log_scroll: 0,
      follow?: true,
      last_error: nil,
      viewport: %{width: 80, height: 24},
      snapshot_reader: Keyword.get(opts, :snapshot_reader, &Pretzel.snapshot/0),
      logs_reader: Keyword.get(opts, :logs_reader, &Pretzel.logs/2),
      actions: Map.merge(default_actions(), Map.new(Keyword.get(opts, :actions, %{}))),
      theme: Keyword.get(opts, :theme, Theme.default())
    }
  end

  @impl true
  def update(model, :tick), do: {:ok, poll(model)}

  def update(model, {:resize, width, height}) do
    model = %{model | viewport: %{width: max(width, 0), height: max(height, 0)}}
    {:ok, adjust_log_scroll(model)}
  end

  def update(model, {:key, {:char, "j"}, _modifiers}), do: {:ok, move_selection(model, 1)}
  def update(model, {:key, :down, _modifiers}), do: {:ok, move_selection(model, 1)}
  def update(model, {:key, {:char, "k"}, _modifiers}), do: {:ok, move_selection(model, -1)}
  def update(model, {:key, :up, _modifiers}), do: {:ok, move_selection(model, -1)}
  def update(model, {:key, :page_up, _modifiers}), do: {:ok, page_logs(model, -1)}
  def update(model, {:key, :page_down, _modifiers}), do: {:ok, page_logs(model, 1)}
  def update(model, {:key, :end, _modifiers}), do: {:ok, follow_logs(model)}

  def update(model, {:key, {:char, "s"}, _modifiers}),
    do: {:ok, perform_selected_action(model, :start_process)}

  def update(model, {:key, {:char, "x"}, _modifiers}),
    do: {:ok, perform_selected_action(model, :stop_process)}

  def update(model, {:key, {:char, "r"}, _modifiers}),
    do: {:ok, perform_selected_action(model, :restart_process)}

  def update(model, {:key, {:char, "a"}, _modifiers}),
    do: {:ok, perform_action(model, :start_all, [])}

  def update(model, {:key, {:char, "X"}, _modifiers}),
    do: {:ok, perform_action(model, :stop_all, [])}

  def update(model, {:key, {:char, "q"}, _modifiers}), do: quit(model)
  def update(model, {:key, :esc, _modifiers}), do: quit(model)
  def update(model, _event), do: {:ok, model}

  @impl true
  def view(model, frame) do
    [header_area, body_area, footer_area] =
      Layout.vertical([
        {:length, @header_height},
        {:fill, 1},
        {:length, @footer_height}
      ])
      |> Layout.split(Frame.area(frame))

    [process_area, log_area] =
      Layout.horizontal([{:percentage, 36}, {:fill, 1}])
      |> Layout.split(body_area)

    frame
    |> Frame.render_widget(header(model), header_area)
    |> render_processes(model, process_area)
    |> Frame.render_widget(logs(model), log_area)
    |> Frame.render_widget(footer(model), footer_area)
  end

  defp poll(model) do
    snapshot = model.snapshot_reader.()
    old_name = selected_name(model)
    selected = selected_index(snapshot.processes, old_name, model.selected)
    new_name = selected_name(snapshot.processes, selected)
    selection_changed? = old_name != new_name
    follow? = if selection_changed?, do: true, else: model.follow?

    logs =
      case new_name do
        nil -> []
        name -> model.logs_reader.(name, @log_limit) |> Enum.take(-@log_limit)
      end

    model
    |> Map.merge(%{
      path: snapshot.path,
      processes: snapshot.processes,
      selected: selected,
      logs: logs,
      follow?: follow?
    })
    |> adjust_log_scroll()
  end

  defp selected_index([], _old_name, _fallback), do: nil

  defp selected_index(processes, old_name, fallback) do
    old_index =
      if is_binary(old_name) do
        Enum.find_index(processes, &(&1.name == old_name))
      end

    cond do
      is_integer(old_index) -> old_index
      is_integer(fallback) -> min(fallback, length(processes) - 1)
      true -> 0
    end
  end

  defp selected_name(model), do: selected_name(model.processes, model.selected)
  defp selected_name(_processes, nil), do: nil
  defp selected_name(processes, selected), do: processes |> Enum.at(selected) |> process_name()

  defp process_name(nil), do: nil
  defp process_name(process), do: process.name

  defp default_actions do
    %{
      start_process: &Pretzel.start_process/1,
      stop_process: &Pretzel.stop_process/1,
      restart_process: &Pretzel.restart_process/1,
      start_all: &Pretzel.start_all/0,
      stop_all: &Pretzel.stop_all/0,
      shutdown: &Pretzel.shutdown/0
    }
  end

  defp perform_selected_action(model, action) do
    case selected_name(model) do
      nil -> model
      name -> perform_action(model, action, [name])
    end
  end

  defp perform_action(model, action, args) do
    action_function = Map.fetch!(model.actions, action)

    case apply(action_function, args) do
      :ok -> %{model | last_error: nil}
      {:error, %Error{} = error} -> %{model | last_error: bounded_error(error)}
    end
  end

  defp bounded_error(error) do
    error.message
    |> String.replace(~r/[\r\n\t]+/u, " ")
    |> String.slice(0, @error_limit)
  end

  defp quit(model) do
    :ok = model.actions.shutdown.()
    {:quit, %{model | last_error: nil}}
  end

  defp move_selection(%{processes: []} = model, _direction), do: model

  defp move_selection(model, direction) do
    count = length(model.processes)

    selected =
      case model.selected do
        nil when direction > 0 -> 0
        nil -> count - 1
        current -> Integer.mod(current + direction, count)
      end

    if selected == model.selected do
      model
    else
      %{model | selected: selected, logs: [], log_scroll: 0, follow?: true}
    end
  end

  defp page_logs(%{logs: []} = model, _direction), do: model

  defp page_logs(model, direction) do
    page_size = max(log_view_height(model), 1)
    scroll = model.log_scroll + direction * page_size

    %{
      model
      | log_scroll: scroll |> max(0) |> min(max_log_scroll(model)),
        follow?: false
    }
  end

  defp follow_logs(model) do
    %{model | follow?: true, log_scroll: max_log_scroll(model)}
  end

  defp adjust_log_scroll(model) do
    scroll =
      if model.follow? do
        max_log_scroll(model)
      else
        min(model.log_scroll, max_log_scroll(model))
      end

    %{model | log_scroll: scroll}
  end

  defp max_log_scroll(model) do
    max(length(model.logs) - log_view_height(model), 0)
  end

  defp log_view_height(model) do
    max(
      model.viewport.height - @header_height - @footer_height - @pane_border_height,
      0
    )
  end

  defp header(model) do
    aggregate = aggregate_state(model.processes)
    count = length(model.processes)

    line =
      Line.new([
        Span.styled("Config: ", Theme.style(model.theme, :muted)),
        Span.styled(model.path || "not loaded", Theme.style(model.theme, :fg)),
        Span.raw("  "),
        Span.styled(
          "Aggregate: #{aggregate} (#{process_count(count)})",
          Theme.style(model.theme, aggregate_role(aggregate))
        )
      ])

    Paragraph.new(line, block: pane_block("Pretzel", model.theme))
  end

  defp render_processes(frame, %{processes: []} = model, area) do
    Frame.render_widget(
      frame,
      Paragraph.new("No processes configured.",
        block: pane_block("Processes (0)", model.theme),
        style: Theme.style(model.theme, :muted)
      ),
      area
    )
  end

  defp render_processes(frame, model, area) do
    items = Enum.map(model.processes, &process_line(&1, model.theme))

    list =
      UIList.new(items,
        block: pane_block("Processes (#{length(items)})", model.theme),
        highlight_symbol: "> ",
        highlight_style: Theme.style(model.theme, :highlight)
      )

    {frame, _state} =
      Frame.render_stateful_widget(
        frame,
        list,
        area,
        ListState.new(selected: model.selected)
      )

    frame
  end

  defp process_line(process, theme) do
    dependencies =
      case process.depends_on do
        [] -> "none"
        names -> Enum.join(names, ", ")
      end

    Line.new([
      Span.raw("#{process.name} "),
      Span.styled("[#{process.state}]", Theme.style(theme, state_role(process.state))),
      Span.raw("  deps: "),
      Span.styled(dependencies, Theme.style(theme, :muted))
    ])
  end

  defp logs(model) do
    {title, content, scroll} =
      case selected_process(model) do
        nil ->
          {"Logs", "Select a process to view logs.", 0}

        process when model.logs == [] ->
          {log_title(process.name, model.follow?), "No log output.", 0}

        process ->
          {log_title(process.name, model.follow?), Text.new(model.logs), model.log_scroll}
      end

    Paragraph.new(content,
      block: pane_block(title, model.theme),
      scroll: {scroll, 0},
      style: Theme.style(model.theme, :fg)
    )
  end

  defp selected_process(%{selected: nil}), do: nil
  defp selected_process(model), do: Enum.at(model.processes, model.selected)

  defp log_title(name, true), do: "Logs: #{name} · following"
  defp log_title(name, false), do: "Logs: #{name} · paused"

  defp footer(model) do
    controls = [
      Line.new("j/k ↑/↓ select • s start • x stop • r restart"),
      Line.new("a start-all • X stop-all • PgUp/PgDn scroll • End follow • q/Esc quit")
    ]

    error_title =
      if model.last_error do
        Line.new([Span.styled("Error: #{model.last_error}", Theme.style(model.theme, :danger))])
      end

    block =
      Block.bordered(
        title: "Keys",
        title_bottom: error_title,
        border_style: Theme.style(model.theme, :border),
        title_style: Theme.style(model.theme, :title),
        style: Theme.style(model.theme, :bg)
      )

    Paragraph.new(controls, block: block)
  end

  defp pane_block(title, theme) do
    Block.bordered(
      title: title,
      border_style: Theme.style(theme, :border),
      title_style: Theme.style(theme, :title),
      style: Theme.style(theme, :bg)
    )
  end

  defp aggregate_state([]), do: :empty

  defp aggregate_state(processes) do
    states = Enum.map(processes, & &1.state)

    cond do
      :failed in states -> :failed
      :unhealthy in states -> :unhealthy
      :stopping in states -> :stopping
      :starting in states -> :starting
      :blocked in states -> :blocked
      Enum.all?(states, &(&1 == :stopped)) -> :stopped
      Enum.all?(states, &(&1 in [:running, :healthy])) -> :ready
      true -> :running
    end
  end

  defp aggregate_role(:empty), do: :muted
  defp aggregate_role(:stopped), do: :muted
  defp aggregate_role(:blocked), do: :warning
  defp aggregate_role(:starting), do: :accent
  defp aggregate_role(:stopping), do: :accent
  defp aggregate_role(:running), do: :success
  defp aggregate_role(:ready), do: :success
  defp aggregate_role(:unhealthy), do: :warning
  defp aggregate_role(:failed), do: :danger

  defp state_role(:stopped), do: :muted
  defp state_role(:blocked), do: :warning
  defp state_role(:starting), do: :accent
  defp state_role(:running), do: :success
  defp state_role(:healthy), do: :success
  defp state_role(:unhealthy), do: :warning
  defp state_role(:stopping), do: :accent
  defp state_role(:failed), do: :danger

  defp process_count(1), do: "1 process"
  defp process_count(count), do: "#{count} processes"
end
