defmodule Raxol.CLI.Run do
  @moduledoc """
  `raxol run <script.exs> [args...]`: evaluate one Elixir script inside the
  binary, the way `mix run --no-start <script>` does in a project.

    * Everything after the script path is the script's `System.argv/0`, and
      `__ENV__.file` is the script's absolute path. A `--` before the path
      ends the options, for a path that starts with `-`.
    * Nothing is started for the script beyond kernel, stdlib, elixir,
      compiler and logger (`Raxol.CLI.Application`); it starts what it needs
      with `Application.ensure_all_started/1`. Every application in the
      release is loaded, and its modules load on first use.
    * The script runs in a process of its own that does not trap exits, as
      under `elixir`: a linked process that crashes takes it down.
    * stdout and stdin are the script's. Logs go to stderr.
    * Burrito's launcher forwards no signal, so a client that kills only the
      launcher would leave this VM running. `Raxol.Agent.ClientProtocol.ParentWatch`
      stops the VM (`System.stop/1`, status 0) once its parent changes.

  Exit codes: the script's own when it halts; 0 when it finishes; 1, with the
  error on stderr, when the script cannot be read, does not compile, raises,
  throws or exits abnormally, or a linked process takes it down; 64 for a
  usage error. An `exit({:shutdown, n})` ends with `n`, and `exit(:normal)`,
  `exit(:shutdown)` or `exit({:shutdown, term})` with 0, as under `elixir`.
  """

  alias Raxol.Agent.ClientProtocol.ParentWatch

  require Logger

  @help_flags ~w(-h --help)

  @doc """
  Run the script named by `argv`. Returns the exit code.

  `opts[:parent_watch]` is passed to `ParentWatch.start_link/1` (a test sets
  `:ppid_fun` and `:stop`).
  """
  @spec run([String.t()], keyword()) :: non_neg_integer()
  def run(argv, opts \\ [])
  def run([flag | _], _opts) when flag in @help_flags, do: usage()
  def run([], _opts), do: usage_error("no script given")
  def run(["--"], _opts), do: usage_error("no script given")
  def run(["--", path | args], opts), do: run_script(Path.expand(path), args, opts)
  def run(["-" <> _ = flag | _], _opts), do: usage_error("unknown option #{flag}")
  def run([path | args], opts), do: run_script(Path.expand(path), args, opts)

  defp run_script(file, args, opts) do
    case File.read(file) do
      {:ok, _} ->
        watch_parent(Keyword.get(opts, :parent_watch, []))
        System.argv(args)
        eval(file)

      {:error, reason} ->
        IO.puts(:stderr, "raxol run: cannot read #{file}: #{:file.format_error(reason)}")
        1
    end
  end

  # `raxol acp` starts the same watch (`Raxol.Agent.ClientProtocol.Serve`).
  # Linked to the caller, so it ends with the run; `:ignore` when the parent
  # cannot be read.
  defp watch_parent(opts) do
    case ParentWatch.start_link(opts) do
      {:ok, _pid} -> :ok
      :ignore -> :ok
      {:error, {:already_started, _pid}} -> :ok
      # A watchdog must not stop the command: carry on without it.
      {:error, reason} -> Logger.debug("raxol run: no parent watch: #{inspect(reason)}")
    end
  end

  # The caller is `raxol_cli`'s application master, which traps exits. The
  # script gets a process that does not, so a linked crash stops it, and the
  # caller learns how it ended: a message for an ordinary end, `:DOWN` for an
  # exit signal from a linked process (the shape of `Kernel.CLI`).
  defp eval(file) do
    parent = self()
    {pid, ref} = spawn_monitor(fn -> send(parent, {self(), require_script(file)}) end)

    receive do
      {^pid, status} ->
        Process.demonitor(ref, [:flush])
        status

      {:DOWN, ^ref, :process, ^pid, reason} ->
        IO.puts(:stderr, Exception.format({:EXIT, pid}, reason, []))
        1
    end
  end

  defp require_script(file) do
    Code.require_file(file)
    0
  catch
    :exit, {:shutdown, status} when is_integer(status) and status >= 0 ->
      status

    :exit, reason
    when reason in [:normal, :shutdown] or
           (is_tuple(reason) and tuple_size(reason) == 2 and elem(reason, 0) == :shutdown) ->
      0

    kind, reason ->
      IO.write(:stderr, Exception.format(kind, reason, __STACKTRACE__))
      1
  end

  defp usage do
    IO.puts("""
    Usage: raxol run [--] <script.exs> [args...]

    Evaluates one Elixir script inside the binary, like `mix run --no-start`.
    Nothing is started for it: the script starts what it needs with
    Application.ensure_all_started/1. Arguments after the script path are its
    System.argv/0, and stdin and stdout are its own.

    The script runs with your permissions: it can read, write and run
    anything you can.

    Exit status: the script's own if it halts, 0 when it finishes, 1 when it
    cannot be read, does not compile or raises, or a linked process crashes.
    """)

    0
  end

  defp usage_error(reason) do
    IO.puts(:stderr, "raxol run: #{reason}; usage: raxol run [--] <script.exs> [args...]")
    64
  end
end
