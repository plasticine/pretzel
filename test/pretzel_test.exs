defmodule PretzelTest do
  use ExUnit.Case, async: false

  alias Pretzel.Error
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
    path = Path.join(tmp_dir, "pretzel.exs")
    File.write!(path, inspect(%{processes: []}, pretty: true))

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
    path = Path.join(tmp_dir, "missing.exs")

    assert {:error, %Error{} = error} = Pretzel.load(path)
    assert error.path == Path.expand(path)
    assert error.message =~ Path.expand(path)
    assert error.correction != ""
  end
end
