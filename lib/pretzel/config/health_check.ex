defmodule Pretzel.Config.HealthCheck do
  @moduledoc """
  Holds a validated command health-check specification.

  The command inherits its process's working directory and environment at
  runtime.
  """

  @enforce_keys [:command]
  defstruct command: nil, args: [], interval_ms: 1_000, timeout_ms: 1_000

  @type t :: %__MODULE__{
          command: String.t(),
          args: [String.t()],
          interval_ms: pos_integer(),
          timeout_ms: pos_integer()
        }
end
