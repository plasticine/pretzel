defmodule Pretzel.Logs.Ingestor do
  @moduledoc false

  use GenServer

  alias Pretzel.Error
  alias Pretzel.Logs.EmergencyTail
  alias Pretzel.Logs.Parser
  alias Pretzel.Logs.Sanitizer
  alias Pretzel.Logs.Sanitizer.Result
  alias Pretzel.Logs.Telemetry
  alias Pretzel.Logs.Writer
  alias Pretzel.Logs.Writer.Record

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    registry = Keyword.fetch!(opts, :registry)
    key = key(Keyword.fetch!(opts, :process_name), Keyword.fetch!(opts, :run_id))
    name = {:via, Registry, {registry, key}}

    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc false
  # A run ID reaches the boundary as a binary or an integer, and `log_records`
  # stores it as TEXT. Normalize once here so a caller cannot register two live
  # ingestors for one run by varying the term's type.
  @spec key(String.t(), String.t() | integer()) :: {String.t(), String.t()}
  def key(process_name, run_id) when is_binary(process_name) do
    {process_name, to_string(run_id)}
  end

  @doc false
  @spec admit(GenServer.server(), binary()) ::
          {:ok, pos_integer()} | {:ok, :degraded} | {:error, Error.t()}
  def admit(ingestor, line) when is_binary(line) do
    try do
      GenServer.call(ingestor, {:admit, line}, :infinity)
    catch
      :exit, _reason -> {:error, unavailable_error()}
    end
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       process_name: Keyword.fetch!(opts, :process_name),
       run_id: to_string(Keyword.fetch!(opts, :run_id)),
       source: Keyword.get(opts, :source, :managed_output),
       format: Keyword.get(opts, :format, :text),
       tail: Keyword.get(opts, :tail, EmergencyTail),
       flags: EmergencyTail.flags(Keyword.get(opts, :tail, EmergencyTail)),
       max_line_bytes: Keyword.fetch!(opts, :max_line_bytes),
       writer: Keyword.fetch!(opts, :writer),
       sanitizer: Keyword.get(opts, :sanitizer, &Sanitizer.sanitize/2),
       clock: Keyword.get(opts, :clock, fn -> System.system_time(:microsecond) end)
     }}
  end

  @impl true
  def handle_call({:admit, line}, _from, state) do
    arrival_at_utc_us = state.clock.()
    %Result{} = sanitized = state.sanitizer.(line, state.max_line_bytes)

    # Parse once, here. The record carries every structured field the reader
    # needs, so no query consumer decodes the stored line again.
    parsed = Parser.parse(sanitized.message, state.format)

    record = %Record{
      process_name: state.process_name,
      run_id: state.run_id,
      arrival_at_utc_us: arrival_at_utc_us,
      message: sanitized.message,
      source: state.source,
      level: parsed.level,
      parsed_message: parsed.parsed_message,
      logger: parsed.logger,
      structured_fields_json: parsed.structured_fields_json,
      truncated: sanitized.truncated,
      invalid_utf8: sanitized.invalid_utf8,
      parser_failure: parsed.parser_failure
    }

    {duration_us, result} = :timer.tc(fn -> store(state, record) end)

    Telemetry.admission(
      %{
        duration_us: duration_us,
        received_bytes: byte_size(line),
        stored_bytes: byte_size(sanitized.message)
      },
      %{
        process_name: state.process_name,
        source: state.source,
        outcome: outcome(result),
        truncated: sanitized.truncated,
        invalid_utf8: sanitized.invalid_utf8,
        parser_failure: parsed.parser_failure
      }
    )

    {:reply, result, state}
  end

  defp outcome({:ok, :degraded}), do: :degraded
  defp outcome({:ok, _cursor}), do: :committed
  defp outcome({:error, _error}), do: :failed

  # A storage failure must never exit this call: the caller is a MuonTrap output
  # callback, and exiting it would take the managed process down with the log
  # subsystem. Retaining the record keeps the line and keeps the daemon alive.
  #
  # While the tail holds anything, admissions go straight to it even if the writer
  # has recovered, so a fresh line cannot commit ahead of an older retained one.
  defp store(state, record) do
    if EmergencyTail.degraded?(state.flags) do
      retain(state, record)
    else
      case Writer.admit(state.writer, record) do
        {:ok, cursor} -> {:ok, cursor}
        {:error, %Error{}} -> retain(state, record)
      end
    end
  end

  defp retain(state, record) do
    :ok = EmergencyTail.retain(state.tail, record)
    {:ok, :degraded}
  end

  defp unavailable_error do
    correction = "Start a current ingestor for the process run, then retry the callback."

    %Error{
      message: "the process log ingestor stopped before admission completed. #{correction}",
      path: "",
      field: :log_record,
      correction: correction
    }
  end
end
