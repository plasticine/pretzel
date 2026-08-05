defmodule Pretzel.LogStoreTest do
  use ExUnit.Case, async: true

  alias Pretzel.LogStore

  test "the application starts the named runtime supervisors and log store" do
    assert Process.whereis(Pretzel.ProcessSupervisor)
    assert Process.whereis(Pretzel.HealthSupervisor)
    assert Process.whereis(LogStore)

    process_name = "application-store-#{inspect(self())}"

    assert :ok = LogStore.append(process_name, "line")
    assert LogStore.tail(process_name, 1) == ["line"]
  end

  test "append is synchronous and keeps process logs in insertion order" do
    store = start_store(limit: 5)

    assert :ok = LogStore.append(store, "web", "first")
    assert :ok = LogStore.append(store, "worker", "other")
    assert :ok = LogStore.append(store, "web", "second")

    assert LogStore.tail(store, "web", 5) == ["first", "second"]
    assert LogStore.tail(store, "worker", 5) == ["other"]
  end

  test "reset synchronously empties every process queue" do
    store = start_store(limit: 5)

    assert :ok = LogStore.append(store, "web", "first")
    assert :ok = LogStore.append(store, "worker", "other")

    assert :ok = LogStore.reset(store)
    assert %{logs: %{}} = :sys.get_state(store)
    assert LogStore.tail(store, "web", 5) == []
    assert LogStore.tail(store, "worker", 5) == []

    Enum.each(1..6, fn number ->
      assert :ok = LogStore.append(store, "web", Integer.to_string(number))
    end)

    assert LogStore.tail(store, "web", 10) == ["2", "3", "4", "5", "6"]
  end

  test "retains only the configured number of newest lines per process" do
    store = start_store(limit: 3)

    Enum.each(1..4, fn number ->
      LogStore.append(store, "web", "web #{number}")
      LogStore.append(store, "worker", "worker #{number}")
    end)

    assert LogStore.tail(store, "web", 10) == ["web 2", "web 3", "web 4"]
    assert LogStore.tail(store, "worker", 10) == ["worker 2", "worker 3", "worker 4"]
  end

  test "retains 1,000 lines by default" do
    store = start_store()

    Enum.each(1..1_001, fn number ->
      LogStore.append(store, "web", Integer.to_string(number))
    end)

    lines = LogStore.tail(store, "web", 2_000)

    assert length(lines) == 1_000
    assert hd(lines) == "2"
    assert List.last(lines) == "1001"
  end

  test "tail returns at most the requested newest lines" do
    store = start_store(limit: 5)

    Enum.each(1..5, fn number ->
      LogStore.append(store, "web", Integer.to_string(number))
    end)

    assert LogStore.tail(store, "web", 2) == ["4", "5"]
    assert LogStore.tail(store, "web", 0) == []
    assert LogStore.tail(store, "missing", 5) == []
  end

  test "replaces invalid UTF-8 and removes terminal escape sequences and unsafe controls" do
    store = start_store()

    dirty_line =
      IO.iodata_to_binary([
        "\e[31mred\e[0m ",
        "\u009B32mgreen\u009B0m ",
        "\e]0;changed title\a",
        "\e7safe\e8 ",
        "\e]8;;https://example.test\e\\link\e]8;;\e\\ ",
        "snowman ☃ ",
        <<0, 7, 8, 11, 12, 13, 31, 127, 194, 133>>,
        <<"bad", 255, "utf">>
      ])

    LogStore.append(store, "web", dirty_line)

    assert LogStore.tail(store, "web", 1) == ["red green safe link snowman ☃ bad�utf"]
  end

  test "serializes concurrent append calls without losing or reordering a caller's lines" do
    store = start_store(limit: 200)

    tasks =
      for writer <- 1..8 do
        Task.async(fn ->
          Enum.each(1..25, fn sequence ->
            :ok = LogStore.append(store, "web", "#{writer}:#{sequence}")
          end)
        end)
      end

    Task.await_many(tasks)
    lines = LogStore.tail(store, "web", 200)

    assert length(lines) == 200
    assert MapSet.size(MapSet.new(lines)) == 200

    Enum.each(1..8, fn writer ->
      assert Enum.filter(lines, &String.starts_with?(&1, "#{writer}:")) ==
               Enum.map(1..25, &"#{writer}:#{&1}")
    end)
  end

  defp start_store(opts \\ []) do
    opts = Keyword.put_new(opts, :name, nil)
    start_supervised!({LogStore, opts})
  end
end
