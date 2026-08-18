defmodule Pretzel.Logs do
  @moduledoc """
  Owns synchronous process-output admission into durable logs.

  A configured `Pretzel.Logs.Supervisor` starts one registry and one dynamic
  ingestor supervisor. Start an ingestor for each process run, then call
  `admit/4` from that run's output callback. The call sanitizes and bounds the
  line in the per-run ingestor and returns only after SQLite commits it.

  Reads go through a separate connection. `newest_window/2`, `window_after/3`,
  `window_before/3`, and `query/1` return bounded pages whose positions are opaque
  `Pretzel.Logs.Cursor` tokens.
  """

  alias Pretzel.Error
  alias Pretzel.Logs.Cursor
  alias Pretzel.Logs.EmergencyTail
  alias Pretzel.Logs.Ingestor
  alias Pretzel.Logs.Reader
  alias Pretzel.Logs.Writer

  @registry Pretzel.Logs.Registry
  @ingestor_supervisor Pretzel.Logs.IngestorSupervisor
  @reader Pretzel.Logs.Reader
  @tail Pretzel.Logs.EmergencyTail

  @typedoc "The log subsystem's state and its declared loss counters."
  @type status :: %{
          state: :normal | :degraded,
          retained: non_neg_integer(),
          retained_bytes: non_neg_integer(),
          dropped_lines: non_neg_integer(),
          dropped_bytes: non_neg_integer()
        }

  @doc """
  Starts the sole ingestor for a process run.

  The `{process_name, run_id}` registry key prevents a second live ingestor for
  the same attempt, and a run ID is normalized so `1` and `"1"` name one run.
  Test and embedded callers can override `:registry`, `:supervisor`, and
  `:writer`; runtime callers use the supervised defaults.

  Pass the process's configured `:format` to parse structured records during
  admission. It defaults to `:text`, which stores no structured fields.

  Returns `{:error, :max_children}` once the runtime holds the maximum number of
  concurrent ingestors, and an actionable error while the ingestion domain is
  rebuilding.
  """
  @spec start_ingestor(String.t(), String.t() | integer(), keyword()) ::
          DynamicSupervisor.on_start_child()
  def start_ingestor(process_name, run_id, opts \\ [])
      when is_binary(process_name) and (is_binary(run_id) or is_integer(run_id)) do
    supervisor = Keyword.get(opts, :supervisor, @ingestor_supervisor)

    child_opts =
      opts
      |> Keyword.delete(:supervisor)
      |> Keyword.put(:process_name, process_name)
      |> Keyword.put(:run_id, run_id)
      |> Keyword.put_new(:registry, @registry)
      |> Keyword.put_new(:writer, Writer)
      |> Keyword.put_new(:max_line_bytes, 16_384)

    try do
      DynamicSupervisor.start_child(supervisor, {Ingestor, child_opts})
    catch
      :exit, _reason -> {:error, unavailable_error()}
    end
  end

  @doc """
  Sanitizes and durably admits one line for a process run.

  Returns the committed cursor, or `{:ok, :degraded}` when the database could not
  accept the line and the emergency tail retained it instead. Both outcomes keep
  the line; neither exits the process callback.

  Returns an actionable error only when the caller is at fault, such as a run with
  no ingestor. Storage failures are never errors here.
  """
  @spec admit(String.t(), String.t() | integer(), binary(), keyword()) ::
          {:ok, pos_integer()} | {:ok, :degraded} | {:error, Error.t()}
  def admit(process_name, run_id, line, opts \\ [])
      when is_binary(process_name) and is_binary(line) do
    registry = Keyword.get(opts, :registry, @registry)

    case lookup(registry, process_name, run_id) do
      {:ok, ingestor} -> Ingestor.admit(ingestor, line)
      :none -> {:error, missing_ingestor_error(process_name, run_id)}
      :unavailable -> {:error, unavailable_error()}
    end
  end

  @doc """
  Stops the ingestor for a completed or canceled process run.

  Stopping is idempotent. A run with no ingestor, and a rebuilding ingestion
  domain, both report success so a shutdown path never fails on cleanup.
  """
  @spec stop_ingestor(String.t(), String.t() | integer(), keyword()) :: :ok
  def stop_ingestor(process_name, run_id, opts \\ []) when is_binary(process_name) do
    registry = Keyword.get(opts, :registry, @registry)
    supervisor = Keyword.get(opts, :supervisor, @ingestor_supervisor)

    case lookup(registry, process_name, run_id) do
      {:ok, ingestor} -> terminate_ingestor(supervisor, ingestor)
      _other -> :ok
    end
  end

  @doc """
  Returns the newest bounded window of durable records for one process.
  """
  @spec newest_window(String.t(), keyword()) ::
          {:ok, Reader.Window.t()} | {:error, Error.t()}
  def newest_window(process_name, opts \\ []) when is_binary(process_name) do
    {reader, opts} = Keyword.pop(opts, :reader, @reader)
    Reader.newest(reader, process_name, opts)
  end

  @doc """
  Returns the window of durable records immediately after an opaque cursor.
  """
  @spec window_after(String.t(), Cursor.t(), keyword()) ::
          {:ok, Reader.Window.t()} | {:error, Error.t()}
  def window_after(process_name, cursor, opts \\ []) when is_binary(process_name) do
    {reader, opts} = Keyword.pop(opts, :reader, @reader)
    Reader.after_cursor(reader, process_name, cursor, opts)
  end

  @doc """
  Returns the window of durable records immediately before an opaque cursor.
  """
  @spec window_before(String.t(), Cursor.t(), keyword()) ::
          {:ok, Reader.Window.t()} | {:error, Error.t()}
  def window_before(process_name, cursor, opts \\ []) when is_binary(process_name) do
    {reader, opts} = Keyword.pop(opts, :reader, @reader)
    Reader.before_cursor(reader, process_name, cursor, opts)
  end

  @doc """
  Returns one bounded page for a general durable log query.

  See `Pretzel.Logs.Reader.query/2` for the supported filters.
  """
  @spec query(keyword()) :: {:ok, Reader.Window.t()} | {:error, Error.t()}
  def query(opts \\ []) do
    {reader, opts} = Keyword.pop(opts, :reader, @reader)
    Reader.query(reader, opts)
  end

  @doc """
  Returns the log subsystem's state and its declared loss counters.

  Reports `:degraded` while the emergency tail still holds records the database has
  not accepted. Dropped counters are cumulative: they record loss that was declared
  rather than loss inferred from a gap in cursors.
  """
  @spec status(keyword()) :: status()
  def status(opts \\ []) do
    EmergencyTail.status(Keyword.get(opts, :tail, @tail))
  end

  @doc """
  Returns the records the emergency tail retains, in arrival order.

  Emergency records stay queryable while logging is degraded, so a caller can show
  output the database has not accepted yet.
  """
  @spec emergency_records(keyword()) :: [Writer.Record.t()]
  def emergency_records(opts \\ []) do
    EmergencyTail.records(Keyword.get(opts, :tail, @tail))
  end

  @doc """
  Deletes one process history and returns its new log generation.

  The delete and the generation increment share one transaction, so a reader
  never sees emptied rows still carrying the old generation. A caller holding a
  cursor from the retired generation receives a reset window rather than an error.

  Another process history is untouched. Confirmation belongs to the CLI.
  """
  @spec clear(String.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def clear(process_name, opts \\ []) when is_binary(process_name) do
    writer = Keyword.get(opts, :writer, Writer)
    Writer.clear(writer, process_name)
  end

  # `Registry.lookup/2` raises once the registry's tables are gone, so a
  # callback racing an ingestion rebuild would exit on a healthy line. Report
  # the outage as a value instead.
  defp lookup(registry, process_name, run_id) do
    case Registry.lookup(registry, Ingestor.key(process_name, run_id)) do
      [{ingestor, _value}] -> {:ok, ingestor}
      [] -> :none
    end
  rescue
    ArgumentError -> :unavailable
  end

  defp terminate_ingestor(supervisor, ingestor) do
    case DynamicSupervisor.terminate_child(supervisor, ingestor) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end
  catch
    :exit, _reason -> :ok
  end

  defp unavailable_error do
    correction = "Wait for the log supervisor to rebuild the ingestion domain, then retry."

    %Error{
      message: "the log ingestion domain is unavailable. #{correction}",
      path: "",
      field: :log_record,
      correction: correction
    }
  end

  defp missing_ingestor_error(process_name, run_id) do
    correction = "Start the ingestor for this process run before admitting output."

    %Error{
      message:
        "no log ingestor is registered for process #{inspect(process_name)} run #{inspect(run_id)}. #{correction}",
      path: "",
      process: process_name,
      field: :run_id,
      correction: correction
    }
  end
end
