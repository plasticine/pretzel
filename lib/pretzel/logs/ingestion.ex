defmodule Pretzel.Logs.Ingestion do
  @moduledoc """
  Supervises the ingestor registry and the ingestor supervisor as one domain.

  An ingestor's identity lives in the registry, so a registry that dies leaves
  every live ingestor registered nowhere and unreachable through
  `Pretzel.Logs.admit/4`. This supervisor rebuilds both children together rather
  than restarting either one in place: it tolerates no restarts, so a child
  failure terminates the domain and `Pretzel.Logs.Supervisor` starts a clean one.

  Rebuilding through `init/1` also clears the transient name conflict a killed
  registry leaves behind. A registry stops its partition processes through link
  propagation, so an in-place restart races the surviving partition name and
  fails with `{:already_started, pid}`. A supervisor retries a failed restart
  without backoff, which exhausts its restart intensity inside that window, so
  the registry is never restarted in place.

  The ingestor supervisor bounds concurrent process runs. Beyond the maximum,
  `Pretzel.Logs.start_ingestor/3` reports `{:error, :max_children}` instead of
  growing the runtime without limit.
  """

  use Supervisor

  @max_ingestors 100
  @name_release_attempts 100
  @name_release_interval_ms 10

  @doc false
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts)

  @doc """
  Returns the default maximum number of concurrent ingestors.
  """
  @spec max_ingestors() :: pos_integer()
  def max_ingestors, do: @max_ingestors

  @impl true
  def init(opts) do
    registry_name = Keyword.fetch!(opts, :registry_name)
    ingestor_supervisor_name = Keyword.fetch!(opts, :ingestor_supervisor_name)
    max_ingestors = Keyword.get(opts, :max_ingestors, @max_ingestors)

    with :ok <- await_namespace_release([registry_name, ingestor_supervisor_name]) do
      children = [
        {Registry, keys: :unique, name: registry_name},
        {DynamicSupervisor,
         strategy: :one_for_one, name: ingestor_supervisor_name, max_children: max_ingestors}
      ]

      Supervisor.init(children, strategy: :one_for_all, max_restarts: 0)
    else
      {:error, names} -> {:stop, {:ingestion_names_still_registered, names}}
    end
  end

  # A killed registry releases its own name before its partitions release
  # theirs, so waiting on the roots alone still loses the restart race. Wait for
  # every name in each root's namespace instead.
  defp await_namespace_release(roots, attempts_left \\ @name_release_attempts) do
    case lingering_names(roots) do
      [] ->
        :ok

      names ->
        if attempts_left > 0 do
          Process.sleep(@name_release_interval_ms)
          await_namespace_release(roots, attempts_left - 1)
        else
          {:error, names}
        end
    end
  end

  defp lingering_names(roots) do
    prefixes = Enum.map(roots, &(Atom.to_string(&1) <> "."))

    Enum.filter(Process.registered(), fn name ->
      name in roots or String.starts_with?(Atom.to_string(name), prefixes)
    end)
  end
end
