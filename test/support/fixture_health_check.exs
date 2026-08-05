defmodule Pretzel.FixtureHealthCheck do
  def main([
        state_path,
        count_path,
        active_path,
        overlap_path,
        expected_cwd,
        env_key,
        expected_env
      ]) do
    File.write!(count_path, "invocation\n", [:append])

    case read_live_pid(active_path) do
      pid when is_integer(pid) -> File.write!(overlap_path, "overlap with #{pid}\n", [:append])
      nil -> :ok
    end

    File.write!(active_path, System.pid())

    try do
      validate_context(expected_cwd, env_key, expected_env)
      run(File.read!(state_path) |> String.trim())
    after
      File.rm(active_path)
    end
  end

  def main(args) do
    IO.puts(:stderr, "unexpected health fixture arguments: #{inspect(args)}")
    System.halt(64)
  end

  defp validate_context(expected_cwd, env_key, expected_env) do
    if File.cwd!() != expected_cwd do
      IO.puts(:stderr, "health fixture cwd mismatch: #{File.cwd!()}")
      System.halt(65)
    end

    if System.get_env(env_key) != expected_env do
      IO.puts(:stderr, "health fixture env mismatch for #{env_key}")
      System.halt(66)
    end
  end

  defp run("healthy") do
    IO.puts("fixture healthy")
  end

  defp run("unhealthy") do
    IO.puts(:stderr, "fixture unhealthy")
    System.halt(7)
  end

  defp run("raise") do
    raise "fixture health task failure"
  end

  defp run("ignore_sigterm_delay:" <> instruction) do
    {:ok, _id} = System.trap_signal(:sigterm, fn -> :ok end)
    run("delay:" <> instruction)
  end

  defp run("delay:" <> instruction) do
    [delay, result] = String.split(instruction, ":", parts: 2)
    Process.sleep(delay |> String.replace("_", "") |> String.to_integer())
    run(result)
  end

  defp read_live_pid(path) do
    with {:ok, contents} <- File.read(path),
         {pid, ""} <- Integer.parse(contents),
         true <- os_process_alive?(pid) do
      pid
    else
      _missing_or_dead -> nil
    end
  end

  defp os_process_alive?(pid) do
    kill = System.find_executable("kill") || raise "the kill executable is required"
    {_output, status} = System.cmd(kill, ["-0", Integer.to_string(pid)], stderr_to_stdout: true)
    status == 0
  end
end

Pretzel.FixtureHealthCheck.main(System.argv())
