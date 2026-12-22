defmodule Raxol.Broker.AgentTurn.Meter do
  @moduledoc """
  In-memory model usage for hosted Broker turns. Run one meter per dashboard
  scope. Optional `:rates` maps billed model names to Agent benchmark
  profiles with USD per million input and output tokens. Missing usage
  and missing rates propagate as unknown.
  """

  use GenServer

  import Raxol.Agent.BenchmarkProfile, only: [is_count: 1]

  alias Raxol.Agent.BenchmarkProfile

  @input [:input_tokens, :prompt_tokens]
  @output [:output_tokens, :completion_tokens]
  @empty %{calls: 0, input_tokens: 0, output_tokens: 0, cost_usd: 0.0}

  @doc "Start a meter with optional `:name` and `:rates`."
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, Keyword.get(opts, :rates, %{}), Keyword.take(opts, [:name]))
  end

  @impl true
  def init(rates), do: {:ok, %{rates: rates, totals: @empty, turns: %{}, monitors: %{}}}

  @doc false
  def open(server, turn), do: update(server, {:open, turn})

  @doc false
  def observe(server, turn, event), do: update(server, {:observe, turn, event})

  @doc false
  def close(server, turn), do: update(server, {:close, turn})

  @doc false
  def record(server, info), do: update(server, {:record, info})

  defp update(nil, _request), do: :ok

  defp update(server, request) do
    GenServer.call(server, request)
  catch
    :exit, _reason -> :ok
  end

  @impl true
  def handle_call({:open, turn}, {owner, _}, state) do
    state =
      if Map.has_key?(state.turns, turn) do
        state
      else
        ref = Process.monitor(owner)

        state
        |> put_in([:turns, turn], %{
          owner_ref: ref,
          worker_ref: nil,
          worker: nil,
          pending: false,
          closing: []
        })
        |> put_in([:monitors, ref], {turn, :owner})
      end

    {:reply, :ok, state}
  end

  def handle_call({:observe, turn, :started}, {worker, _}, state) do
    state =
      case state.turns[turn] do
        %{worker: ^worker} = entry -> put_in(state.turns[turn], %{entry | pending: true})
        %{worker: nil} = entry -> monitor_worker(state, turn, entry, worker)
        _ -> state
      end

    {:reply, :ok, state}
  end

  def handle_call({:observe, turn, {:finished, info}}, {worker, _}, state) do
    state =
      case state.turns[turn] do
        %{worker: ^worker, pending: true} = entry ->
          state |> put_in([:turns, turn], %{entry | pending: false}) |> add_attempt(info)

        _ ->
          state
      end

    {:reply, :ok, state}
  end

  def handle_call({:close, turn}, from, state) do
    case state.turns[turn] do
      %{pending: pending, closing: closing} = entry when pending or closing != [] ->
        # Close comes from the host, so it can arrive ahead of a worker's
        # final receipt. Worker DOWN is ordered after that worker's messages.
        {:noreply, put_in(state.turns[turn], %{entry | closing: [from | entry.closing]})}

      _ ->
        {:reply, :ok, settle(state, turn)}
    end
  end

  def handle_call({:record, info}, _from, state), do: {:reply, :ok, add_attempt(state, info)}
  def handle_call(:snapshot, _from, state), do: {:reply, state.totals, state}

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    state =
      case Map.fetch(state.monitors, ref) do
        {:ok, {turn, :owner}} -> owner_down(state, turn)
        {:ok, {turn, :worker}} -> settle(state, turn)
        :error -> state
      end

    {:noreply, state}
  end

  defp monitor_worker(state, turn, entry, worker) do
    ref = Process.monitor(worker)

    state
    |> put_in([:turns, turn], %{entry | worker: worker, worker_ref: ref, pending: true})
    |> put_in([:monitors, ref], {turn, :worker})
  end

  defp owner_down(state, turn) do
    case state.turns[turn] do
      %{worker: nil} ->
        settle(state, turn)

      %{worker: worker, owner_ref: ref} ->
        # A custom backend can trap its host's exit. Stop it, then settle on
        # worker DOWN so receipts already sent by it are processed in order.
        Process.exit(worker, :kill)
        unmonitor(state, ref)
    end
  end

  defp unmonitor(state, nil), do: state

  defp unmonitor(state, ref) do
    Process.demonitor(ref, [:flush])
    %{state | monitors: Map.delete(state.monitors, ref)}
  end

  defp settle(state, turn) do
    case Map.pop(state.turns, turn) do
      {nil, _turns} ->
        state

      {entry, turns} ->
        state =
          %{state | turns: turns} |> unmonitor(entry.owner_ref) |> unmonitor(entry.worker_ref)

        state = if entry.pending, do: add_attempt(state, %{}), else: state
        Enum.each(entry.closing, &GenServer.reply(&1, :ok))
        state
    end
  end

  defp add_attempt(state, info),
    do: %{state | totals: accumulate(state.totals, state.rates, info)}

  defp accumulate(totals, rates, info) do
    usage = Map.get(info, :usage)
    {input, ordinary_rate?} = input_usage(usage)
    output = count(usage, @output)
    model = Map.get(info, :model)

    cost =
      if ordinary_rate? and is_binary(model) and model != "",
        do: price(Map.get(rates, model), input, output)

    %{
      calls: totals.calls + 1,
      input_tokens: add(totals.input_tokens, input),
      output_tokens: add(totals.output_tokens, output),
      cost_usd: add(totals.cost_usd, cost)
    }
  end

  # OpenAI-style prompt totals are inclusive. Anthropic reports the cache
  # counters alongside (and outside) its ordinary input token count.
  defp input_usage(usage) do
    cached = cache_count(usage, :cache_read_input_tokens)
    created = cache_count(usage, :cache_creation_input_tokens)
    ordinary_rate? = cached == 0 and created == 0 and not nested_cache?(usage)

    case count(usage, [:prompt_tokens]) do
      nil -> {count(usage, @input) |> add(cached) |> add(created), ordinary_rate?}
      inclusive -> {inclusive, ordinary_rate?}
    end
  end

  defp nested_cache?(usage) when is_map(usage) do
    Enum.any?([:prompt_tokens_details, :input_tokens_details], fn key ->
      details = Map.get(usage, key, Map.get(usage, Atom.to_string(key)))
      count(details, [:cached_tokens]) not in [nil, 0]
    end)
  end

  defp nested_cache?(_usage), do: false

  defp cache_count(usage, key) when is_map(usage) do
    if Map.has_key?(usage, key) or Map.has_key?(usage, Atom.to_string(key)),
      do: count(usage, [key]),
      else: 0
  end

  defp cache_count(_usage, _key), do: 0

  @doc "Read model call count, token totals and estimated USD."
  def snapshot(server), do: GenServer.call(server, :snapshot)

  @doc false
  def lines(nil), do: []

  def lines(:unavailable),
    do: ["", "model usage: unavailable", "deterministic policy: $0.00 model cost"]

  def lines(totals) do
    [
      "",
      "model usage: #{totals.calls} calls, #{display(totals.input_tokens)} input tokens, " <>
        "#{display(totals.output_tokens)} output tokens, estimated USD #{display(totals.cost_usd)}",
      "deterministic policy: $0.00 model cost"
    ]
  end

  defp count(usage, keys) when is_map(usage) do
    Enum.find_value(keys, fn key ->
      case Map.get(usage, key, Map.get(usage, Atom.to_string(key))) do
        value when is_count(value) -> value
        _unknown -> nil
      end
    end)
  end

  defp count(_usage, _keys), do: nil

  defp price(
         %BenchmarkProfile{cost_per_mtok_in: in_rate, cost_per_mtok_out: out_rate} = profile,
         input,
         output
       )
       when is_number(in_rate) and in_rate >= 0 and is_number(out_rate) and out_rate >= 0 and
              is_integer(input) and is_integer(output),
       do: BenchmarkProfile.cost_usd(profile, %{input_tokens: input, output_tokens: output})

  defp price(_profile, _input, _output), do: nil

  defp add(left, right) when is_number(left) and is_number(right), do: left + right
  defp add(_left, _right), do: nil

  defp display(nil), do: "unknown"
  defp display(value) when is_float(value), do: :erlang.float_to_binary(value, [:short])
  defp display(value), do: Integer.to_string(value)
end
