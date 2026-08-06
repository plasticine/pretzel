defmodule Pretzel.Config.ReadyCheckTest do
  use ExUnit.Case, async: true

  alias Pretzel.Config.Process
  alias Pretzel.Config.ReadyCheck
  alias Pretzel.Config.ReadyCheck.Command
  alias Pretzel.Config.ReadyCheck.Delay
  alias Pretzel.Config.ReadyCheck.Http
  alias Pretzel.Config.ReadyCheck.Output
  alias Pretzel.Config.ReadyCheck.Tcp
  alias Pretzel.Config.Validator

  @path "/workspace/project/pretzel.toml"

  setup do
    directory =
      Path.join(
        System.tmp_dir!(),
        "pretzel-ready-check-test-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)

    %{directory: directory}
  end

  test "decodes a sole delay check with the default overall timeout", %{directory: directory} do
    ready = %{"checks" => [%{"type" => "delay", "duration" => "250ms"}]}

    assert {:ok, [%Process{ready: readiness}]} = validate_ready(ready, directory)

    assert readiness == %ReadyCheck{
             timeout_ms: 30_000,
             checks: [%Delay{duration_ms: 250}]
           }
  end

  test "preserves ordered non-delay checks and applies probe defaults", %{directory: directory} do
    ready = %{
      "checks" => [
        %{"type" => "output", "pattern" => "^ready$"},
        %{"type" => "http", "url" => "http://127.0.0.1:4000/ready"},
        %{"type" => "tcp", "port" => 5432},
        %{"type" => "command", "command" => "ready-tool"}
      ]
    }

    assert {:ok, [%Process{ready: readiness}]} = validate_ready(ready, directory)

    assert %ReadyCheck{timeout_ms: 30_000, checks: [output, http, tcp, command]} = readiness
    assert %Output{pattern: %Regex{source: "^ready$"}} = output

    assert http == %Http{
             url: "http://127.0.0.1:4000/ready",
             statuses: Enum.to_list(200..299),
             interval_ms: 500,
             request_timeout_ms: 5_000
           }

    assert tcp == %Tcp{
             host: "127.0.0.1",
             port: 5432,
             interval_ms: 500,
             connect_timeout_ms: 5_000
           }

    assert command == %Command{
             command: "ready-tool",
             args: [],
             interval_ms: 500,
             attempt_timeout_ms: 5_000
           }
  end

  test "decodes explicit probe options and keeps commands separate from arguments", %{
    directory: directory
  } do
    ready = %{
      "timeout" => "45s",
      "checks" => [
        %{
          "type" => "http",
          "url" => "https://localhost/ready",
          "statuses" => [204, 200],
          "interval" => "250ms",
          "request_timeout" => "2s"
        },
        %{
          "type" => "tcp",
          "host" => "::1",
          "port" => 4_000,
          "interval" => "1s",
          "connect_timeout" => "3s"
        },
        %{
          "type" => "command",
          "command" => "echo ready | cat",
          "args" => ["$HOME", ">", "output"],
          "interval" => "2s",
          "attempt_timeout" => "4s"
        }
      ]
    }

    assert {:ok, [%Process{ready: readiness}]} = validate_ready(ready, directory)

    assert %ReadyCheck{timeout_ms: 45_000, checks: [http, tcp, command]} = readiness

    assert %Http{
             statuses: [204, 200],
             interval_ms: 250,
             request_timeout_ms: 2_000
           } = http

    assert %Tcp{host: "::1", port: 4_000, interval_ms: 1_000, connect_timeout_ms: 3_000} =
             tcp

    assert %Command{
             command: "echo ready | cat",
             args: ["$HOME", ">", "output"],
             interval_ms: 2_000,
             attempt_timeout_ms: 4_000
           } = command
  end

  defp validate_ready(ready, directory) do
    Validator.validate(
      %{
        "version" => 1,
        "processes" => [%{"name" => "web", "command" => "server", "ready" => ready}]
      },
      @path,
      directory
    )
  end
end
