defmodule Raxol.Broker.Halt do
  @moduledoc """
  Stopping the broker short of a restart.

  ## Kill switch

  `kill/1`, in this order:

    1. disarms and durably blocks arming until a complete kill;
    2. stops every strategy runner (the strategies stay added);
    3. lists the account's open agent-initiated equity orders and pending
       trade approvals and cancels or declines each through the executor
       (`Raxol.Broker.Executor.halt_orders/2`), all at once, each call
       bounded by `:bound` milliseconds, so every cancel and decline is a
       journaled group;
    4. rescans after pending approvals may have moved into orders, then
       journals the listings and cleanup outcomes in a `halt` record.

  A cancel that times out is journaled `unknown`. A fresh operator sweep
  can retry unconfirmed cancels that still appear open.
  Exposed as `mix raxol.broker.kill` and the dashboard's `K` key.

  ## Pause

  `pause/2` is the drawdown breaker's: it disarms, journals a `halt` record
  naming the reason, and pauses every strategy runner (`{:pause, reason}`,
  sent, never called, so a runner blocked on the executor cannot deadlock
  it). Only a fresh `mix raxol.broker.arm` resumes them.

  ## Options

  `:journal` (default `Raxol.Broker.Journal`), `:strategies` (the strategy
  supervisor, default `Raxol.Broker.Strategy.Supervisor`); for `kill/1`
  also `:executor` (default `Raxol.Broker.Executor`), `:bound` (default
  10_000) and `:trigger` (who pulled it, default `"cli"`); for `pause/2`
  `:detail` (a map journaled with the reason).
  """

  alias Raxol.Broker.{Executor, Journal, Mode}
  alias Raxol.Broker.Strategy

  @default_bound 10_000

  @type result :: %{kind: :cancel | :decline, id: String.t(), outcome: String.t()}

  @doc """
  Pull the kill switch (see the moduledoc). `{:ok, summary}` with
  `:disarmed` (`:ok` or the journal's refusal), `:orders` and `:approvals`
  (each `{:ok, ids}` or `{:error, reason}`), `:results`, and `:complete`.
  If the final summary could not be persisted, returns `{:error, summary}`
  with `:journal_error` and an incomplete result.
  """
  @spec kill(keyword()) :: {:ok, map()} | {:error, map()}
  def kill(opts \\ []) do
    journal = Keyword.get(opts, :journal, Journal)
    trigger = Keyword.get(opts, :trigger, "cli")
    bound = Keyword.get(opts, :bound, @default_bound)

    id = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    disarmed = journal_call(fn -> Mode.begin_halt(id, trigger, journal) end)
    stopped = stop_strategies(opts)
    executor = Keyword.get(opts, :executor, Executor)
    summary = summary(disarmed, halt_orders(executor, journal, bound))
    summary = Map.put(summary, :strategies, stopped)
    summary = Map.put(summary, :complete, complete?(summary))

    fields = %{
      "reason" => "kill",
      "trigger" => trigger,
      "halt_id" => id,
      "complete" => summary.complete,
      "disarmed" => listing_record(summary.disarmed),
      "strategies" => listing_record(stopped),
      "orders" => listing_record(summary.orders),
      "approvals" => listing_record(summary.approvals),
      "results" =>
        Enum.map(summary.results, &Map.new(&1, fn {k, v} -> {Atom.to_string(k), v} end))
    }

    case journal_call(fn -> Journal.record_halt(fields, journal) end) do
      :ok ->
        {:ok, summary}

      {:error, reason} ->
        {:error, %{summary | complete: false} |> Map.put(:journal_error, reason)}
    end
  end

  defp stop_strategies(opts) do
    Strategy.Supervisor.stop_all(supervisor: strategies(opts))
  catch
    :exit, _reason -> {:error, :strategy_supervisor_down}
  end

  defp journal_call(fun) do
    fun.()
  catch
    :exit, _reason -> {:error, :journal_down}
  end

  defp halt_orders(executor, journal, bound) do
    case GenServer.whereis(executor) do
      nil ->
        {:error, :executor_down}

      pid ->
        if Journal.claimed_by?(journal, pid),
          do: Executor.halt_orders(pid, bound),
          else: {:error, :executor_journal_mismatch}
    end
  catch
    :exit, _reason -> {:error, :executor_down}
  end

  defp complete?(%{
         disarmed: :ok,
         strategies: :ok,
         orders: {:ok, _},
         approvals: {:ok, _},
         results: results
       }),
       do: Enum.all?(results, &(&1.outcome == "placed"))

  defp complete?(_summary), do: false

  defp listing_record(:ok), do: %{"status" => "ok"}
  defp listing_record({:ok, ids}), do: %{"status" => "ok", "ids" => ids}

  defp listing_record({:error, {:incomplete, ids, reasons}}),
    do: %{"status" => "incomplete", "ids" => ids, "errors" => inspect(reasons, structs: false)}

  defp listing_record({:error, reason}),
    do: %{"status" => "error", "error" => inspect(reason, structs: false)}

  defp summary(disarmed, {:ok, %{orders: orders, approvals: approvals, results: results}}) do
    %{
      disarmed: disarmed,
      orders: orders,
      approvals: approvals,
      results: Enum.map(results, &result/1)
    }
  end

  defp summary(disarmed, {:error, reason}),
    do: %{disarmed: disarmed, orders: {:error, reason}, approvals: {:error, reason}, results: []}

  defp result(%{kind: kind, id: id, outcome: outcome}),
    do: %{kind: kind, id: id, outcome: outcome_text(outcome)}

  defp outcome_text({:ok, status, %{"error" => error}}) when is_binary(error),
    do: "#{status} #{error}"

  defp outcome_text({:ok, status, _response}), do: Atom.to_string(status)
  defp outcome_text({:error, reason}), do: "error " <> inspect(reason, structs: false)
  defp outcome_text(:previously_confirmed), do: "previously confirmed; still listed open"
  defp outcome_text(reason), do: "error " <> inspect(reason, structs: false)

  @doc "Disarm, journal a `halt` record and pause every runner for `reason`."
  @spec pause(atom(), keyword()) :: :ok
  def pause(reason, opts \\ []) when is_atom(reason) do
    journal = Keyword.get(opts, :journal, Journal)
    name = Atom.to_string(reason)

    _ = Mode.disarm(name, journal: journal, by: "broker")
    fields = %{"reason" => name, "detail" => Keyword.get(opts, :detail, %{})}
    _ = Journal.record_halt(fields, journal)
    Strategy.Supervisor.pause_all(reason, supervisor: strategies(opts))
  end

  defp strategies(opts), do: Keyword.get(opts, :strategies, Strategy.Supervisor)
end
