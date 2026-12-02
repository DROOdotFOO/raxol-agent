defmodule Mix.Tasks.Raxol.Broker.Kill do
  @moduledoc """
  Pulls the kill switch (`Raxol.Broker.Halt.kill/1`): disarms, stops every
  strategy, cancels every open agent-initiated equity order and declines
  every pending trade approval through the executor, and journals it.

      mix raxol.broker.kill [--bound MS] [--journal PATH]

  From another shell, submits an owner-only halt file to the running broker.
  Submission is not proof of cancellation; check the halt journal and app.
  Cross-shell requests use the broker's default 10 s per-call bound;
  `--bound` overrides calls only inside the broker's VM.
  In `iex`, call `Mix.Task.rerun("raxol.broker.kill")`: `Mix.Task.run/2`
  runs a task once per VM, so a second kill through it would do nothing.
  """

  use Mix.Task

  alias Raxol.Broker.{CLI, Executor, Halt, HaltRequest, Journal}

  @shortdoc "Disarms, stops strategies, cancels open orders"
  @switches [bound: :integer, journal: :string]

  @impl Mix.Task
  def run(args) do
    {opts, rest, invalid} = OptionParser.parse(args, strict: @switches)
    if rest != [] or invalid != [], do: Mix.raise("usage: mix raxol.broker.kill [--bound MS]")

    bound = Keyword.get(opts, :bound, 10_000)
    if bound <= 0, do: Mix.raise("--bound must be positive")

    if Process.whereis(Journal) do
      kill(CLI.running_journal!(opts[:journal]), bound)
    else
      kill_from_shell(opts, bound)
    end
  end

  defp kill_from_shell(opts, bound) do
    {:ok, _apps} = Application.ensure_all_started(:raxol_broker)
    journal_opts = if opts[:journal], do: [path: opts[:journal]], else: []

    # Unlinked: a refused writer lock must not exit this CLI before it
    # can submit the halt marker. This temporary server is stopped below.
    case GenServer.start(Journal, Keyword.put(journal_opts, :name, Journal), name: Journal) do
      {:ok, pid} ->
        try do
          kill(Journal, bound)
        after
          GenServer.stop(pid)
        end

      {:error, {:journal_open_failed, {:journal_locked, _holder}}} ->
        submit_halt(journal_opts)

      {:error, reason} ->
        Mix.raise("cannot open the broker journal: #{inspect(reason)}")
    end
  end

  defp submit_halt(journal_opts) do
    case HaltRequest.request(Journal.path(journal_opts)) do
      :ok ->
        CLI.info("halt requested; new orders blocked; running broker polls within 100 ms")
        CLI.info("cancellation is not confirmed; check the halt journal and Robinhood app")

      {:error, reason} ->
        Mix.raise(
          "cannot submit halt request: #{inspect(reason)}; check " <>
            "#{HaltRequest.path(Journal.path(journal_opts))}: expected an empty " <>
            "owner-owned regular file, mode 0600, in a private directory; " <>
            "fix an unsafe marker from the owner's shell; cancellation is unconfirmed"
        )
    end
  end

  defp kill(journal, bound) do
    if pid = Process.whereis(Executor) do
      unless Journal.claimed_by?(journal, pid),
        do: Mix.raise("the running executor does not own the selected journal")
    end

    case Halt.kill(journal: journal, bound: bound) do
      {:ok, summary} ->
        report(summary)

        if summary.complete and is_nil(Journal.halt_incomplete(journal)) do
          clear_marker(journal)
        else
          Mix.raise("halt incomplete; check the journal and Robinhood app")
        end

      {:error, summary} ->
        report(summary)
        Mix.raise("halt result could not be journaled: #{inspect(summary.journal_error)}")
    end
  end

  defp clear_marker(journal) do
    case HaltRequest.clear(Journal.directory(journal)) do
      :ok -> :ok
      {:error, reason} -> Mix.raise("halt completed; marker cleanup failed: #{inspect(reason)}")
    end
  end

  defp report(summary) do
    CLI.info(
      "disarmed: #{inspect(summary.disarmed)}  strategies stopped: #{inspect(summary.strategies)}"
    )

    CLI.info("orders: #{listed(summary.orders)}  approvals: #{listed(summary.approvals)}")
    Enum.each(summary.results, &CLI.info("#{&1.kind} #{&1.id}: #{&1.outcome}"))

    if not summary.complete and summary.disarmed == :ok,
      do: CLI.info("arming remains blocked by the durable halt fence")
  end

  defp listed({:ok, ids}), do: Integer.to_string(length(ids))

  defp listed({:error, {:incomplete, ids, reasons}}),
    do: "#{length(ids)}, INCOMPLETE (#{inspect(reasons)}); check the app for the rest"

  defp listed({:error, reason}), do: "unreadable (#{inspect(reason)})"
end
