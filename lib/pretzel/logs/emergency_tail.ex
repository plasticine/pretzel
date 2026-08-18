defmodule Pretzel.Logs.EmergencyTail do
  @moduledoc """
  Retains log records while the database cannot accept them.

  A write failure must never exit a managed process callback, so an ingestor that
  cannot reach the writer hands its record here instead. The tail is global to the
  runtime: one bounded buffer holding every process's records in arrival order, so
  replay can restore that order exactly.

  ## Degradation is a shared flag, not a message

  The degraded flag lives in an ETS table the tail owns and every ingestor reads
  directly. A per-line `GenServer` call would put a message round trip in front of
  every admitted line; an ETS read costs a lookup and keeps the normal path at one
  writer call.

  While the flag is set, every admission is retained even if the writer has already
  recovered. Only a completed drain clears it, which is what keeps a newly admitted
  line from committing ahead of an older retained one.

  ## Bounds and declared loss

  The tail stops at `max_records/0` records or `max_bytes/0` bytes, whichever comes
  first, and always keeps at least one record so a caller can still make progress.
  Overflow drops the oldest records, counts the lines and bytes lost, and marks the
  new oldest survivor with `preceding_gap`. Loss is therefore declared on the record
  that follows it rather than inferred from a missing cursor.
  """

  use GenServer

  alias Pretzel.Logs.Telemetry
  alias Pretzel.Logs.Writer
  alias Pretzel.Logs.Writer.Record

  @max_records 10_000
  @max_bytes 16 * 1024 * 1024
  @retry_interval_ms 250

  @doc "Returns the maximum number of records the tail retains."
  @spec max_records() :: pos_integer()
  def max_records, do: @max_records

  @doc "Returns the maximum number of record bytes the tail retains."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  Starts the tail for one writer.

  Options are `:name`, `:writer`, `:max_records`, `:max_bytes`, and
  `:retry_interval_ms`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc """
  Returns the ETS table an ingestor reads to learn whether logging is degraded.
  """
  @spec flags(atom()) :: atom()
  def flags(name), do: Module.concat(name, "Flags")

  @doc """
  Returns true while retained records are waiting for the database.

  Reads shared memory rather than calling the tail, so this stays on the hot path
  for every admitted line.
  """
  @spec degraded?(atom()) :: boolean()
  def degraded?(flags) do
    case :ets.lookup(flags, :degraded) do
      [{:degraded, degraded?}] -> degraded?
      [] -> false
    end
  rescue
    ArgumentError -> false
  end

  @doc """
  Retains one record that could not be committed and marks logging degraded.
  """
  @spec retain(GenServer.server(), Record.t()) :: :ok
  def retain(tail, %Record{} = record) do
    GenServer.call(tail, {:retain, record}, :infinity)
  catch
    :exit, _reason -> :ok
  end

  @doc """
  Returns the retained records in arrival order.

  Emergency records stay queryable while logging is degraded.
  """
  @spec records(GenServer.server()) :: [Record.t()]
  def records(tail) do
    GenServer.call(tail, :records, :infinity)
  catch
    :exit, _reason -> []
  end

  @doc """
  Returns the log subsystem's degradation status and loss counters.
  """
  @spec status(GenServer.server()) :: %{
          state: :normal | :degraded,
          retained: non_neg_integer(),
          retained_bytes: non_neg_integer(),
          dropped_lines: non_neg_integer(),
          dropped_bytes: non_neg_integer()
        }
  def status(tail) do
    GenServer.call(tail, :status, :infinity)
  catch
    :exit, _reason -> unavailable_status()
  end

  @doc """
  Attempts one drain and returns how many records were committed.

  The tail retries on its own while degraded. This is for callers that must
  observe a completed recovery, such as tests.
  """
  @spec recover(GenServer.server()) :: {:ok, non_neg_integer()} | {:error, term()}
  def recover(tail) do
    GenServer.call(tail, :recover, :infinity)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    flags = flags(name)
    :ets.new(flags, [:named_table, :protected, :set, read_concurrency: true])
    :ets.insert(flags, {:degraded, false})

    {:ok,
     %{
       flags: flags,
       writer: Keyword.get(opts, :writer, Writer),
       max_records: Keyword.get(opts, :max_records, @max_records),
       max_bytes: Keyword.get(opts, :max_bytes, @max_bytes),
       retry_interval_ms: Keyword.get(opts, :retry_interval_ms, @retry_interval_ms),
       records: [],
       count: 0,
       bytes: 0,
       dropped_lines: 0,
       dropped_bytes: 0
     }}
  end

  @impl true
  def handle_call({:retain, record}, _from, state) do
    before = state
    state = state |> append(record) |> enforce_bounds() |> degrade()
    report_drops(before, state)
    schedule_retry(state)
    {:reply, :ok, state}
  end

  def handle_call(:records, _from, state), do: {:reply, Enum.reverse(state.records), state}

  def handle_call(:status, _from, state) do
    {:reply,
     %{
       state: if(state.count > 0, do: :degraded, else: :normal),
       retained: state.count,
       retained_bytes: state.bytes,
       dropped_lines: state.dropped_lines,
       dropped_bytes: state.dropped_bytes
     }, state}
  end

  def handle_call(:recover, _from, state) do
    case drain(state) do
      {:ok, committed, state} -> {:reply, {:ok, committed}, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_info(:retry, state) do
    case drain(state) do
      {:ok, _committed, state} ->
        schedule_retry(state)
        {:noreply, state}

      {:error, _reason, state} ->
        schedule_retry(state)
        {:noreply, state}
    end
  end

  # Loss is declared, never silent: every overflow reports the lines and bytes it
  # gave up as soon as it happens.
  defp report_drops(before, state) do
    lines = state.dropped_lines - before.dropped_lines

    if lines > 0 do
      Telemetry.dropped(%{lines: lines, bytes: state.dropped_bytes - before.dropped_bytes}, %{
        reason: :emergency_tail_overflow
      })
    end

    :ok
  end

  defp append(state, record) do
    %{
      state
      | records: [record | state.records],
        count: state.count + 1,
        bytes: state.bytes + record_bytes(record)
    }
  end

  # Drops the oldest records, which are at the far end of the prepend list, and
  # marks the new oldest survivor so the loss is declared on a stored record.
  defp enforce_bounds(state) do
    if over_bounds?(state) and state.count > 1 do
      [oldest | rest] = Enum.reverse(state.records)

      %{
        state
        | records: Enum.reverse(rest),
          count: state.count - 1,
          bytes: state.bytes - record_bytes(oldest),
          dropped_lines: state.dropped_lines + 1,
          dropped_bytes: state.dropped_bytes + record_bytes(oldest)
      }
      |> enforce_bounds()
      |> mark_gap()
    else
      state
    end
  end

  defp over_bounds?(state) do
    state.count > state.max_records or state.bytes > state.max_bytes
  end

  defp mark_gap(%{records: []} = state), do: state

  defp mark_gap(state) do
    [%Record{} = oldest | rest] = Enum.reverse(state.records)
    %{state | records: Enum.reverse([%Record{oldest | preceding_gap: true} | rest])}
  end

  defp degrade(state) do
    :ets.insert(state.flags, {:degraded, true})
    state
  end

  defp drain(%{count: 0} = state) do
    :ets.insert(state.flags, {:degraded, false})
    {:ok, 0, state}
  end

  defp drain(state) do
    ordered = Enum.reverse(state.records)

    case Writer.replay(state.writer, ordered) do
      :ok ->
        :ets.insert(state.flags, {:degraded, false})
        {:ok, state.count, %{state | records: [], count: 0, bytes: 0}}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp schedule_retry(%{count: 0}), do: :ok

  defp schedule_retry(state) do
    Process.send_after(self(), :retry, state.retry_interval_ms)
    :ok
  end

  # Mirrors the reader's page accounting: the text a record carries is what a
  # buffer of it costs.
  defp record_bytes(%Record{} = record) do
    byte_size(record.process_name) + byte_size(to_string(record.run_id)) +
      byte_size(record.message) + text_bytes(record.level) + text_bytes(record.parsed_message) +
      text_bytes(record.logger) + text_bytes(record.structured_fields_json)
  end

  defp text_bytes(nil), do: 0
  defp text_bytes(text), do: byte_size(text)

  defp unavailable_status do
    %{state: :normal, retained: 0, retained_bytes: 0, dropped_lines: 0, dropped_bytes: 0}
  end
end
