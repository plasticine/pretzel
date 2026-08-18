defmodule PretzelTest do
  use ExUnit.Case, async: false

  alias Pretzel.Error
  alias Pretzel.Logs
  alias Pretzel.Logs.Supervisor, as: LogsSupervisor
  alias Pretzel.Stack

  setup do
    Stack.shutdown()

    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "pretzel-public-test-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(tmp_dir)

    on_exit(fn ->
      Stack.shutdown()
      File.rm_rf!(tmp_dir)
    end)

    %{tmp_dir: tmp_dir}
  end

  test "the top-level module is the supported stack boundary", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "pretzel.toml")
    File.write!(path, "version = 1\nprocesses = []\n")

    assert :ok = Pretzel.load(path)
    assert Pretzel.snapshot() == %{path: Path.expand(path), processes: []}
    assert Pretzel.logs("missing", 10) == []
    assert :ok = Pretzel.start_all()
    assert :ok = Pretzel.stop_all()

    assert {:error, %Error{}} = Pretzel.start_process("missing")
    assert {:error, %Error{}} = Pretzel.stop_process("missing")
    assert {:error, %Error{}} = Pretzel.restart_process("missing")

    assert :ok = Pretzel.shutdown()
    assert Pretzel.snapshot() == %{path: nil, processes: []}
  end

  test "load returns actionable validation errors through the public boundary", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "missing.toml")

    assert {:error, %Error{} = error} = Pretzel.load(path)
    assert error.path == Path.expand(path)
    assert error.message =~ Path.expand(path)
    assert error.correction != ""
  end

  @tag :log_boundary
  test "the boundary serves durable log windows without exposing adapter types", %{
    tmp_dir: tmp_dir
  } do
    database = Path.join(tmp_dir, "logs.sqlite3")
    ingestor_opts = start_logs(database)

    assert {:ok, _ingestor} =
             Logs.start_ingestor("web", "run-1", Keyword.put(ingestor_opts, :format, :json))

    assert {:ok, 1} =
             Logs.admit("web", "run-1", ~s({"level":"warn","msg":"slow"}), ingestor_opts)

    assert {:ok, window} = Pretzel.log_window("web", reader: __MODULE__.Reader)
    assert [entry] = window.entries
    assert entry.level == "warn"
    assert entry.parsed_message == "slow"
    assert is_binary(entry.cursor)
    assert window.newest_cursor == entry.cursor

    assert {:ok, next} =
             Pretzel.log_window_after("web", entry.cursor, reader: __MODULE__.Reader)

    assert next.entries == []

    assert {:ok, previous} =
             Pretzel.log_window_before("web", entry.cursor, reader: __MODULE__.Reader)

    assert previous.entries == []

    assert {:ok, matched} = Pretzel.log_query(reader: __MODULE__.Reader, min_level: "info")
    assert length(matched.entries) == 1

    assert {:ok, filtered} = Pretzel.log_query(reader: __MODULE__.Reader, min_level: "fatal")
    assert filtered.entries == []
  end

  @tag :log_boundary
  test "a durable log query reports an unavailable subsystem as a value" do
    assert {:error, %Error{} = error} = Pretzel.log_window("web")
    assert error.message =~ "unavailable"
    assert error.correction != ""
  end

  defp start_logs(database) do
    start_supervised!(
      {LogsSupervisor,
       name: nil,
       database: database,
       writer_name: __MODULE__.Writer,
       reader_name: __MODULE__.Reader,
       tail_name: __MODULE__.Tail,
       registry_name: __MODULE__.Registry,
       ingestor_supervisor_name: __MODULE__.IngestorSupervisor}
    )

    [
      writer: __MODULE__.Writer,
      registry: __MODULE__.Registry,
      supervisor: __MODULE__.IngestorSupervisor,
      tail: __MODULE__.Tail,
      max_line_bytes: 16_384
    ]
  end
end
