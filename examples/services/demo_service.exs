defmodule Pretzel.Examples.DemoService do
  @moduledoc false

  @probe_poll_ms 50
  @log_interval_ms 250

  def main(["health-gated", startup_delay_ms]) do
    context = load_context!()
    initialize(context)
    wait_for_probe(context)
    Process.sleep(parse_delay!(startup_delay_ms))
    mark_ready(context)
    log_forever(context, 1)
  end

  def main(["immediate"]) do
    context = load_context!()
    initialize(context)
    log(context, "running without a health check")
    log_forever(context, 1)
  end

  def main(args) do
    IO.puts(
      :stderr,
      "demo service expected [health-gated DELAY_MS] or [immediate], got: #{inspect(args)}"
    )

    System.halt(64)
  end

  defp load_context! do
    name = fetch_env!("PRETZEL_DEMO_NAME")
    state_dir = state_dir!()
    invocation = "portable-example"
    expected_cwd = Path.expand("..", __DIR__)

    if File.cwd!() != expected_cwd do
      IO.puts(:stderr, "[demo:#{name}:stderr] cwd mismatch: #{File.cwd!()}")
      System.halt(65)
    end

    %{
      name: name,
      invocation: invocation,
      pid_path: Path.join(state_dir, "#{name}.pid"),
      probe_path: Path.join(state_dir, "#{name}.probe"),
      ready_at_path: Path.join(state_dir, "#{name}.ready-at"),
      ready_path: Path.join(state_dir, "#{name}.ready"),
      started_at_path: Path.join(state_dir, "#{name}.started-at")
    }
  end

  defp fetch_env!(key) do
    case System.fetch_env(key) do
      {:ok, value} when value != "" -> value
      _missing -> raise "the demo service requires #{key}"
    end
  end

  defp state_dir! do
    root =
      case System.get_env("PRETZEL_DEMO_STATE_ROOT") do
        value when is_binary(value) and value != "" -> value
        _missing -> System.tmp_dir!()
      end

    directory = Path.join(root, "pretzel-demo")
    File.mkdir_p!(directory)
    directory
  end

  defp initialize(context) do
    File.rm(context.probe_path)
    File.rm(context.ready_at_path)
    File.rm(context.ready_path)
    File.write!(context.pid_path, System.pid())
    File.write!(context.started_at_path, Integer.to_string(System.system_time(:microsecond)))
    log(context, "started in #{File.cwd!()} for invocation #{context.invocation}")
  end

  defp wait_for_probe(context) do
    if File.exists?(context.probe_path) do
      log(context, "observed an initial failed readiness probe")
    else
      Process.sleep(@probe_poll_ms)
      wait_for_probe(context)
    end
  end

  defp parse_delay!(value) do
    case Integer.parse(value) do
      {delay_ms, ""} when delay_ms > 0 -> delay_ms
      _invalid -> raise "startup delay must be a positive integer, got: #{inspect(value)}"
    end
  end

  defp mark_ready(context) do
    File.write!(context.ready_at_path, Integer.to_string(System.system_time(:microsecond)))
    File.write!(context.ready_path, context.invocation)
    log(context, "readiness is now healthy")
  end

  defp log_forever(context, tick) do
    IO.puts("[demo:#{context.name}:stdout] tick=#{tick}")
    IO.puts(:stderr, "[demo:#{context.name}:stderr] tick=#{tick}")
    Process.sleep(@log_interval_ms)
    log_forever(context, tick + 1)
  end

  defp log(context, message) do
    IO.puts("[demo:#{context.name}:stdout] #{message}")
    IO.puts(:stderr, "[demo:#{context.name}:stderr] #{message}")
  end
end

Pretzel.Examples.DemoService.main(System.argv())
