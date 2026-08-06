Code.require_file("support/harness.exs", __DIR__)

defmodule Pretzel.Performance.SmokeSink do
  @moduledoc """
  Accepts synchronous line admission and tallies what it committed.

  The sink stands in for the durable log writer until the SQLite subsystem lands.
  It proves that the harness calculates a complete result from a real multi-process
  workload. It is not a log implementation and it stores no message content.
  """

  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, :ok, opts)

  @doc "Admits one line synchronously and returns after the sink commits it."
  def admit(sink, sequence, bytes), do: GenServer.call(sink, {:admit, sequence, bytes})

  @doc "Returns the committed sequences, counters, and resource maxima."
  def report(sink), do: GenServer.call(sink, :report)

  @doc "Discards every committed record so a measured workload starts empty."
  def reset(sink), do: GenServer.call(sink, :reset)

  @impl GenServer
  def init(:ok), do: {:ok, empty()}

  @impl GenServer
  def handle_call({:admit, sequence, bytes}, _from, state) do
    {:memory, memory} = Process.info(self(), :memory)
    {:message_queue_len, mailbox} = Process.info(self(), :message_queue_len)

    state = %{
      state
      | committed: [sequence | state.committed],
        records: state.records + 1,
        bytes: state.bytes + bytes,
        max_memory_bytes: max(state.max_memory_bytes, memory),
        max_mailbox_len: max(state.max_mailbox_len, mailbox)
    }

    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_call(:report, _from, state), do: {:reply, state, state}

  @impl GenServer
  def handle_call(:reset, _from, _state), do: {:reply, :ok, empty()}

  defp empty do
    %{committed: [], records: 0, bytes: 0, max_memory_bytes: 0, max_mailbox_len: 0}
  end
end

defmodule Pretzel.Performance.Smoke do
  @moduledoc """
  Runs a short workload through the benchmark harness and prints the result.

  The workload proves that the harness calculates latency percentiles, resource
  maxima, counters, throughput, and sequence identity. It does not enforce the
  release-scale duration or the accepted performance targets. The release gates
  own enforcement and require a packaged artifact.
  """

  alias Pretzel.Performance.Harness
  alias Pretzel.Performance.SmokeSink

  @processes 4
  @measured_lines 250
  @warmup_lines 25
  @line_bytes 256

  def run do
    {:ok, supervisor} =
      Supervisor.start_link(
        [
          {SmokeSink, name: SmokeSink},
          {Task.Supervisor, name: Pretzel.Performance.SmokeTasks}
        ],
        strategy: :one_for_one
      )

    harness =
      Harness.new("smoke",
        processes: @processes,
        line_bytes: @line_bytes,
        warmup_ms: 0,
        target_duration_ms: nil,
        provider: System.get_env("PRETZEL_BENCH_PROVIDER"),
        runner_label: System.get_env("PRETZEL_BENCH_RUNNER_LABEL"),
        image: System.get_env("PRETZEL_BENCH_IMAGE"),
        storage: System.get_env("PRETZEL_BENCH_STORAGE"),
        artifact_path: System.get_env("PRETZEL_BENCH_ARTIFACT")
      )

    _warmup = produce(@warmup_lines)
    :ok = SmokeSink.reset(SmokeSink)

    harness = Harness.begin_measurement(harness)
    samples = produce(@measured_lines)
    result = harness |> collect(samples) |> Harness.summarize()

    Supervisor.stop(supervisor)

    IO.puts(Harness.encode!(result))
    verify(result)
  end

  defp produce(lines) do
    Pretzel.Performance.SmokeTasks
    |> Task.Supervisor.async_stream(
      0..(@processes - 1),
      fn index -> emit(index, lines) end,
      ordered: true,
      timeout: 60_000
    )
    |> Enum.flat_map(fn {:ok, samples} -> samples end)
  end

  defp emit(index, lines) do
    Enum.map(0..(lines - 1), fn line ->
      sequence = index * lines + line
      started = System.monotonic_time(:microsecond)
      :ok = SmokeSink.admit(SmokeSink, sequence, @line_bytes)
      {sequence, System.monotonic_time(:microsecond) - started}
    end)
  end

  defp collect(harness, samples) do
    report = SmokeSink.report(SmokeSink)

    harness =
      Enum.reduce(samples, harness, fn {sequence, latency}, harness ->
        harness
        |> Harness.record_latency(latency)
        |> Harness.record_sequence(:produced, sequence)
      end)

    harness =
      Enum.reduce(report.committed, harness, &Harness.record_sequence(&2, :committed, &1))

    harness
    |> Harness.count(:received, report.records, report.bytes)
    |> Harness.observe_memory(report.max_memory_bytes)
    |> Harness.observe_mailbox(report.max_mailbox_len)
  end

  defp verify(result) do
    expected = @processes * @measured_lines

    cond do
      result["sequences"]["reconciled"] != true ->
        abort("the smoke workload did not reconcile its produced sequences")

      result["sequences"]["produced"] != expected ->
        abort("the smoke workload produced #{result["sequences"]["produced"]} of #{expected}")

      result["latency_us"]["count"] != expected ->
        abort("the smoke workload measured #{result["latency_us"]["count"]} of #{expected}")

      result["throughput"]["records_per_second"] == nil ->
        abort("the smoke workload calculated no throughput")

      true ->
        :ok
    end
  end

  defp abort(reason) do
    IO.puts(:stderr, "smoke workload failed: #{reason}")
    System.halt(1)
  end
end

Pretzel.Performance.Smoke.run()
