defmodule Pretzel.Logs.TelemetryTest do
  use Pretzel.SQLiteCase, async: false

  alias Pretzel.Logs
  alias Pretzel.Logs.Retention
  alias Pretzel.Logs.Supervisor, as: LogsSupervisor
  alias Pretzel.Logs.Telemetry

  @registry __MODULE__.Registry
  @ingestor_supervisor __MODULE__.IngestorSupervisor
  @writer __MODULE__.Writer
  @reader __MODULE__.Reader
  @tail __MODULE__.Tail
  @retention __MODULE__.Retention

  setup %{database: database} do
    start_logs(database)
    attach()
    start_ingestor!("web")
    :ok
  end

  describe "admission measurements" do
    test "reports sizes and outcome for a committed line" do
      assert {:ok, 1} = admit("hello")

      assert_receive {:event, [:pretzel, :logs, :admission], measurements, metadata}
      assert measurements.received_bytes == 5
      assert measurements.stored_bytes == 5
      assert is_integer(measurements.duration_us)
      assert metadata.process_name == "web"
      assert metadata.source == :managed_output
      assert metadata.outcome == :committed
      assert metadata.truncated == false
    end

    test "reports what bounding cut without keeping the bytes" do
      assert {:ok, _cursor} =
               Logs.admit("web", "run-1", String.duplicate("x", 100), registry: @registry)

      assert_receive {:event, [:pretzel, :logs, :admission], measurements, metadata}
      assert measurements.received_bytes == 100
      assert measurements.stored_bytes == 8
      assert metadata.truncated == true
    end

    test "reports a degraded outcome while storage is failing", %{database: database} do
      break_storage!(database)
      assert {:ok, :degraded} = admit("retained")

      assert_receive {:event, [:pretzel, :logs, :admission], _measurements, %{outcome: :degraded}}
    end
  end

  describe "writer measurements" do
    test "reports a committed batch" do
      assert {:ok, 1} = admit("line")

      assert_receive {:event, [:pretzel, :logs, :batch], measurements, metadata}
      assert measurements.records == 1
      assert is_integer(measurements.duration_us)
      assert metadata.outcome == :committed
    end

    test "reports a failed batch", %{database: database} do
      break_storage!(database)
      assert {:ok, :degraded} = admit("doomed")

      assert_receive {:event, [:pretzel, :logs, :failure], measurements, metadata}
      assert measurements.records == 1
      assert metadata.operation == :batch
    end
  end

  describe "dropped measurements" do
    test "reports declared loss when the tail overflows", %{database: database} do
      stop_supervised!(LogsSupervisor)
      start_logs(database, max_records: 2)
      start_ingestor!("web")
      break_storage!(database)

      for index <- 1..5, do: assert({:ok, :degraded} = admit("line-#{index}"))

      assert_receive {:event, [:pretzel, :logs, :dropped], measurements, metadata}
      assert measurements.lines >= 1
      assert measurements.bytes > 0
      assert metadata.reason == :emergency_tail_overflow
    end
  end

  describe "retention measurements" do
    test "reports how many rows a chunk deleted" do
      for index <- 1..5, do: assert({:ok, _cursor} = admit("line-#{index}"))

      assert {:ok, 3} = Retention.sweep(@retention)

      assert_receive {:event, [:pretzel, :logs, :retention], measurements, _metadata}
      assert measurements.deleted >= 1
      assert is_integer(measurements.duration_us)
    end
  end

  describe "query measurements" do
    test "reports page size and truncation" do
      for index <- 1..3, do: assert({:ok, _cursor} = admit("line-#{index}"))

      assert {:ok, window} = Logs.newest_window("web", reader: @reader, limit: 2)
      assert window.truncated == true

      assert_receive {:event, [:pretzel, :logs, :query], measurements, metadata}
      assert measurements.records == 2
      assert measurements.bytes > 0
      assert metadata.kind == :newest
      assert metadata.truncated == true
    end
  end

  describe "what measurements never carry" do
    test "no event carries log message content or an environment value" do
      secret = "super-secret-token-value"

      assert {:ok, _cursor} =
               Logs.admit("web", "run-1", "PASSWORD=#{secret}", registry: @registry)

      assert {:ok, _window} = Logs.newest_window("web", reader: @reader)

      for {measurements, metadata} <- drain_events() do
        refute leaks?(measurements, secret)
        refute leaks?(metadata, secret)
        refute leaks?(metadata, "PASSWORD")
      end
    end

    test "every documented event is one this subsystem emits" do
      assert [:pretzel, :logs, :admission] in Telemetry.events()
      assert [:pretzel, :logs, :batch] in Telemetry.events()
      assert [:pretzel, :logs, :failure] in Telemetry.events()
      assert [:pretzel, :logs, :dropped] in Telemetry.events()
      assert [:pretzel, :logs, :retention] in Telemetry.events()
      assert [:pretzel, :logs, :query] in Telemetry.events()
      assert length(Telemetry.events()) == 6
    end
  end

  defp attach do
    owner = self()
    handler = {__MODULE__, System.unique_integer([:positive])}

    :telemetry.attach_many(
      handler,
      Telemetry.events(),
      fn event, measurements, metadata, _config ->
        send(owner, {:event, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp drain_events(acc \\ []) do
    receive do
      {:event, _name, measurements, metadata} -> drain_events([{measurements, metadata} | acc])
    after
      50 -> acc
    end
  end

  # Any string anywhere in a measurement or metadata term counts as a leak.
  defp leaks?(term, needle) when is_map(term) do
    term
    |> Map.to_list()
    |> Enum.any?(fn {key, value} -> leaks?(key, needle) or leaks?(value, needle) end)
  end

  defp leaks?(term, needle) when is_list(term), do: Enum.any?(term, &leaks?(&1, needle))
  defp leaks?(term, needle) when is_binary(term), do: String.contains?(term, needle)
  defp leaks?(term, needle) when is_atom(term), do: String.contains?(Atom.to_string(term), needle)
  defp leaks?(_term, _needle), do: false

  defp start_logs(database, opts \\ []) do
    start_supervised!(
      {LogsSupervisor,
       Keyword.merge(
         [
           name: nil,
           database: database,
           writer_name: @writer,
           reader_name: @reader,
           tail_name: @tail,
           retention_name: @retention,
           registry_name: @registry,
           ingestor_supervisor_name: @ingestor_supervisor,
           time_retention_ms: nil,
           line_retention: 2,
           retry_interval_ms: 60_000,
           interval_ms: 60_000
         ],
         opts
       )}
    )
  end

  defp start_ingestor!(process_name) do
    {:ok, ingestor} =
      Logs.start_ingestor(process_name, "run-1",
        writer: @writer,
        registry: @registry,
        supervisor: @ingestor_supervisor,
        tail: @tail,
        max_line_bytes: 8
      )

    ingestor
  end

  defp admit(line), do: Logs.admit("web", "run-1", line, registry: @registry)

  defp break_storage!(database) do
    connection = open_database!(database)

    try do
      execute!(connection, """
      CREATE TRIGGER fail_all_inserts
      BEFORE INSERT ON log_records
      BEGIN
        SELECT RAISE(ABORT, 'injected storage failure');
      END
      """)
    after
      close_database(connection)
    end
  end
end
