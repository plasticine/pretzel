defmodule Pretzel.Config.ReadyCheck do
  @moduledoc """
  Holds one validated readiness definition.

  Checks remain in configuration order. A list of non-delay checks uses
  first-success semantics. Output checks contain compiled regular expressions, and
  command checks keep the executable separate from its exact argument list.
  """

  defmodule Delay do
    @moduledoc false

    @enforce_keys [:duration_ms]
    defstruct [:duration_ms]

    @type t :: %__MODULE__{duration_ms: pos_integer()}
  end

  defmodule Output do
    @moduledoc false

    @enforce_keys [:pattern]
    defstruct [:pattern]

    @type t :: %__MODULE__{pattern: Regex.t()}
  end

  defmodule Http do
    @moduledoc false

    @enforce_keys [:url]
    defstruct url: nil,
              statuses: Enum.to_list(200..299),
              interval_ms: 500,
              request_timeout_ms: 5_000

    @type t :: %__MODULE__{
            url: String.t(),
            statuses: [integer()],
            interval_ms: pos_integer(),
            request_timeout_ms: pos_integer()
          }
  end

  defmodule Tcp do
    @moduledoc false

    @enforce_keys [:port]
    defstruct host: "127.0.0.1",
              port: nil,
              interval_ms: 500,
              connect_timeout_ms: 5_000

    @type t :: %__MODULE__{
            host: String.t(),
            port: 1..65_535,
            interval_ms: pos_integer(),
            connect_timeout_ms: pos_integer()
          }
  end

  defmodule Command do
    @moduledoc false

    @enforce_keys [:command]
    defstruct command: nil,
              args: [],
              interval_ms: 500,
              attempt_timeout_ms: 5_000

    @type t :: %__MODULE__{
            command: String.t(),
            args: [String.t()],
            interval_ms: pos_integer(),
            attempt_timeout_ms: pos_integer()
          }
  end

  @type check :: Delay.t() | Output.t() | Http.t() | Tcp.t() | Command.t()

  @enforce_keys [:checks]
  defstruct timeout_ms: 30_000, checks: []

  @type t :: %__MODULE__{timeout_ms: pos_integer(), checks: [check()]}
end
