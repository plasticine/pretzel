defmodule Pretzel.Performance.Harness do
  @moduledoc """
  Records one performance workload and emits machine-readable evidence.

  The harness collects latency samples, resource maxima, record and byte counters,
  and log sequence identity. `summarize/1` returns the accepted evidence map and
  `encode!/1` renders it as JSON.

  A caller collects warm-up samples first and calls `begin_measurement/1` at the
  warm-up boundary. The harness discards every warm-up sample so the summary
  describes the measured workload alone.

  The harness records host and runtime facts. It has no field for log message
  content and no field for managed command environment values.
  """

  @schema "pretzel.performance.result/1"
  @counter_kinds [:received, :truncated, :dropped]
  @sequence_kinds [:produced, :committed, :emergency, :dropped]
  @observer_kinds [:committed, :emergency, :dropped]
  @dependencies [:elui, :muontrap, :burrito, :toml, :exqlite]

  defstruct [
    :name,
    :clock,
    :measurement_started_at,
    :processes,
    :line_bytes,
    :warmup_ms,
    :target_duration_ms,
    :provider,
    :runner_label,
    :image,
    :storage,
    :artifact_path,
    :max_memory_bytes,
    :max_mailbox_len,
    latencies: [],
    counters: %{},
    sequences: %{}
  ]

  @doc """
  Starts a harness for one named workload.

  Accepted options are `:processes`, `:line_bytes`, `:warmup_ms`,
  `:target_duration_ms`, `:provider`, `:runner_label`, `:image`, `:storage`,
  `:artifact_path`, and `:clock`.

  `:clock` returns monotonic microseconds. Tests inject a scripted clock so the
  measured duration stays deterministic.
  """
  def new(name, opts \\ []) when is_binary(name) do
    clock = Keyword.get(opts, :clock, &monotonic_microseconds/0)

    %__MODULE__{
      name: name,
      clock: clock,
      measurement_started_at: clock.(),
      processes: Keyword.get(opts, :processes),
      line_bytes: Keyword.get(opts, :line_bytes),
      warmup_ms: Keyword.get(opts, :warmup_ms),
      target_duration_ms: Keyword.get(opts, :target_duration_ms),
      provider: Keyword.get(opts, :provider),
      runner_label: Keyword.get(opts, :runner_label),
      image: Keyword.get(opts, :image),
      storage: Keyword.get(opts, :storage),
      artifact_path: Keyword.get(opts, :artifact_path),
      counters: empty_counters(),
      sequences: empty_sequences()
    }
  end

  @doc """
  Marks the warm-up boundary and discards every sample collected before it.
  """
  def begin_measurement(%__MODULE__{clock: clock} = harness) do
    %{
      harness
      | measurement_started_at: clock.(),
        latencies: [],
        max_memory_bytes: nil,
        max_mailbox_len: nil,
        counters: empty_counters(),
        sequences: empty_sequences()
    }
  end

  @doc """
  Records one admission latency sample in microseconds.
  """
  def record_latency(%__MODULE__{} = harness, microseconds)
      when is_integer(microseconds) and microseconds >= 0 do
    %{harness | latencies: [microseconds | harness.latencies]}
  end

  @doc """
  Observes total process memory in bytes and keeps the maximum.
  """
  def observe_memory(%__MODULE__{} = harness, bytes) when is_integer(bytes) and bytes >= 0 do
    %{harness | max_memory_bytes: larger(harness.max_memory_bytes, bytes)}
  end

  @doc """
  Observes a mailbox length and keeps the maximum.
  """
  def observe_mailbox(%__MODULE__{} = harness, length) when is_integer(length) and length >= 0 do
    %{harness | max_mailbox_len: larger(harness.max_mailbox_len, length)}
  end

  @doc """
  Adds records and bytes to the `:received`, `:truncated`, or `:dropped` counter.
  """
  def count(%__MODULE__{} = harness, kind, records, bytes)
      when kind in @counter_kinds and is_integer(records) and is_integer(bytes) do
    counter = Map.fetch!(harness.counters, kind)

    updated = %{records: counter.records + records, bytes: counter.bytes + bytes}

    %{harness | counters: Map.put(harness.counters, kind, updated)}
  end

  @doc """
  Records one sequence value for the `:produced`, `:committed`, `:emergency`, or
  `:dropped` set.
  """
  def record_sequence(%__MODULE__{} = harness, kind, sequence) when kind in @sequence_kinds do
    recorded = Map.fetch!(harness.sequences, kind)

    %{harness | sequences: Map.put(harness.sequences, kind, [sequence | recorded])}
  end

  @doc """
  Returns the accepted evidence map for the measured workload.
  """
  def summarize(%__MODULE__{clock: clock} = harness) do
    measured_us = clock.() - harness.measurement_started_at
    sorted = Enum.sort(harness.latencies)

    %{
      "schema" => @schema,
      "workload" => workload(harness, measured_us),
      "environment" => environment(harness),
      "artifact" => artifact(harness),
      "latency_us" => latency(sorted),
      "maxima" => %{
        "memory_bytes" => harness.max_memory_bytes,
        "mailbox_len" => harness.max_mailbox_len
      },
      "counters" => counters(harness),
      "throughput" => %{"records_per_second" => records_per_second(harness, measured_us)},
      "sequences" => sequences(harness)
    }
  end

  @doc """
  Renders an evidence map as JSON.
  """
  def encode!(result) when is_map(result), do: JSON.encode!(result)

  defp workload(harness, measured_us) do
    %{
      "name" => harness.name,
      "processes" => harness.processes,
      "line_bytes" => harness.line_bytes,
      "warmup_ms" => harness.warmup_ms,
      "target_duration_ms" => harness.target_duration_ms,
      "measured_duration_ms" => div(measured_us, 1_000)
    }
  end

  defp latency([]) do
    %{"count" => 0, "min" => nil, "p50" => nil, "p95" => nil, "p99" => nil, "max" => nil}
  end

  defp latency(sorted) do
    %{
      "count" => length(sorted),
      "min" => List.first(sorted),
      "p50" => percentile(sorted, 50),
      "p95" => percentile(sorted, 95),
      "p99" => percentile(sorted, 99),
      "max" => List.last(sorted)
    }
  end

  # Nearest-rank percentile. The value at rank ceil(p / 100 * count) is the
  # smallest sample that at least p percent of the samples do not exceed.
  defp percentile(sorted, p) do
    index = max(0, ceil(p / 100 * length(sorted)) - 1)
    Enum.at(sorted, index)
  end

  defp counters(harness) do
    Map.new(@counter_kinds, fn kind ->
      counter = Map.fetch!(harness.counters, kind)
      {Atom.to_string(kind), %{"records" => counter.records, "bytes" => counter.bytes}}
    end)
  end

  defp records_per_second(_harness, measured_us) when measured_us <= 0, do: nil

  defp records_per_second(harness, measured_us) do
    Map.fetch!(harness.counters, :received).records * 1_000_000 / measured_us
  end

  defp sequences(harness) do
    produced = Map.fetch!(harness.sequences, :produced)
    observed = Enum.flat_map(@observer_kinds, &Map.fetch!(harness.sequences, &1))

    missing = MapSet.difference(MapSet.new(produced), MapSet.new(observed)) |> Enum.sort()
    unexpected = MapSet.difference(MapSet.new(observed), MapSet.new(produced)) |> Enum.sort()
    duplicated = Enum.sort(repeated(produced) ++ repeated(observed)) |> Enum.uniq()

    counted =
      Map.new(@sequence_kinds, fn kind ->
        {Atom.to_string(kind), length(Map.fetch!(harness.sequences, kind))}
      end)

    Map.merge(counted, %{
      "missing" => missing,
      "duplicated" => duplicated,
      "unexpected" => unexpected,
      "reconciled" => missing == [] and duplicated == [] and unexpected == []
    })
  end

  defp repeated(sequences) do
    sequences
    |> Enum.frequencies()
    |> Enum.filter(fn {_sequence, count} -> count > 1 end)
    |> Enum.map(fn {sequence, _count} -> sequence end)
  end

  defp environment(harness) do
    {_family, os} = :os.type()

    %{
      "provider" => harness.provider,
      "runner_label" => harness.runner_label,
      "image" => harness.image,
      "storage" => harness.storage,
      "os" => Atom.to_string(os),
      "os_version" => os_version(os),
      "kernel" => command("uname", ["-sr"]),
      "architecture" => List.to_string(:erlang.system_info(:system_architecture)),
      "cpu_model" => cpu_model(os),
      "logical_cpus" => integer_or_nil(:erlang.system_info(:logical_processors_available)),
      "memory_bytes" => memory_bytes(os),
      "elixir" => System.version(),
      "otp" => List.to_string(:erlang.system_info(:otp_release)),
      "dependencies" => dependencies()
    }
  end

  defp os_version(:darwin), do: command("sw_vers", ["-productVersion"])

  defp os_version(:linux) do
    with {:ok, contents} <- File.read("/etc/os-release"),
         [_line, version] <- Regex.run(~r/^VERSION_ID="?([^"\n]+)"?$/m, contents) do
      version
    else
      _unavailable -> nil
    end
  end

  defp os_version(_other), do: nil

  defp cpu_model(:darwin), do: command("sysctl", ["-n", "machdep.cpu.brand_string"])

  defp cpu_model(:linux) do
    with {:ok, contents} <- File.read("/proc/cpuinfo"),
         [_line, model] <- Regex.run(~r/^model name\s*:\s*(.+)$/m, contents) do
      String.trim(model)
    else
      _unavailable -> nil
    end
  end

  defp cpu_model(_other), do: nil

  defp memory_bytes(:darwin) do
    case command("sysctl", ["-n", "hw.memsize"]) do
      nil -> nil
      output -> parse_integer(output)
    end
  end

  defp memory_bytes(:linux) do
    with {:ok, contents} <- File.read("/proc/meminfo"),
         [_line, kilobytes] <- Regex.run(~r/^MemTotal:\s*(\d+) kB$/m, contents),
         total when is_integer(total) <- parse_integer(kilobytes) do
      total * 1024
    else
      _unavailable -> nil
    end
  end

  defp memory_bytes(_other), do: nil

  defp dependencies do
    Map.new(@dependencies, fn application ->
      _ignored = Application.load(application)

      {Atom.to_string(application), version(Application.spec(application, :vsn))}
    end)
  end

  defp version(nil), do: nil
  defp version(vsn), do: List.to_string(vsn)

  defp artifact(%__MODULE__{artifact_path: nil}) do
    %{"kind" => "mix", "path" => nil, "sha256" => nil}
  end

  defp artifact(%__MODULE__{artifact_path: path}) do
    %{"kind" => "release", "path" => path, "sha256" => sha256(path)}
  end

  defp sha256(path) do
    case File.read(path) do
      {:ok, bytes} -> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
      {:error, _unreadable} -> nil
    end
  end

  # System.cmd runs an executable with an argument list and never uses a shell.
  defp command(executable, args) do
    with path when is_binary(path) <- System.find_executable(executable),
         {output, 0} <- System.cmd(path, args, stderr_to_stdout: true) do
      String.trim(output)
    else
      _unavailable -> nil
    end
  end

  defp parse_integer(binary) do
    case Integer.parse(String.trim(binary)) do
      {value, _rest} -> value
      :error -> nil
    end
  end

  defp integer_or_nil(value) when is_integer(value), do: value
  defp integer_or_nil(_unknown), do: nil

  defp larger(nil, value), do: value
  defp larger(current, value), do: max(current, value)

  defp empty_counters do
    Map.new(@counter_kinds, &{&1, %{records: 0, bytes: 0}})
  end

  defp empty_sequences do
    Map.new(@sequence_kinds, &{&1, []})
  end

  defp monotonic_microseconds, do: System.monotonic_time(:microsecond)
end
