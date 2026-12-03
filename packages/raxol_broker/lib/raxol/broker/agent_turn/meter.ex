defmodule Raxol.Broker.AgentTurn.Meter do
  @moduledoc """
  In-memory model usage for hosted Broker turns. Run one meter per dashboard
  scope. Optional `:rates` maps billed model names to Agent benchmark
  profiles with USD per million input and output tokens. Missing usage
  and missing rates propagate as unknown.
  """

  use Agent

  import Raxol.Agent.BenchmarkProfile, only: [is_count: 1]

  alias Raxol.Agent.BenchmarkProfile

  @input [:input_tokens, :prompt_tokens]
  @output [:output_tokens, :completion_tokens]
  @empty %{calls: 0, input_tokens: 0, output_tokens: 0, cost_usd: 0.0}

  @doc "Start a meter with optional `:name` and `:rates`."
  def start_link(opts \\ []) do
    rates = Keyword.get(opts, :rates, %{})
    Agent.start_link(fn -> {rates, @empty, %{}} end, Keyword.take(opts, [:name]))
  end

  @doc false
  def open(server, turn),
    do: update(server, fn {r, t, active} -> {r, t, Map.put(active, turn, false)} end)

  @doc false
  def observe(server, turn, :started) do
    update(server, fn {rates, totals, active} ->
      {rates, totals, Map.replace(active, turn, true)}
    end)
  end

  def observe(server, turn, {:finished, info}) do
    update(server, fn {rates, totals, active} ->
      if active[turn] do
        {rates, accumulate(totals, rates, info), Map.replace!(active, turn, false)}
      else
        {rates, totals, active}
      end
    end)
  end

  @doc false
  def close(server, turn) do
    update(server, fn {rates, totals, active} ->
      {pending, active} = Map.pop(active, turn)
      totals = if pending, do: accumulate(totals, rates, %{}), else: totals
      {rates, totals, active}
    end)
  end

  @doc false
  def record(server, info) do
    update(server, fn {rates, totals, active} ->
      {rates, accumulate(totals, rates, info), active}
    end)
  end

  defp update(nil, _fun), do: :ok

  defp update(server, fun) do
    Agent.update(server, fun)
  catch
    :exit, _reason -> :ok
  end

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
  def snapshot(server), do: Agent.get(server, fn {_rates, totals, _active} -> totals end)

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
