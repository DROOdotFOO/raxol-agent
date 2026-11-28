defmodule Raxol.CLI.Application do
  @moduledoc """
  Release entrypoint for the `raxol` command.

  Started as the OTP `mod:` callback outside `:test`. The release boot starts
  only kernel, stdlib, elixir, compiler, logger and this application; every
  other application in the release is loaded, not started (`mix.exs`). Before
  any command but `raxol run`, this starts the command applications
  (`:command_apps` in `mix.exs`: main raxol, raxol_agent, the ACP package, the
  HTTP stack), so those commands see the same running system as before.
  raxol_payments is shipped and loaded, and no command starts it. `raxol run`
  starts nothing: its script starts what it needs, as under
  `mix run --no-start`.

  The command runs here, synchronously, and the VM halts with its exit code.
  """

  use Application

  @impl true
  def start(_type, _args) do
    # Run the command synchronously here and halt. This deliberately blocks the
    # release boot: Burrito's launcher appends `-s elixir start_cli`, which runs
    # AFTER boot completes and would treat our argv as script filenames
    # ("No file named <arg>"). Blocking boot until we halt means it never runs.
    argv = argv()
    System.halt(run(argv))

    # Unreachable (System.halt does not return); start/2 must still return a spec.
    {:ok, self()}
  end

  defp run(argv) do
    case start_command_apps(argv) do
      :ok -> Raxol.CLI.main(argv)
      {:error, reason} -> refuse_start(reason)
    end
  end

  @doc false
  # Public so a test can pin which argv starts the command applications.
  @spec command_apps(argv :: [String.t()]) :: [atom()]
  def command_apps(["run" | _]), do: []
  def command_apps(_argv), do: Application.fetch_env!(:raxol_cli, :command_apps)

  # :permanent, as the boot started them before: one stopping stops the VM.
  defp start_command_apps(argv) do
    case Application.ensure_all_started(command_apps(argv), :permanent) do
      {:ok, _started} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp refuse_start(reason) do
    IO.puts(:stderr, "raxol: could not start #{inspect(reason)}")
    1
  end

  # The npm launcher invokes the binary as `--no-halt -- <subcommand>`; Elixir's
  # boot CLI puts everything after `--` into System.argv, so read that first. Fall
  # back to the plain BEAM args (raw binary / `mix run`), stripping any leading
  # `--no-halt`/`--` a caller added.
  defp argv do
    case System.argv() do
      [] -> strip_prefix(plain_argv())
      argv -> strip_prefix(argv)
    end
  end

  defp plain_argv do
    if function_exported?(Burrito.Util.Args, :argv, 0) do
      Burrito.Util.Args.argv()
    else
      Enum.map(:init.get_plain_arguments(), &List.to_string/1)
    end
  end

  defp strip_prefix(["--no-halt" | rest]), do: strip_prefix(rest)
  defp strip_prefix(["--" | rest]), do: rest
  defp strip_prefix(other), do: other
end
