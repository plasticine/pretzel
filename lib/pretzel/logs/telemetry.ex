defmodule Pretzel.Logs.Telemetry do
  @moduledoc """
  Emits log subsystem measurements.

  ## What is measured

  | Event | Measurements | When |
  | -- | -- | -- |
  | `[:pretzel, :logs, :admission]` | `duration_us`, `received_bytes`, `stored_bytes` | one line finished admission |
  | `[:pretzel, :logs, :batch]` | `records`, `duration_us` | the writer committed a batch |
  | `[:pretzel, :logs, :failure]` | `records` | a batch or a clear failed |
  | `[:pretzel, :logs, :dropped]` | `lines`, `bytes` | the emergency tail overflowed |
  | `[:pretzel, :logs, :retention]` | `deleted`, `duration_us` | a retention chunk finished |
  | `[:pretzel, :logs, :query]` | `records`, `bytes`, `duration_us` | the reader served a window |

  ## What is never measured

  Metadata carries process names, outcomes, and normalization flags. It never
  carries log message content and never carries command environment values, so
  attaching a handler cannot leak either a secret from a process environment or
  the text of a line into a metrics pipeline.

  Sizes are reported instead of content: `received_bytes` is what a process
  produced and `stored_bytes` is what survived bounding, so truncation is
  measurable without keeping the bytes that were cut.
  """

  @admission [:pretzel, :logs, :admission]
  @batch [:pretzel, :logs, :batch]
  @failure [:pretzel, :logs, :failure]
  @dropped [:pretzel, :logs, :dropped]
  @retention [:pretzel, :logs, :retention]
  @query [:pretzel, :logs, :query]

  @doc """
  Returns every event this subsystem emits.
  """
  @spec events() :: [[atom()]]
  def events, do: [@admission, @batch, @failure, @dropped, @retention, @query]

  @doc false
  @spec admission(map(), map()) :: :ok
  def admission(measurements, metadata), do: emit(@admission, measurements, metadata)

  @doc false
  @spec batch(map(), map()) :: :ok
  def batch(measurements, metadata), do: emit(@batch, measurements, metadata)

  @doc false
  @spec failure(map(), map()) :: :ok
  def failure(measurements, metadata), do: emit(@failure, measurements, metadata)

  @doc false
  @spec dropped(map(), map()) :: :ok
  def dropped(measurements, metadata), do: emit(@dropped, measurements, metadata)

  @doc false
  @spec retention(map(), map()) :: :ok
  def retention(measurements, metadata), do: emit(@retention, measurements, metadata)

  @doc false
  @spec query(map(), map()) :: :ok
  def query(measurements, metadata), do: emit(@query, measurements, metadata)

  defp emit(event, measurements, metadata) do
    :telemetry.execute(event, measurements, metadata)
  end
end
