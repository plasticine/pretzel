defmodule Pretzel.Error do
  @moduledoc """
  Describes a recoverable caller or configuration error.

  The structured location fields let callers present the failing config path,
  process, and field separately from the suggested correction.
  """

  defexception [:message, :path, :process, :field, :correction]

  @type field :: atom() | String.t() | nil

  @type t :: %__MODULE__{
          message: String.t(),
          path: String.t(),
          process: String.t() | nil,
          field: field(),
          correction: String.t()
        }
end
