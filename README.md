# Pretzel

Pretzel is an experimental terminal interface for one local development stack. It starts processes in dependency order and shows their state and logs.

This repository contains a prototype. Pretzel is not production-ready, and its configuration interface is not stable.

## Objective and status

The prototype tests an Elixir/OTP approach to local process orchestration. It provides these core functions:

- Run multiple long-lived operating-system processes.
- Wait for command health checks before dependent processes start.
- Show bounded live logs and process state in a terminal interface.
- Start, stop, and restart selected processes.
- Stop the complete stack in reverse dependency order.

## Requirements

- macOS or Linux
- Elixir 1.20
- Erlang/OTP 29 for the pinned development environment
- Mix
- An ANSI-capable terminal for the interactive interface

The repository pins Elixir 1.20.2 and Erlang/OTP 29.0.4 in `.mise.toml`. The example needs no shell, Docker, database, network, or external service.

## Setup

If you use `mise`, install the pinned tools:

```sh
mise install
```

Then get the project dependencies:

```sh
mix deps.get
```

## Run the example

Run the portable three-process example:

```sh
mix pretzel --config examples/pretzel.toml
```

Pretzel loads the configuration, starts eligible processes, and opens the TUI. Press `q` or Escape to stop the stack and quit.

Without `--config`, Pretzel loads `./pretzel.toml`:

```sh
mix pretzel
```

## Security

Pretzel parses TOML data. It does not evaluate project code.

A configuration file still gives command-execution intent to Pretzel. Load configuration files only from projects that you trust.

**CAUTION:** Do not put secrets in the environment table. A MuonTrap or OTP crash report can include command options.

## Configuration contract

`pretzel.toml` contains version `1` and an ordered array of process tables:

```toml
version = 1

[[processes]]
name = "database"
command = "postgres"

[processes.ready]
timeout = "30s"

[[processes.ready.checks]]
type = "command"
command = "pg_isready"

[[processes]]
name = "web"
command = "server"
args = ["--port", "4000"]
cwd = "."
depends_on = ["database"]
unset_env = ["DEBUG"]

[processes.env]
PORT = "4000"
```

Each process requires `name` and `command`. A process with dependants also requires `ready`.

Relative `cwd` values start at the directory that contains the configuration file. The directory must exist.

Use `env` to set string values. Use `unset_env` to remove inherited names. The same name cannot occur in both fields.

See [`docs/v1-spec.md`](docs/v1-spec.md#7-toml-configuration-contract) for all process, readiness, health, log, and TUI fields.

### No-shell command behavior

Pretzel starts `command` directly with the exact `args` list. It does not pass commands through a shell.

Shell syntax has no special behavior. Pipes, redirects, `&&`, variable expansion, glob expansion, and command substitution are not available.

Use separate processes and dependencies instead of compound shell commands. Pass each argument as one explicit string.

## Portable example chain

The example uses the `elixir` executable and explicit argument lists. It starts three real Elixir OS subprocesses:

```text
demo-alpha (healthy) -> demo-beta (healthy) -> demo-worker (running)
```

1. `demo-alpha` starts and waits for its first health probe.
2. The first probe exits with status `1`, then `demo-alpha` waits for a bounded startup delay.
3. `demo-alpha` writes its readiness file, and its next probe exits with status `0`.
4. `demo-beta` follows the same sequence after `demo-alpha` becomes healthy.
5. `demo-worker` starts only after `demo-beta` becomes healthy.

The example stores temporary state in a `pretzel-demo` directory. Set `PRETZEL_DEMO_STATE_ROOT` to select its parent directory.

The process configuration sets a working directory and environment values. Its health commands inherit both values and validate them.

Each process continuously writes distinct lines to stdout and stderr. The log prefixes are `[demo:alpha:*]`, `[demo:beta:*]`, and `[demo:worker:*]`.

## Process states

| State | Meaning |
| --- | --- |
| `stopped` | The process is not requested and has no daemon. |
| `blocked` | The process is requested, but a dependency is not healthy. |
| `starting` | The daemon started, and Pretzel waits for the first health result. |
| `running` | The daemon is alive and has no health check. |
| `healthy` | The latest health check passed. |
| `unhealthy` | The latest health check failed, but the daemon is alive. |
| `stopping` | Pretzel requested process termination. |
| `failed` | Launch failed, or the daemon exited without an intentional stop. |

## TUI controls

| Key | Action |
| --- | --- |
| `j` or Down Arrow | Select the next process. |
| `k` or Up Arrow | Select the previous process. |
| `s` | Start the selected process and its dependency closure. |
| `x` | Stop the selected process and its dependent closure. |
| `r` | Restart the selected process and restore previously requested dependents. |
| `a` | Start all processes. |
| `X` | Stop all processes. |
| Page Up | Move toward older logs. |
| Page Down | Move toward newer logs. |
| End | Follow the newest logs again. |
| `q` or Escape | Stop the stack in reverse dependency order and quit. |

## Logs and shutdown

Pretzel merges stdout and stderr for each process. It stores complete, sanitized lines and keeps the newest 1,000 lines per process by default.

Failed health checks store the command and result only. Pretzel does not copy health-check output into the process log.

The log pane shows the selected process. It follows new output until you move to older logs.

Normal quit stops known managed processes in reverse dependency order. An unexpected process exit changes its state to `failed`. Pretzel does not restart it automatically.

A process that becomes unhealthy after startup does not stop running dependents. It blocks dependent processes that have not started.

Logs and runtime state exist only in memory. Partial output without a newline is not guaranteed to appear before process exit.

## Tests

Run the example integration test without the interactive TUI:

```sh
mix test test/examples_test.exs
```

This test waits for all three final states and reads each log signature. It stops the stack and makes sure that no known OS PID remains alive.

Run the full project gate:

```sh
mix format --check-formatted
mix compile --warnings-as-errors
mix test
```

## Known prototype limitations

The prototype intentionally excludes these features:

- `process-compose.yml` compatibility
- Shell command strings, pipes, redirects, and shell expansion
- Automatic crash restart policies
- Cascading shutdown after a healthy process becomes unhealthy
- Persistent logs or runtime state
- Log search, filtering, and export
- CPU, memory, and cgroup metrics
- Remote processes, containers, and sandboxing
- Multiple simultaneous stacks in one BEAM instance
- Burrito packaging and production distribution
- Production hardening
- A stable public configuration interface
- Full containment for commands that fork, detach, or run as daemons
- Production hardening for hostile terminal input or terminal setup failures
- Synchronous health-command cleanup after an untrappable coordinator crash

Managed commands must stay in the foreground. Without Linux cgroups, a detached descendant can escape MuonTrap cleanup.

Elui is an early-stage dependency. This prototype does not bound hostile pasted escape sequences or guarantee restoration after every setup failure.
