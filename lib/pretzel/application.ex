defmodule Pretzel.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Logging sits outside the runtime domain on purpose: a managed process must
    # keep running when logging fails, and logging must be able to rebuild without
    # touching a managed process.
    children = [
      Pretzel.Logs.Supervisor,
      Pretzel.LogStore,
      Pretzel.Runtime.Supervisor
    ]

    opts = [strategy: :one_for_one, name: Pretzel.Supervisor]

    with {:ok, supervisor} <- Supervisor.start_link(children, opts) do
      run_native_spike()
      {:ok, supervisor}
    end
  end

  # Phase 1 release-gate scaffolding. A Burrito artifact boots with
  # `-s elixir start_cli`, which halts the runtime when the boot sequence
  # completes, so a concurrent task never reports its result. The spike runs after
  # supervision starts and then halts with its own status. Task V1-41 replaces this
  # with the supervised CLI runner.
  defp run_native_spike do
    if Pretzel.Release.NativeSpike.enabled?() do
      Pretzel.Release.NativeSpike.run_and_halt()
    end
  end
end
