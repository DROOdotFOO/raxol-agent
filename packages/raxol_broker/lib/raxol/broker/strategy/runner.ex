defmodule Raxol.Broker.Strategy.Runner do
  @moduledoc """
  Runs one strategy spec (see `Raxol.Broker.Strategy`): subscribes to the
  feed for the strategy's symbols, passes each feed message to its
  `update/2`, and sends every intent it emits through the executor.

  Each intent is journaled with `Raxol.Broker.Journal.emit/3` before the
  executor sees it, and marked with `Raxol.Broker.Journal.dispatched/3` once
  the executor answers. On start the runner re-sends pending intents only
  within the current New York day and `:max_age_ms` of their journal emit
  timestamp. Older, future-dated or unreadable timestamps are journaled as
  dispatched with outcome `"expired"` without reaching the executor.
  Recovery keeps the same intent id, so the executor's idempotency check
  answers `{:ok, :duplicate}` for one that already reached `placing`.

  An executor that is not ready (`{:error, :port_not_ready}`) or not running
  leaves the intent pending; the runner retries pending intents after
  `:retry_ms` (default 5_000). An intent the journal could not record is
  never sent.

  The context sent with each intent carries the last quote price of every
  symbol the runner has seen.

  ## Pauses

  The pauses in force are the journal's (`Raxol.Broker.Journal.pauses/1`):
  the runner reads them when it starts and before every retry, and is also
  told of a pause or resume at once (`{:pause, reason}`, `{:resume,
  reason}`). A runner restarted, or a strategy added, during a pause starts
  paused. A paused runner ignores feed messages and sends no pending intent;
  when the last pause ends it sends them. A journal whose pauses cannot be
  read pauses the runner too (`:pauses_unreadable`) until a retry reads
  them.

  The runner registers itself in the strategy supervisor's registry under
  its strategy id, with `%{id, strategy, params, symbols, status, paused}`
  as the value, so it is found without being called. It subscribes to the
  feed with a cast, so a feed busy polling never delays its start.

  ## Options

  From the strategy supervisor: `:registry`, `:journal`, `:executor`,
  `:feed` (nil: no subscription), `:retry_ms`, `:max_age_ms` (positive
  milliseconds, default 300_000), and `:clock` (zero-arity UTC clock,
  default `DateTime.utc_now/0`). Then the spec map.
  """

  use GenServer

  require Logger

  alias Raxol.Broker.{Executor, Feed, Journal, MarketCalendar, Redact, Strategy}
  alias Raxol.Broker.Policy.Context

  @default_retry_ms 5_000
  @default_max_age_ms 300_000

  # The strategy supervisor prepends its config to the start arguments.
  @spec child_spec(Strategy.spec()) :: Supervisor.child_spec()
  def child_spec(%{"id" => id} = spec) do
    %{id: {__MODULE__, id}, start: {__MODULE__, :start_link, [spec]}}
  end

  @spec start_link(keyword(), Strategy.spec()) :: GenServer.on_start()
  def start_link(config, %{"id" => id} = spec) do
    case Strategy.start(spec) do
      {:ok, module, model} ->
        info = %{
          id: id,
          strategy: spec["strategy"],
          params: spec["params"],
          symbols: module.symbols(model),
          status: :running,
          paused: []
        }

        name = {:via, Registry, {Keyword.fetch!(config, :registry), id, info}}
        GenServer.start_link(__MODULE__, {config, spec, module, model}, name: name)

      {:error, reason} ->
        {:error, {:invalid_strategy, reason}}
    end
  end

  @impl GenServer
  def init({config, %{"id" => id} = spec, module, model}) do
    max_age_ms = Keyword.get(config, :max_age_ms, @default_max_age_ms)
    clock = Keyword.get(config, :clock, &DateTime.utc_now/0)

    with :ok <- validate_max_age(max_age_ms),
         :ok <- validate_clock(clock) do
      init_state(config, spec, id, module, model, max_age_ms, clock)
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp validate_max_age(value) when is_integer(value) and value > 0, do: :ok
  defp validate_max_age(value), do: {:error, {:invalid_max_age_ms, value}}

  defp validate_clock(clock) when is_function(clock, 0), do: :ok
  defp validate_clock(clock), do: {:error, {:invalid_clock, clock}}

  defp init_state(config, spec, id, module, model, max_age_ms, clock) do
    state = %{
      id: id,
      spec: spec,
      module: module,
      model: model,
      journal: Keyword.get(config, :journal, Journal),
      executor: Keyword.get(config, :executor, Executor),
      registry: Keyword.fetch!(config, :registry),
      retry_ms: Keyword.get(config, :retry_ms, @default_retry_ms),
      max_age_ms: max_age_ms,
      clock: clock,
      quotes: %{},
      paused: [],
      retry: nil
    }

    if feed = Keyword.get(config, :feed), do: Feed.subscribe(feed, module.symbols(model))
    {:ok, state, {:continue, :recover}}
  end

  @impl GenServer
  def handle_continue(:recover, state),
    do: {:noreply, state |> refresh_pauses() |> send_unless_paused()}

  # A paused runner ignores feed messages: its strategy sees no quote and
  # emits nothing until every reason it was paused for is resumed.
  @impl GenServer
  def handle_info({:quote, _symbol, _quote}, %{paused: [_ | _]} = state),
    do: {:noreply, state}

  def handle_info({:quote, symbol, %{last: price}} = message, state) do
    {model, intents} = state.module.update(message, state.model)
    state = %{state | model: model, quotes: Map.put(state.quotes, symbol, price)}
    {:noreply, Enum.reduce(intents, state, &emit/2)}
  end

  def handle_info({:pause, reason}, state),
    do: {:noreply, paused(state, Enum.sort(Enum.uniq([reason | state.paused])))}

  def handle_info({:resume, reason}, state),
    do: {:noreply, state |> paused(List.delete(state.paused, reason)) |> send_unless_paused()}

  def handle_info(:retry, state),
    do: {:noreply, %{state | retry: nil} |> refresh_pauses() |> send_unless_paused()}

  def handle_info(_message, state), do: {:noreply, state}

  # Adds the journal's pauses to the ones the runner was told of; only a
  # `{:resume, reason}` ends one. A successful read clears
  # `:pauses_unreadable`.
  defp refresh_pauses(state) do
    case Journal.pauses(state.journal) do
      {:ok, reasons} ->
        paused(state, Enum.uniq(reasons ++ List.delete(state.paused, :pauses_unreadable)))

      {:error, reason} ->
        Logger.warning(
          "[Broker.Strategy] #{state.id}: pauses unreadable, pausing: " <>
            inspect(reason, structs: false)
        )

        state |> paused(Enum.uniq([:pauses_unreadable | state.paused])) |> retry_later()
    end
  end

  defp send_unless_paused(%{paused: []} = state), do: send_pending(state)
  defp send_unless_paused(state), do: state

  # The registry value carries the pause, so it is read without a call.
  defp paused(state, reasons) do
    reasons = Enum.sort(reasons)
    status = if reasons == [], do: :running, else: :paused
    _ = Registry.update_value(state.registry, state.id, &%{&1 | status: status, paused: reasons})
    %{state | paused: reasons}
  end

  defp emit(intent, state) do
    case Journal.emit(intent, state.id, state.journal) do
      :ok ->
        send_pending(state)

      {:error, reason} ->
        Logger.error(
          "[Broker.Strategy] #{state.id}: intent not journaled, not sent: " <>
            inspect(Redact.collapse(reason), structs: false)
        )

        state
    end
  end

  defp send_pending(state) do
    case Journal.pending_emissions(state.id, state.journal) do
      {:ok, emissions} ->
        Enum.reduce(emissions, state, &dispatch_emission/2)

      {:error, reason} ->
        Logger.warning(
          "[Broker.Strategy] #{state.id}: pending intents unreadable: " <>
            inspect(Redact.collapse(reason), structs: false)
        )

        retry_later(state)
    end
  end

  defp dispatch_emission(%{intent: intent, at: at}, state) do
    case now(state.clock) do
      {:ok, now} ->
        if fresh?(at, now, MarketCalendar.day_start(now), state.max_age_ms),
          do: dispatch(intent, state),
          else: expire(intent, state)

      {:error, reason} ->
        Logger.warning("[Broker.Strategy] #{state.id}: clock unreadable: #{inspect(reason)}")
        retry_later(state)
    end
  end

  defp now(clock) do
    case clock.() do
      %DateTime{utc_offset: 0, std_offset: 0} = now -> {:ok, now}
      other -> {:error, {:invalid_clock, other}}
    end
  rescue
    error -> {:error, {:clock_exception, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:clock_exit, reason}}
  end

  defp fresh?(at, now, day_start, max_age_ms) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, emitted_at, _offset} ->
        DateTime.compare(emitted_at, day_start) != :lt and
          DateTime.compare(emitted_at, now) != :gt and
          DateTime.diff(now, emitted_at, :microsecond) <= max_age_ms * 1_000

      {:error, _reason} ->
        false
    end
  end

  defp fresh?(_at, _now, _day_start, _max_age_ms), do: false

  defp expire(intent, state) do
    case Journal.dispatched(intent.id, "expired", state.journal) do
      :ok ->
        state

      {:error, reason} ->
        Logger.warning(
          "[Broker.Strategy] #{state.id}: expiry of #{intent.id} not journaled: " <>
            inspect(reason, structs: false)
        )

        retry_later(state)
    end
  end

  defp dispatch(intent, state) do
    context = %Context{quotes: state.quotes}

    case outcome(run(state.executor, intent, context)) do
      :retry ->
        retry_later(state)

      outcome ->
        with {:error, reason} <- Journal.dispatched(intent.id, outcome, state.journal) do
          Logger.warning(
            "[Broker.Strategy] #{state.id}: dispatch of #{intent.id} not journaled: " <>
              inspect(Redact.collapse(reason), structs: false)
          )
        end

        state
    end
  end

  defp run(executor, intent, context) do
    Executor.run(executor, intent, context)
  catch
    :exit, reason -> {:error, {:executor_down, reason}}
  end

  defp outcome({:ok, :duplicate}), do: "duplicate"
  defp outcome({:ok, %{status: status}}), do: Atom.to_string(status)
  defp outcome({:error, :not_armed}), do: "not_armed"
  defp outcome({:ask, _group_id, _prompts}), do: "ask"
  defp outcome({:deny, _group_id, _reason}), do: "deny"
  defp outcome({:error, :port_not_ready}), do: :retry
  defp outcome({:error, {:executor_down, _reason}}), do: :retry
  defp outcome({:error, {:context, _reason}}), do: :retry
  defp outcome({:error, _reason}), do: "error"

  defp retry_later(%{retry: nil} = state),
    do: %{state | retry: Process.send_after(self(), :retry, state.retry_ms)}

  defp retry_later(state), do: state
end
