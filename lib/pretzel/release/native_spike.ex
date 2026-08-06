defmodule Pretzel.Release.NativeSpike do
  @moduledoc """
  Proves the MuonTrap and Exqlite native components inside one packaged artifact.

  The spike answers the Phase 1 release gate in `docs/v1-spec.md` section 28. It
  starts a managed operating-system process through MuonTrap, captures its output,
  proves native cleanup, and completes a file-backed SQLite migrate, write, close,
  reopen, and read cycle outside the Burrito extraction directory.

  `run/1` returns a report. `encode!/1` renders the report as release-gate evidence.
  `run_and_halt/1` prints the evidence and exits with a nonzero status when a check
  fails, so a release job fails on the component that failed.

  This module is Phase 1 scaffolding. It is not a user command.
  """

  @schema "pretzel.native_spike/1"
  @evidence_variable "PRETZEL_NATIVE_SPIKE_EVIDENCE"
  @marker "pretzel-native-spike"
  @database_name "native-spike.sqlite3"
  @sleep_seconds "300"
  @cleanup_timeout_ms 5_000
  @cleanup_poll_ms 25
  @os_pid_timeout_ms 2_000
  @child_pid_timeout_ms 2_000

  @doc """
  Returns true when the release job requested the native spike.

  A release job sets `PRETZEL_NATIVE_SPIKE=1`. Any other value leaves the artifact
  in its normal mode.
  """
  def enabled?, do: System.get_env("PRETZEL_NATIVE_SPIKE") == "1"

  @doc """
  Runs every native check and returns the report.

  Accepted options are `:state_dir`, `:database_path`, `:echo_command`, and
  `:sleep_command`. The command options exist so tests can prove that a failure
  identifies its native component.
  """
  def run(opts \\ []) do
    state_dir = Keyword.get(opts, :state_dir) || default_state_dir()
    database = Keyword.get(opts, :database_path) || Path.join(state_dir, @database_name)
    echo = Keyword.get(opts, :echo_command, "echo")
    sleep = Keyword.get(opts, :sleep_command, "sleep")

    checks =
      [
        check(:state_path, :outside_code_root, outside_code_root(database)),
        check(:muontrap, :captured_output, captured_output(echo)),
        check(:muontrap, :native_cleanup, native_cleanup(sleep))
      ] ++ database_checks(ensure_directory(Path.dirname(database)), database)

    %{
      ok?: Enum.all?(checks, &(&1.result == :ok)),
      checks: checks,
      paths: %{state_dir: state_dir, database: database},
      environment: environment(),
      artifact: artifact()
    }
  end

  @doc """
  Returns the component of the first failed check, or `nil` when every check passed.
  """
  def failed_component(report) do
    case Enum.find(report.checks, &(&1.result != :ok)) do
      nil -> nil
      failed -> failed.component
    end
  end

  @doc """
  Renders a report as release-gate evidence.
  """
  def encode!(report) do
    JSON.encode!(%{
      "schema" => @schema,
      "ok" => report.ok?,
      "failed_component" => encode_atom(failed_component(report)),
      "checks" => Enum.map(report.checks, &encode_check/1),
      "paths" => %{
        "state_dir" => report.paths.state_dir,
        "database" => report.paths.database
      },
      "environment" => report.environment,
      "artifact" => report.artifact
    })
  end

  @doc """
  Writes release-gate evidence to one file.

  A `nil` path writes nothing. The Burrito wrapper prints its own progress to
  standard output, so a release job reads the evidence from this file instead of
  from a shared stream.
  """
  def write_evidence(_report, nil), do: :ok

  def write_evidence(report, path) do
    case File.write(path, [encode!(report), "\n"]) do
      :ok -> :ok
      {:error, reason} -> {:error, "could not write #{path}: #{inspect(reason)}"}
    end
  end

  @doc """
  Runs every check, reports the evidence, and exits.

  The evidence goes to standard output and to the file named by
  `PRETZEL_NATIVE_SPIKE_EVIDENCE`. The exit status is `0` when every check passed
  and `1` when one failed.
  """
  def run_and_halt(opts \\ []) do
    report = run(opts)
    evidence = Keyword.get(opts, :evidence_path) || System.get_env(@evidence_variable)

    IO.write([encode!(report), "\n"])

    case write_evidence(report, evidence) do
      :ok -> :ok
      {:error, reason} -> IO.write(:stderr, [reason, "\n"])
    end

    if report.ok? do
      System.halt(0)
    else
      IO.write(:stderr, ["native spike failed in ", to_string(failed_component(report)), "\n"])
      System.halt(1)
    end
  end

  defp check(component, name, result) do
    %{component: component, check: name, result: result}
  end

  defp outside_code_root(database) do
    root = List.to_string(:code.root_dir())
    expanded = Path.expand(database)

    if expanded == root or String.starts_with?(expanded, root <> "/") do
      {:error, "the database #{expanded} is inside the code root #{root}"}
    else
      :ok
    end
  end

  defp captured_output(command) do
    case System.find_executable(command) do
      nil ->
        {:error, "the #{command} executable is not available"}

      executable ->
        {output, status} = MuonTrap.cmd(executable, [@marker], stderr_to_stdout: true)

        cond do
          status != 0 -> {:error, "#{command} exited with status #{status}"}
          not String.contains?(output, @marker) -> {:error, "#{command} captured no output"}
          true -> :ok
        end
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp native_cleanup(command) do
    case System.find_executable(command) do
      nil -> {:error, "the #{command} executable is not available"}
      executable -> terminate_daemon(executable)
    end
  end

  defp terminate_daemon(executable) do
    child =
      Supervisor.child_spec(
        {MuonTrap.Daemon, [executable, [@sleep_seconds], [stderr_to_stdout: true]]},
        id: :pretzel_native_spike,
        restart: :temporary
      )

    case DynamicSupervisor.start_child(Pretzel.ProcessSupervisor, child) do
      {:ok, daemon} ->
        pids =
          with {:ok, wrapper_pid} <- await_os_pid(daemon),
               {:ok, managed_pid} <- await_child_os_pid(wrapper_pid) do
            {:ok, wrapper_pid, managed_pid}
          end

        _stopped = DynamicSupervisor.terminate_child(Pretzel.ProcessSupervisor, daemon)
        await_terminated_pids(pids)

      {:error, reason} ->
        {:error, "MuonTrap did not start a managed child: #{inspect(reason)}"}
    end
  end

  defp await_terminated_pids({:ok, wrapper_pid, managed_pid}) do
    with :ok <- await_native_exit(wrapper_pid), do: await_native_exit(managed_pid)
  end

  defp await_terminated_pids({:error, reason}) do
    {:error, "MuonTrap did not expose its managed child: #{inspect(reason)}"}
  end

  defp await_os_pid(daemon) do
    await_os_pid(daemon, System.monotonic_time(:millisecond) + @os_pid_timeout_ms)
  end

  defp await_os_pid(daemon, deadline) do
    case MuonTrap.Daemon.os_pid(daemon) do
      os_pid when is_integer(os_pid) ->
        {:ok, os_pid}

      :error ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(@cleanup_poll_ms)
          await_os_pid(daemon, deadline)
        else
          {:error, "MuonTrap reported no operating-system pid"}
        end
    end
  catch
    :exit, reason -> {:error, "the MuonTrap daemon stopped: #{inspect(reason)}"}
  end

  defp await_child_os_pid(wrapper_pid) do
    case System.find_executable("pgrep") do
      nil ->
        {:error, "the pgrep executable is required to observe the managed child"}

      pgrep ->
        await_child_os_pid(
          pgrep,
          wrapper_pid,
          System.monotonic_time(:millisecond) + @child_pid_timeout_ms
        )
    end
  end

  defp await_child_os_pid(pgrep, wrapper_pid, deadline) do
    {output, status} =
      System.cmd(pgrep, ["-P", Integer.to_string(wrapper_pid)], stderr_to_stdout: true)

    case {status, Integer.parse(String.trim(output))} do
      {0, {managed_pid, _rest}} ->
        {:ok, managed_pid}

      {1, _no_child} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(@cleanup_poll_ms)
          await_child_os_pid(pgrep, wrapper_pid, deadline)
        else
          {:error, "MuonTrap reported no managed child pid"}
        end

      {status, _output} ->
        {:error, "pgrep exited with status #{status}"}
    end
  end

  defp await_native_exit(os_pid) do
    case System.find_executable("kill") do
      nil ->
        {:error, "the kill executable is required to observe native cleanup"}

      kill ->
        await_native_exit(kill, os_pid, System.monotonic_time(:millisecond) + @cleanup_timeout_ms)
    end
  end

  defp await_native_exit(kill, os_pid, deadline) do
    cond do
      not os_process_alive?(kill, os_pid) ->
        :ok

      System.monotonic_time(:millisecond) < deadline ->
        Process.sleep(@cleanup_poll_ms)
        await_native_exit(kill, os_pid, deadline)

      true ->
        {:error, "the MuonTrap wrapper #{os_pid} stayed alive for #{@cleanup_timeout_ms} ms"}
    end
  end

  defp os_process_alive?(kill, os_pid) do
    {_output, status} =
      System.cmd(kill, ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true)

    status == 0
  end

  defp database_checks({:error, reason}, _database) do
    [
      check(:exqlite, :migrate, {:error, reason}),
      check(:exqlite, :write_reopen_read, {:error, reason})
    ]
  end

  defp database_checks(:ok, database) do
    case migrate(database) do
      :ok ->
        [
          check(:exqlite, :migrate, :ok),
          check(:exqlite, :write_reopen_read, write_reopen_read(database))
        ]

      {:error, reason} ->
        [
          check(:exqlite, :migrate, {:error, reason}),
          check(:exqlite, :write_reopen_read, {:error, "the migration did not complete"})
        ]
    end
  end

  defp migrate(database) do
    with_connection(database, fn connection ->
      statements = [
        "CREATE TABLE IF NOT EXISTS spike_migrations (version INTEGER PRIMARY KEY)",
        "CREATE TABLE IF NOT EXISTS spike_records (id INTEGER PRIMARY KEY, marker TEXT NOT NULL)",
        "INSERT OR IGNORE INTO spike_migrations (version) VALUES (1)"
      ]

      Enum.reduce_while(statements, :ok, fn statement, :ok ->
        case Exqlite.Sqlite3.execute(connection, statement) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, "#{statement} failed: #{inspect(reason)}"}}
        end
      end)
    end)
  end

  defp write_reopen_read(database) do
    with :ok <- write(database), do: read(database)
  end

  defp write(database) do
    with_connection(database, fn connection ->
      with {:ok, statement} <-
             Exqlite.Sqlite3.prepare(connection, "INSERT INTO spike_records (marker) VALUES (?1)"),
           :ok <- Exqlite.Sqlite3.bind(statement, [@marker]),
           :done <- Exqlite.Sqlite3.step(connection, statement),
           :ok <- Exqlite.Sqlite3.release(connection, statement) do
        :ok
      else
        unexpected -> {:error, "the insert failed: #{inspect(unexpected)}"}
      end
    end)
  end

  defp read(database) do
    with_connection(database, fn connection ->
      with {:ok, statement} <-
             Exqlite.Sqlite3.prepare(
               connection,
               "SELECT marker FROM spike_records ORDER BY id DESC LIMIT 1"
             ),
           {:row, [@marker]} <- Exqlite.Sqlite3.step(connection, statement),
           :ok <- Exqlite.Sqlite3.release(connection, statement) do
        :ok
      else
        unexpected -> {:error, "the read after reopen failed: #{inspect(unexpected)}"}
      end
    end)
  end

  defp with_connection(database, operation) do
    case Exqlite.Sqlite3.open(database) do
      {:ok, connection} ->
        try do
          operation.(connection)
        after
          Exqlite.Sqlite3.close(connection)
        end

      {:error, reason} ->
        {:error, "could not open #{database}: #{inspect(reason)}"}
    end
  end

  defp ensure_directory(path) do
    case File.mkdir_p(path) do
      :ok -> :ok
      {:error, reason} -> {:error, "could not create #{path}: #{inspect(reason)}"}
    end
  end

  defp default_state_dir do
    case System.get_env("PRETZEL_STATE_DIR") do
      nil -> :filename.basedir(:user_data, "pretzel") |> List.to_string()
      configured -> configured
    end
  end

  defp environment do
    {_family, os} = :os.type()

    %{
      "os" => Atom.to_string(os),
      "architecture" => List.to_string(:erlang.system_info(:system_architecture)),
      "elixir" => System.version(),
      "erlang" => List.to_string(:erlang.system_info(:system_version)),
      "erts" => List.to_string(:erlang.system_info(:version)),
      "otp" => List.to_string(:erlang.system_info(:otp_release)),
      "burrito" => application_version(:burrito),
      "elui" => application_version(:elui),
      "exqlite" => application_version(:exqlite),
      "muontrap" => application_version(:muontrap)
    }
  end

  defp artifact do
    executable = Burrito.Util.Args.get_bin_path()

    %{
      "packaged" => executable != :not_in_burrito,
      "executable" => encode_executable(executable),
      "code_root" => List.to_string(:code.root_dir()),
      "target" => System.get_env("BURRITO_TARGET")
    }
  end

  defp encode_executable(:not_in_burrito), do: nil
  defp encode_executable(path), do: path

  defp application_version(application) do
    _loaded = Application.load(application)

    case Application.spec(application, :vsn) do
      nil -> nil
      vsn -> List.to_string(vsn)
    end
  end

  defp encode_check(%{component: component, check: name, result: result}) do
    %{
      "component" => encode_atom(component),
      "check" => encode_atom(name),
      "result" => encode_result(result)
    }
  end

  defp encode_result(:ok), do: "ok"
  defp encode_result({:error, reason}) when is_binary(reason), do: reason
  defp encode_result({:error, reason}), do: inspect(reason)

  defp encode_atom(nil), do: nil
  defp encode_atom(atom), do: Atom.to_string(atom)
end
