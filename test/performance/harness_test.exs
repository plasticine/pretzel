Code.require_file("support/harness.exs", __DIR__)

defmodule Pretzel.Performance.HarnessTest do
  use ExUnit.Case, async: true

  alias Pretzel.Performance.Harness

  @result_keys ~w(artifact counters environment latency_us maxima schema sequences throughput workload)
  @environment_keys ~w(architecture cpu_model dependencies elixir image kernel logical_cpus
                       memory_bytes os os_version otp provider runner_label storage)

  describe "latency percentiles" do
    test "reports nearest-rank p50, p95, and p99 from the collected samples" do
      result =
        1..100
        |> Enum.reduce(harness(), &Harness.record_latency(&2, &1))
        |> Harness.summarize()

      assert result["latency_us"] == %{
               "count" => 100,
               "min" => 1,
               "p50" => 50,
               "p95" => 95,
               "p99" => 99,
               "max" => 100
             }
    end

    test "reports a nil percentile for every metric when no sample was recorded" do
      result = Harness.summarize(harness())

      assert result["latency_us"] == %{
               "count" => 0,
               "min" => nil,
               "p50" => nil,
               "p95" => nil,
               "p99" => nil,
               "max" => nil
             }
    end

    test "reports the single sample for every percentile" do
      result =
        harness()
        |> Harness.record_latency(42)
        |> Harness.summarize()

      assert result["latency_us"] == %{
               "count" => 1,
               "min" => 42,
               "p50" => 42,
               "p95" => 42,
               "p99" => 42,
               "max" => 42
             }
    end
  end

  describe "resource maxima" do
    test "keeps the largest observed memory and mailbox values" do
      result =
        harness()
        |> Harness.observe_memory(1_000)
        |> Harness.observe_memory(9_000)
        |> Harness.observe_memory(4_000)
        |> Harness.observe_mailbox(7)
        |> Harness.observe_mailbox(3)
        |> Harness.summarize()

      assert result["maxima"] == %{"memory_bytes" => 9_000, "mailbox_len" => 7}
    end

    test "reports nil maxima when nothing was observed" do
      result = Harness.summarize(harness())

      assert result["maxima"] == %{"memory_bytes" => nil, "mailbox_len" => nil}
    end
  end

  describe "warm-up" do
    test "discards samples collected before measurement begins" do
      result =
        harness(clock: scripted_clock([0, 10_000_000, 12_000_000]))
        |> Harness.record_latency(999)
        |> Harness.observe_memory(999_999)
        |> Harness.count(:received, 5, 1_280)
        |> Harness.begin_measurement()
        |> Harness.record_latency(7)
        |> Harness.summarize()

      assert result["latency_us"]["count"] == 1
      assert result["latency_us"]["max"] == 7
      assert result["maxima"]["memory_bytes"] == nil
      assert result["counters"]["received"] == %{"records" => 0, "bytes" => 0}
    end

    test "measures from the warm-up boundary rather than from harness creation" do
      result =
        harness(clock: scripted_clock([0, 10_000_000, 12_000_000]))
        |> Harness.begin_measurement()
        |> Harness.summarize()

      assert result["workload"]["measured_duration_ms"] == 2_000
    end
  end

  describe "counters" do
    test "sums received, truncated, and dropped records and bytes" do
      result =
        harness()
        |> Harness.count(:received, 10, 2_560)
        |> Harness.count(:received, 5, 1_280)
        |> Harness.count(:truncated, 2, 32_768)
        |> Harness.count(:dropped, 1, 256)
        |> Harness.summarize()

      assert result["counters"] == %{
               "received" => %{"records" => 15, "bytes" => 3_840},
               "truncated" => %{"records" => 2, "bytes" => 32_768},
               "dropped" => %{"records" => 1, "bytes" => 256}
             }
    end

    test "reports zeroed counters for an untouched run" do
      result = Harness.summarize(harness())

      assert result["counters"] == %{
               "received" => %{"records" => 0, "bytes" => 0},
               "truncated" => %{"records" => 0, "bytes" => 0},
               "dropped" => %{"records" => 0, "bytes" => 0}
             }
    end
  end

  describe "sequence reconciliation" do
    test "reconciles produced sequences against committed, emergency, and dropped sequences" do
      result =
        harness()
        |> produce(1..5)
        |> observe(:committed, [1, 2, 3])
        |> observe(:emergency, [4])
        |> observe(:dropped, [5])
        |> Harness.summarize()

      assert result["sequences"] == %{
               "produced" => 5,
               "committed" => 3,
               "emergency" => 1,
               "dropped" => 1,
               "missing" => [],
               "duplicated" => [],
               "unexpected" => [],
               "reconciled" => true
             }
    end

    test "reports a produced sequence that no observer accounted for" do
      result =
        harness()
        |> produce(1..5)
        |> observe(:committed, [1, 2, 3, 4])
        |> Harness.summarize()

      assert result["sequences"]["missing"] == [5]
      assert result["sequences"]["reconciled"] == false
    end

    test "reports a sequence committed more than once" do
      result =
        harness()
        |> produce(1..3)
        |> observe(:committed, [1, 2, 2, 3])
        |> Harness.summarize()

      assert result["sequences"]["duplicated"] == [2]
      assert result["sequences"]["reconciled"] == false
    end

    test "reports a sequence the workload produced more than once" do
      result =
        harness()
        |> produce([1, 1, 2])
        |> observe(:committed, [1, 2])
        |> Harness.summarize()

      assert result["sequences"]["duplicated"] == [1]
      assert result["sequences"]["reconciled"] == false
    end

    test "reports an observed sequence that no producer emitted" do
      result =
        harness()
        |> produce(1..2)
        |> observe(:committed, [1, 2, 99])
        |> Harness.summarize()

      assert result["sequences"]["unexpected"] == [99]
      assert result["sequences"]["reconciled"] == false
    end

    test "orders missing and duplicated sequences deterministically" do
      result =
        harness()
        |> produce(1..6)
        |> observe(:committed, [6, 1, 1, 3, 3])
        |> Harness.summarize()

      assert result["sequences"]["missing"] == [2, 4, 5]
      assert result["sequences"]["duplicated"] == [1, 3]
    end
  end

  describe "throughput" do
    test "divides received records by the measured duration" do
      result =
        harness(clock: scripted_clock([0, 2_000_000]))
        |> Harness.count(:received, 5_000, 1_280_000)
        |> Harness.summarize()

      assert result["workload"]["measured_duration_ms"] == 2_000
      assert result["throughput"]["records_per_second"] == 2_500.0
    end

    test "reports nil throughput for a zero-length measurement" do
      result =
        harness(clock: scripted_clock([0, 0]))
        |> Harness.count(:received, 10, 2_560)
        |> Harness.summarize()

      assert result["throughput"]["records_per_second"] == nil
    end
  end

  describe "machine-readable evidence" do
    test "names the workload shape accepted for the run" do
      result =
        harness(processes: 100, line_bytes: 256, warmup_ms: 10_000, target_duration_ms: 60_000)
        |> Harness.summarize()

      assert result["workload"]["name"] == "sustained"
      assert result["workload"]["processes"] == 100
      assert result["workload"]["line_bytes"] == 256
      assert result["workload"]["warmup_ms"] == 10_000
      assert result["workload"]["target_duration_ms"] == 60_000
    end

    test "records the runtime and host identity of the measured environment" do
      environment = Harness.summarize(harness())["environment"]

      assert environment["elixir"] == System.version()
      assert environment["otp"] == List.to_string(:erlang.system_info(:otp_release))

      assert environment["architecture"] ==
               List.to_string(:erlang.system_info(:system_architecture))

      assert is_integer(environment["logical_cpus"]) and environment["logical_cpus"] > 0
      assert environment["os"] == "darwin" or environment["os"] == "linux"
      assert is_map(environment["dependencies"])
    end

    test "records the accepted evidence labels supplied for the run" do
      environment =
        harness(
          provider: "github",
          runner_label: "macos-14-arm64",
          image: "macos-14-arm64-20260801",
          storage: "apfs-nvme"
        )
        |> Harness.summarize()
        |> Map.fetch!("environment")

      assert environment["provider"] == "github"
      assert environment["runner_label"] == "macos-14-arm64"
      assert environment["image"] == "macos-14-arm64-20260801"
      assert environment["storage"] == "apfs-nvme"
    end

    test "marks a mix run as an unreleased artifact" do
      artifact = Harness.summarize(harness())["artifact"]

      assert artifact["kind"] == "mix"
      assert artifact["sha256"] == nil
    end

    test "checksums the artifact when the run names a release executable" do
      path =
        Path.join(System.tmp_dir!(), "pretzel-artifact-#{System.unique_integer([:positive])}")

      File.write!(path, "artifact bytes")
      on_exit(fn -> File.rm(path) end)

      expected = Base.encode16(:crypto.hash(:sha256, "artifact bytes"), case: :lower)
      artifact = harness(artifact_path: path) |> Harness.summarize() |> Map.fetch!("artifact")

      assert artifact["kind"] == "release"
      assert artifact["path"] == path
      assert artifact["sha256"] == expected
    end

    test "encodes the result as JSON that decodes to the same evidence" do
      result = Harness.summarize(harness())

      assert result["schema"] == "pretzel.performance.result/1"
      assert JSON.decode!(Harness.encode!(result)) == result
    end
  end

  describe "measurement privacy" do
    test "limits the result to the documented keys" do
      result = Harness.summarize(harness())

      assert Enum.sort(Map.keys(result)) == @result_keys
    end

    test "limits environment evidence to the documented host and runtime facts" do
      environment = Harness.summarize(harness())["environment"]

      assert Enum.sort(Map.keys(environment)) == @environment_keys
    end

    test "offers no way to record a log message or a command environment value" do
      exported = Pretzel.Performance.Harness.__info__(:functions) |> Keyword.keys() |> Enum.uniq()

      refute :record_message in exported
      refute :record_env in exported
      assert :record_latency in exported
      assert :count in exported
    end
  end

  defp harness(opts \\ []) do
    opts = Keyword.put_new_lazy(opts, :clock, fn -> scripted_clock([0, 1_000_000]) end)
    Harness.new(Keyword.get(opts, :name, "sustained"), opts)
  end

  defp produce(harness, sequences) do
    Enum.reduce(sequences, harness, &Harness.record_sequence(&2, :produced, &1))
  end

  defp observe(harness, kind, sequences) do
    Enum.reduce(sequences, harness, &Harness.record_sequence(&2, kind, &1))
  end

  defp scripted_clock(timestamps) do
    agent =
      start_supervised!(
        Supervisor.child_spec({Agent, fn -> timestamps end},
          id: {Agent, System.unique_integer([:positive])}
        )
      )

    fn -> Agent.get_and_update(agent, fn [head | tail] -> {head, tail} end) end
  end
end
