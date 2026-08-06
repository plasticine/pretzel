defmodule Pretzel.Examples.HealthCheck do
  @moduledoc false

  def main([]) do
    context = load_context!()
    validate_cwd!(context)
    check_readiness(context)
  end

  def main(args) do
    IO.puts(:stderr, "demo health check expected no arguments, got: #{inspect(args)}")
    System.halt(64)
  end

  defp load_context! do
    name = fetch_env!("PRETZEL_DEMO_NAME")
    state_dir = state_dir!()

    %{
      expected_cwd: Path.expand("..", __DIR__),
      failures_path: Path.join(state_dir, "#{name}.health-failures"),
      invocation: "portable-example",
      name: name,
      probe_path: Path.join(state_dir, "#{name}.probe"),
      ready_path: Path.join(state_dir, "#{name}.ready")
    }
  end

  defp fetch_env!(key) do
    case System.fetch_env(key) do
      {:ok, value} when value != "" ->
        value

      _missing ->
        IO.puts(:stderr, "demo health check requires #{key}")
        System.halt(64)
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

  defp validate_cwd!(context) do
    if File.cwd!() != context.expected_cwd do
      IO.puts(
        :stderr,
        "[demo-health:#{context.name}] cwd mismatch: expected #{context.expected_cwd}, got #{File.cwd!()}"
      )

      System.halt(65)
    end
  end

  defp check_readiness(context) do
    case File.read(context.ready_path) do
      {:ok, contents} ->
        check_token(context, String.trim(contents))

      {:error, :enoent} ->
        record_failed_probe(context)
        IO.puts(:stderr, "[demo-health:#{context.name}] not ready yet")
        System.halt(1)

      {:error, reason} ->
        IO.puts(
          :stderr,
          "[demo-health:#{context.name}] cannot read readiness: #{inspect(reason)}"
        )

        System.halt(74)
    end
  end

  defp check_token(context, invocation) when invocation == context.invocation do
    IO.puts("[demo-health:#{context.name}] healthy")
    System.halt(0)
  end

  defp check_token(context, _other_invocation) do
    IO.puts(:stderr, "[demo-health:#{context.name}] readiness belongs to another invocation")
    System.halt(2)
  end

  defp record_failed_probe(context) do
    File.write!(context.probe_path, context.invocation)

    File.write!(
      context.failures_path,
      "#{System.system_time(:microsecond)}\n",
      [:append]
    )
  end
end

Pretzel.Examples.HealthCheck.main(System.argv())
