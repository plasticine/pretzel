defmodule Pretzel.Config.Process do
  @moduledoc """
  Holds one validated long-running process specification.

  Process records remain in config declaration order. Commands and arguments are
  explicit strings and are never passed through a shell.
  """

  alias Pretzel.Config.HealthCheck
  alias Pretzel.Config.ReadyCheck
  alias Pretzel.Config.Settings

  @enforce_keys [:name, :command, :cwd]
  defstruct name: nil,
            command: nil,
            args: [],
            cwd: nil,
            env: %{},
            unset_env: [],
            depends_on: [],
            ready: nil,
            health: nil,
            logs: nil,
            health_check: nil

  @type t :: %__MODULE__{
          name: String.t(),
          command: String.t(),
          args: [String.t()],
          cwd: String.t(),
          env: %{binary() => binary()},
          unset_env: [binary()],
          depends_on: [String.t()],
          ready: ReadyCheck.t() | nil,
          health: HealthCheck.t() | nil,
          logs: Settings.Logs.t() | nil,
          health_check: HealthCheck.runtime_command() | nil
        }
end
