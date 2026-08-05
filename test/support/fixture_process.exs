defmodule Pretzel.FixtureProcess do
  def main(["run", pid_path]) do
    run(pid_path)
  end

  def main(["run_ignore_sigterm", pid_path]) do
    {:ok, _id} = System.trap_signal(:sigterm, fn -> :ok end)
    run(pid_path)
  end

  def main(["run_guarded_ignore_sigterm", pid_path, overlap_path]) do
    case read_pid(pid_path) do
      pid when is_integer(pid) ->
        if os_process_alive?(pid), do: File.write!(overlap_path, "overlap\n", [:append])

      _missing ->
        :ok
    end

    {:ok, _id} = System.trap_signal(:sigterm, fn -> :ok end)
    run(pid_path)
  end

  def main(["exit", pid_path, status]) do
    status = String.to_integer(status)
    write_pid(pid_path)
    IO.puts("fixture exiting with status #{status}")
    System.halt(status)
  end

  def main(args) do
    IO.puts(:stderr, "unexpected fixture arguments: #{inspect(args)}")
    System.halt(64)
  end

  defp run(pid_path) do
    write_pid(pid_path)
    IO.puts("fixture stdout")
    IO.puts(:stderr, "fixture stderr")
    Process.sleep(:infinity)
  end

  defp write_pid(path) do
    File.write!(path, System.pid())
  end

  defp read_pid(path) do
    with {:ok, contents} <- File.read(path),
         {pid, ""} <- Integer.parse(contents) do
      pid
    else
      _error -> nil
    end
  end

  defp os_process_alive?(pid) do
    kill = System.find_executable("kill") || raise "the kill executable is required"
    {_output, status} = System.cmd(kill, ["-0", Integer.to_string(pid)], stderr_to_stdout: true)
    status == 0
  end
end

Pretzel.FixtureProcess.main(System.argv())
