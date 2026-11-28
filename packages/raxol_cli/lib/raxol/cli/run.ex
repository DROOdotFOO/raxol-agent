defmodule Raxol.CLI.Run do
  @moduledoc """
  `raxol run <script.exs> [args...]`: evaluate one Elixir script inside the
  binary, the way `mix run --no-start <script>` does in a project.

    * Everything after the script path is the script's `System.argv/0`, and
      `__ENV__.file` is the script's absolute path.
    * Nothing is started for the script beyond kernel, stdlib, elixir,
      compiler and logger (`Raxol.CLI.Application`); it starts what it needs
      with `Application.ensure_all_started/1`. Every module in the release is
      loaded.
    * stdout and stdin are the script's. Logs go to stderr.

  Exit codes: the script's own when it halts; 0 when it finishes; 1, with the
  error on stderr, when the script cannot be read, does not compile, raises,
  throws or exits abnormally; 64 for a usage error. An `exit({:shutdown, n})`
  ends with `n`, and `exit(:normal)` or `exit(:shutdown)` with 0, as under
  `elixir`.
  """

  @help_flags ~w(-h --help)

  @doc "Run the script named by `argv`. Returns the exit code."
  @spec run([String.t()]) :: non_neg_integer()
  def run([flag | _]) when flag in @help_flags, do: usage()
  def run([]), do: usage_error("no script given")
  def run(["-" <> _ = flag | _]), do: usage_error("unknown option #{flag}")
  def run([path | args]), do: run_script(Path.expand(path), args)

  defp run_script(file, args) do
    case File.read(file) do
      {:ok, _} ->
        System.argv(args)
        eval(file)

      {:error, reason} ->
        IO.puts(:stderr, "raxol run: cannot read #{file}: #{:file.format_error(reason)}")
        1
    end
  end

  defp eval(file) do
    Code.require_file(file)
    0
  catch
    :exit, reason when reason in [:normal, :shutdown] ->
      0

    :exit, {:shutdown, status} when is_integer(status) and status >= 0 ->
      status

    kind, reason ->
      IO.puts(:stderr, Exception.format(kind, reason, __STACKTRACE__))
      1
  end

  defp usage do
    IO.puts("""
    Usage: raxol run <script.exs> [args...]

    Evaluates one Elixir script inside the binary, like `mix run --no-start`.
    Nothing is started for it: the script starts what it needs with
    Application.ensure_all_started/1. Arguments after the script path are its
    System.argv/0, and stdin and stdout are its own.

    The script runs with your permissions: it can read, write and run
    anything you can.

    Exit status: the script's own if it halts, 0 when it finishes, 1 when it
    cannot be read, does not compile or raises.
    """)

    0
  end

  defp usage_error(reason) do
    IO.puts(:stderr, "raxol run: #{reason}; usage: raxol run <script.exs> [args...]")
    64
  end
end
