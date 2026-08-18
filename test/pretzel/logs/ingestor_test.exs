defmodule Pretzel.Logs.IngestorTest do
  use Pretzel.SQLiteCase, async: false

  alias Pretzel.Logs
  alias Pretzel.Logs.Migrations
  alias Pretzel.Logs.Sanitizer
  alias Pretzel.Logs.Supervisor, as: LogsSupervisor

  @registry __MODULE__.Registry
  @ingestor_supervisor __MODULE__.IngestorSupervisor
  @writer __MODULE__.Writer

  defmodule ImmediateWriter do
    use GenServer

    def start_link(owner), do: GenServer.start_link(__MODULE__, owner)

    @impl true
    def init(owner), do: {:ok, %{owner: owner, cursor: 0}}

    @impl true
    def handle_call({:admit, record}, _from, state) do
      cursor = state.cursor + 1
      send(state.owner, {:record, record, cursor})
      {:reply, {:ok, cursor}, %{state | cursor: cursor}}
    end
  end

  test "the registry owns at most one ingestor for each process run" do
    start_log_infrastructure()
    writer = start_supervised!({ImmediateWriter, self()})

    opts = ingestor_opts(writer)

    assert {:ok, first} = Logs.start_ingestor("web", 1, opts)
    assert {:error, {:already_started, ^first}} = Logs.start_ingestor("web", "1", opts)
    assert {:ok, second_run} = Logs.start_ingestor("web", "run-2", opts)
    assert {:ok, other_process} = Logs.start_ingestor("worker", "run-1", opts)

    assert first != second_run
    assert first != other_process

    raced =
      1..20
      |> Task.async_stream(
        fn _attempt -> Logs.start_ingestor("race", "run-1", opts) end,
        max_concurrency: 20,
        ordered: false
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(raced, &match?({:ok, _pid}, &1)) == 1
    assert Enum.count(raced, &match?({:error, {:already_started, _pid}}, &1)) == 19
  end

  test "sanitizes, bounds, and commits a complete record before returning", %{
    database: database
  } do
    %{writer: writer} = start_configured_logs(database)

    assert {:ok, _ingestor} =
             Logs.start_ingestor(
               "web",
               "run-1",
               ingestor_opts(writer, max_line_bytes: 8)
             )

    before_arrival = System.system_time(:microsecond)
    input = <<"abc", 0xFF, "defghijkl">>

    assert {:ok, 1} = Logs.admit("web", "run-1", input, registry: @registry)
    after_arrival = System.system_time(:microsecond)

    reader = open_database!(database)
    on_exit(fn -> close_database(reader) end)

    assert [
             [
               "web",
               "run-1",
               arrival_at_utc_us,
               "abc\uFFFDde",
               "managed_output",
               1,
               1,
               0,
               0
             ]
           ] =
             query!(
               reader,
               """
               SELECT
                 process_name,
                 run_id,
                 arrival_at_utc_us,
                 message,
                 source,
                 truncated,
                 invalid_utf8,
                 parser_failure,
                 preceding_gap
               FROM log_records
               """
             )

    assert arrival_at_utc_us in before_arrival..after_arrival
  end

  test "an existing ingestor follows the registered writer across its restart", %{
    database: database
  } do
    %{writer: writer, writer_pid: writer_pid} = start_configured_logs(database)

    assert {:ok, _ingestor} = Logs.start_ingestor("web", "run-1", ingestor_opts(writer))
    assert {:ok, 1} = Logs.admit("web", "run-1", "before", registry: @registry)

    Process.exit(writer_pid, :kill)
    restarted_writer = await_restarted_process(writer, writer_pid)

    assert {:ok, 2} = Logs.admit("web", "run-1", "after", registry: @registry)
    assert Process.alive?(restarted_writer)
  end

  test "preserves committed insertion order for one process run", %{database: database} do
    %{writer: writer} = start_configured_logs(database)

    assert {:ok, _ingestor} = Logs.start_ingestor("web", "run-1", ingestor_opts(writer))

    assert {:ok, 1} = Logs.admit("web", "run-1", "first", registry: @registry)
    assert {:ok, 2} = Logs.admit("web", "run-1", "second", registry: @registry)
    assert {:ok, 3} = Logs.admit("web", "run-1", "third", registry: @registry)

    reader = open_database!(database)
    on_exit(fn -> close_database(reader) end)

    assert query!(reader, "SELECT cursor, message FROM log_records ORDER BY cursor") == [
             [1, "first"],
             [2, "second"],
             [3, "third"]
           ]
  end

  @tag :backpressure
  test "slow normalization backpressures only its own process callback" do
    start_log_infrastructure()
    writer = start_supervised!({ImmediateWriter, self()})
    test_process = self()

    blocking_sanitizer = fn input, max_line_bytes ->
      send(test_process, {:sanitizing, self()})

      receive do
        :continue -> Sanitizer.sanitize(input, max_line_bytes)
      end
    end

    assert {:ok, slow_ingestor} =
             Logs.start_ingestor(
               "slow",
               "run-1",
               ingestor_opts(writer, sanitizer: blocking_sanitizer)
             )

    assert {:ok, _fast_ingestor} =
             Logs.start_ingestor("fast", "run-1", ingestor_opts(writer))

    slow = Task.async(fn -> Logs.admit("slow", "run-1", "slow", registry: @registry) end)

    assert_receive {:sanitizing, sanitizer_process}, 1_000
    assert sanitizer_process == slow_ingestor
    assert Task.yield(slow, 0) == nil
    assert Process.info(slow_ingestor, :message_queue_len) == {:message_queue_len, 0}

    fast = Task.async(fn -> Logs.admit("fast", "run-1", "fast", registry: @registry) end)

    assert {:ok, 1} = Task.await(fast, 1_000)
    assert_receive {:record, %{process_name: "fast", message: "fast"}, 1}
    assert Task.yield(slow, 0) == nil

    send(sanitizer_process, :continue)

    assert {:ok, 2} = Task.await(slow, 1_000)
    assert_receive {:record, %{process_name: "slow", message: "slow"}, 2}
  end

  @tag :backpressure
  test "returns an error instead of exiting while the registry is unavailable" do
    supervisor = start_log_infrastructure()
    writer = start_supervised!({ImmediateWriter, self()})

    assert {:ok, _ingestor} = Logs.start_ingestor("web", "run-1", ingestor_opts(writer))

    :sys.suspend(supervisor)
    on_exit(fn -> if Process.alive?(supervisor), do: :sys.resume(supervisor) end)

    registry = Process.whereis(@registry)
    Process.exit(registry, :kill)
    await_process_exit(registry)

    assert {:error, %Pretzel.Error{} = error} =
             Logs.admit("web", "run-1", "line", registry: @registry)

    assert error.message =~ "unavailable"
    :sys.resume(supervisor)
  end

  @tag :backpressure
  test "one in-flight callback per process keeps concurrent mailboxes bounded", %{
    database: database
  } do
    %{writer: writer, writer_pid: writer_pid} = start_configured_logs(database)
    assert {:ok, blocker} = Migrations.initialize(database)
    on_exit(fn -> close_database(blocker) end)

    ingestors =
      for process <- 1..100 do
        process_name = "process-#{process}"
        assert {:ok, ingestor} = Logs.start_ingestor(process_name, "run-1", ingestor_opts(writer))
        {process_name, ingestor}
      end

    assert {:error, :max_children} =
             Logs.start_ingestor("process-101", "run-1", ingestor_opts(writer))

    :sys.suspend(writer_pid)

    admissions =
      for {process_name, _ingestor} <- ingestors do
        {process_name,
         Task.async(fn ->
           Logs.admit(process_name, "run-1", process_name, registry: @registry)
         end)}
      end

    assert 100 = await_mailbox_length(writer_pid, 100)
    execute!(blocker, "BEGIN IMMEDIATE")
    :sys.resume(writer_pid)

    Process.sleep(150)

    assert Enum.all?(admissions, fn {_process_name, admission} ->
             Task.yield(admission, 0) == nil
           end)

    assert Enum.all?(ingestors, fn {_name, ingestor} ->
             Process.info(ingestor, :message_queue_len) == {:message_queue_len, 0}
           end)

    assert {:message_queue_len, writer_mailbox} = Process.info(writer_pid, :message_queue_len)
    assert writer_mailbox <= 1

    execute!(blocker, "ROLLBACK")

    committed =
      Enum.map(admissions, fn {process_name, admission} ->
        assert {:ok, cursor} = Task.await(admission, 2_000)
        {cursor, process_name}
      end)

    assert committed |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Enum.to_list(1..100)

    reader = open_database!(database)
    on_exit(fn -> close_database(reader) end)

    assert query!(reader, "SELECT cursor, process_name FROM log_records ORDER BY cursor") ==
             committed
             |> Enum.sort()
             |> Enum.map(fn {cursor, process_name} -> [cursor, process_name] end)
  end

  test "normalizes an integer run ID for the key and the durable record", %{database: database} do
    %{writer: writer} = start_configured_logs(database)

    assert {:ok, _ingestor} = Logs.start_ingestor("web", 7, ingestor_opts(writer))
    assert {:ok, 1} = Logs.admit("web", 7, "integer", registry: @registry)
    assert {:ok, 2} = Logs.admit("web", "7", "binary", registry: @registry)

    reader = open_database!(database)
    on_exit(fn -> close_database(reader) end)

    assert query!(reader, "SELECT run_id, message FROM log_records ORDER BY cursor") == [
             ["7", "integer"],
             ["7", "binary"]
           ]
  end

  test "stopping an ingestor is idempotent and survives an unavailable registry" do
    start_log_infrastructure()
    writer = start_supervised!({ImmediateWriter, self()})
    opts = ingestor_opts(writer)

    assert {:ok, ingestor} = Logs.start_ingestor("web", "run-1", opts)

    assert :ok = Logs.stop_ingestor("web", "run-1", opts)
    await_process_exit(ingestor)

    assert :ok = Logs.stop_ingestor("web", "run-1", opts)
    assert :ok = Logs.stop_ingestor("web", "run-1", registry: __MODULE__.MissingRegistry)
  end

  test "starting an ingestor reports an unavailable domain instead of exiting" do
    start_log_infrastructure()
    writer = start_supervised!({ImmediateWriter, self()})

    assert {:error, %Pretzel.Error{} = error} =
             Logs.start_ingestor(
               "web",
               "run-1",
               ingestor_opts(writer, supervisor: __MODULE__.MissingSupervisor)
             )

    assert error.message =~ "unavailable"
  end

  @tag :structured
  test "stores the fields parsed during admission", %{database: database} do
    %{writer: writer} = start_configured_logs(database)

    assert {:ok, _ingestor} =
             Logs.start_ingestor("web", "run-1", ingestor_opts(writer, format: :json))

    assert {:ok, 1} =
             Logs.admit(
               "web",
               "run-1",
               ~s({"level":"warn","msg":"slow query","logger":"repo","ms":42}),
               registry: @registry
             )

    assert structured_row(database) == [
             ~s({"level":"warn","msg":"slow query","logger":"repo","ms":42}),
             "warn",
             "slow query",
             "repo",
             ~s({"ms":42}),
             0
           ]
  end

  @tag :structured
  test "parses the sanitized line, so control data cannot break a record", %{database: database} do
    %{writer: writer} = start_configured_logs(database)

    assert {:ok, _ingestor} =
             Logs.start_ingestor("web", "run-1", ingestor_opts(writer, format: :json))

    wrapped = <<0x1B, "[32m", ~s({"level":"info","msg":"green"}), 0x1B, "[0m">>
    assert {:ok, 1} = Logs.admit("web", "run-1", wrapped, registry: @registry)

    assert [_message, "info", "green", nil, nil, 0] = structured_row(database)
  end

  @tag :structured
  test "keeps the normalized text and flags a parse failure", %{database: database} do
    %{writer: writer} = start_configured_logs(database)

    assert {:ok, _ingestor} =
             Logs.start_ingestor("web", "run-1", ingestor_opts(writer, format: :json))

    assert {:ok, 1} = Logs.admit("web", "run-1", "not json at all", registry: @registry)

    assert structured_row(database) == ["not json at all", nil, nil, nil, nil, 1]
  end

  @tag :structured
  test "a truncated structured line fails to parse", %{database: database} do
    %{writer: writer} = start_configured_logs(database)

    assert {:ok, _ingestor} =
             Logs.start_ingestor(
               "web",
               "run-1",
               ingestor_opts(writer, format: :json, max_line_bytes: 16)
             )

    assert {:ok, 1} =
             Logs.admit("web", "run-1", ~s({"level":"info","msg":"gone"}), registry: @registry)

    assert [message, nil, nil, nil, nil, 1] = structured_row(database)
    assert message == ~s({"level":"info",)
  end

  @tag :structured
  test "logfmt mode stores structured fields", %{database: database} do
    %{writer: writer} = start_configured_logs(database)

    assert {:ok, _ingestor} =
             Logs.start_ingestor("web", "run-1", ingestor_opts(writer, format: :logfmt))

    assert {:ok, 1} =
             Logs.admit("web", "run-1", ~s(level=error msg="disk full" code=28),
               registry: @registry
             )

    assert [_message, "error", "disk full", nil, ~s({"code":"28"}), 0] = structured_row(database)
  end

  @tag :structured
  test "text mode is the default and stores no structured fields", %{database: database} do
    %{writer: writer} = start_configured_logs(database)

    assert {:ok, _ingestor} = Logs.start_ingestor("web", "run-1", ingestor_opts(writer))

    assert {:ok, 1} =
             Logs.admit("web", "run-1", ~s({"level":"info","msg":"ignored"}), registry: @registry)

    assert structured_row(database) == [
             ~s({"level":"info","msg":"ignored"}),
             nil,
             nil,
             nil,
             nil,
             0
           ]
  end

  defp structured_row(database) do
    reader = open_database!(database)
    on_exit(fn -> close_database(reader) end)

    [row] =
      query!(reader, """
      SELECT message, level, parsed_message, logger, structured_fields_json, parser_failure
      FROM log_records
      """)

    row
  end

  defp start_log_infrastructure do
    start_supervised!(
      {LogsSupervisor,
       name: nil,
       tail_name: __MODULE__.Tail,
       registry_name: @registry,
       ingestor_supervisor_name: @ingestor_supervisor}
    )
  end

  defp start_configured_logs(database) do
    supervisor =
      start_supervised!(
        {LogsSupervisor,
         name: nil,
         database: database,
         writer_name: @writer,
         tail_name: __MODULE__.Tail,
         registry_name: @registry,
         ingestor_supervisor_name: @ingestor_supervisor}
      )

    %{supervisor: supervisor, writer: @writer, writer_pid: GenServer.whereis(@writer)}
  end

  defp ingestor_opts(writer, overrides \\ []) do
    Keyword.merge(
      [
        writer: writer,
        registry: @registry,
        supervisor: @ingestor_supervisor,
        tail: __MODULE__.Tail,
        max_line_bytes: 16_384
      ],
      overrides
    )
  end

  defp await_restarted_process(name, previous) do
    Enum.reduce_while(1..100, nil, fn _attempt, _pid ->
      case GenServer.whereis(name) do
        pid when is_pid(pid) and pid != previous ->
          {:halt, pid}

        _other ->
          Process.sleep(10)
          {:cont, nil}
      end
    end) || flunk("process did not restart")
  end

  defp await_process_exit(process) do
    Enum.reduce_while(1..100, false, fn _attempt, _stopped ->
      if Process.alive?(process) do
        Process.sleep(10)
        {:cont, false}
      else
        {:halt, true}
      end
    end) || flunk("process did not stop")
  end

  defp await_mailbox_length(process, expected) do
    Enum.reduce_while(1..100, nil, fn _attempt, _length ->
      case Process.info(process, :message_queue_len) do
        {:message_queue_len, length} when length >= expected ->
          {:halt, length}

        _other ->
          Process.sleep(10)
          {:cont, nil}
      end
    end) || flunk("process mailbox did not reach #{expected} messages")
  end
end
