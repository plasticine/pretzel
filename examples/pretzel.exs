elixir =
  System.find_executable("elixir") ||
    raise "the portable Pretzel example requires the elixir executable on PATH"

examples_dir = Path.expand(__DIR__)
service_script = Path.join(examples_dir, "services/demo_service.exs")
health_script = Path.join(examples_dir, "services/health_check.exs")

state_root =
  case System.get_env("PRETZEL_DEMO_STATE_ROOT") do
    nil -> System.tmp_dir!()
    "" -> System.tmp_dir!()
    path -> Path.expand(path)
  end

invocation =
  Enum.join(
    [
      System.pid(),
      System.system_time(:microsecond),
      System.unique_integer([:positive, :monotonic])
    ],
    "-"
  )

state_dir = Path.join(state_root, "pretzel-demo-#{invocation}")
File.mkdir_p!(state_dir)
File.write!(Path.join(state_dir, "invocation"), invocation)

process_env = fn name ->
  %{
    "PRETZEL_DEMO_CWD" => examples_dir,
    "PRETZEL_DEMO_INVOCATION" => invocation,
    "PRETZEL_DEMO_NAME" => name,
    "PRETZEL_DEMO_STATE_DIR" => state_dir
  }
end

health_check = fn ->
  %{
    command: elixir,
    args: [health_script],
    interval_ms: 300,
    timeout_ms: 3_000
  }
end

%{
  processes: [
    %{
      name: "demo-alpha",
      command: elixir,
      args: [service_script, "health-gated", "700"],
      cwd: ".",
      env: process_env.("alpha"),
      health_check: health_check.()
    },
    %{
      name: "demo-beta",
      command: elixir,
      args: [service_script, "health-gated", "700"],
      cwd: ".",
      env: process_env.("beta"),
      depends_on: ["demo-alpha"],
      health_check: health_check.()
    },
    %{
      name: "demo-worker",
      command: elixir,
      args: [service_script, "immediate"],
      cwd: ".",
      env: process_env.("worker"),
      depends_on: ["demo-beta"]
    }
  ]
}
