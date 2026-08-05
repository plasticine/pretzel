defmodule Pretzel.Config.Process do
  @moduledoc """
  Holds one validated long-running process specification.

  Process records remain in config declaration order. Commands and arguments are
  explicit strings and are never passed through a shell.
  """

  alias Pretzel.Config.HealthCheck

  @enforce_keys [:name, :command, :cwd]
  defstruct name: nil,
            command: nil,
            args: [],
            cwd: nil,
            env: %{},
            depends_on: [],
            health_check: nil

  @type t :: %__MODULE__{
          name: String.t(),
          command: String.t(),
          args: [String.t()],
          cwd: String.t(),
          env: %{String.t() => String.t() | nil},
          depends_on: [String.t()],
          health_check: HealthCheck.t() | nil
        }
end
