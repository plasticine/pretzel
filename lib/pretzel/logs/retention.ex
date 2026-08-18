defmodule Pretzel.Logs.Retention do
  @moduledoc """
  Removes retention-eligible log rows in bounded chunks.

  Both limits apply and either one alone makes a row removable: a row older than
  the time limit, or a row past the newest `line_retention` rows of its process.

  ## Why chunks

  Retention runs as its own supervised worker, never inside the Stack coordinator,
  and asks the writer for one small delete at a time. Each request is a separate
  call, so admissions that arrive mid-pass queue between chunks instead of waiting
  behind one long transaction. A pass that fills its chunk continues immediately;
  a pass that does not has caught up and waits for the next interval.

  ## What it never does

  Retention deletes rows only. It does not touch `log_generations`, so a held
  cursor stays valid across a pass and only the oldest available position moves.

  It never runs a foreground `VACUUM`. Freed pages stay in the database file for
  reuse, because reclaiming them would block the single write connection for as
  long as the file takes to rewrite. Section 14.12 defers space recovery until
  after measurement.
  """

  use GenServer

  alias Pretzel.Error
  alias Pretzel.Logs.Writer

  @interval_ms 60_000
  @chunk 500
  @time_retention_ms 604_800_000
  @line_retention 10_000

  @doc """
  Returns the default retention interval in milliseconds.
  """
  @spec interval_ms() :: pos_integer()
  def interval_ms, do: @interval_ms

  @doc """
  Returns the default number of rows one chunk may delete.
  """
  @spec chunk() :: pos_integer()
  def chunk, do: @chunk

  @doc """
  Starts the retention worker for one writer.

  Options are `:writer`, `:time_retention_ms`, `:line_retention`, `:chunk`,
  `:interval_ms`, and `:clock`. A `nil` time or line limit disables that rule.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, init_opts} = Keyword.pop(opts, :name)

    if name do
      GenServer.start_link(__MODULE__, init_opts, name: name)
    else
      GenServer.start_link(__MODULE__, init_opts)
    end
  end

  @doc """
  Runs retention until it catches up and returns the number of rows deleted.

  Exposed for callers that must observe a completed pass, such as tests and a
  future maintenance command.
  """
  @spec sweep(GenServer.server()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def sweep(retention) do
    GenServer.call(retention, :sweep, :infinity)
  catch
    :exit, _reason -> {:error, unavailable_error()}
  end

  @impl true
  def init(opts) do
    state = %{
      writer: Keyword.get(opts, :writer, Writer),
      time_retention_ms: Keyword.get(opts, :time_retention_ms, @time_retention_ms),
      line_retention: Keyword.get(opts, :line_retention, @line_retention),
      chunk: Keyword.get(opts, :chunk, @chunk),
      interval_ms: Keyword.get(opts, :interval_ms, @interval_ms),
      clock: Keyword.get(opts, :clock, fn -> System.system_time(:microsecond) end)
    }

    {:ok, schedule(state)}
  end

  @impl true
  def handle_call(:sweep, _from, state) do
    {:reply, sweep_until_caught_up(state, 0), state}
  end

  @impl true
  def handle_info(:chunk, state) do
    case prune(state) do
      {:ok, deleted} when deleted >= state.chunk ->
        # Still behind. Ask again as a fresh call so admissions queued during the
        # last chunk reach the writer before the next one does.
        send(self(), :chunk)
        {:noreply, state}

      _caught_up_or_unavailable ->
        {:noreply, schedule(state)}
    end
  end

  defp sweep_until_caught_up(state, total) do
    case prune(state) do
      {:ok, deleted} when deleted >= state.chunk -> sweep_until_caught_up(state, total + deleted)
      {:ok, deleted} -> {:ok, total + deleted}
      {:error, _error} = error -> error
    end
  end

  defp prune(state) do
    Writer.prune(state.writer,
      before_us: expiry(state),
      line_retention: state.line_retention,
      chunk: state.chunk
    )
  end

  defp expiry(%{time_retention_ms: nil}), do: nil
  defp expiry(state), do: state.clock.() - state.time_retention_ms * 1_000

  defp schedule(state) do
    Process.send_after(self(), :chunk, state.interval_ms)
    state
  end

  defp unavailable_error do
    correction = "Wait for the log supervisor to restart the writer, then retry."

    %Error{
      message: "the log writer is unavailable, so retention did not run. #{correction}",
      path: "",
      field: :logs,
      correction: correction
    }
  end
end
