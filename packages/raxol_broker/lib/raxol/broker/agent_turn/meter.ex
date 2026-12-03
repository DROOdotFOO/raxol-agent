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
    Agent.start_link(fn -> {rates, @empty} end, Keyword.take(opts, [:name]))
  end

  @doc false
  def record(nil, _info), do: :ok

  def record(server, info) do
    usage = Map.get(info, :usage)
    input = count(usage, @input)
    output = count(usage, @output)
    model = Map.get(info, :model)

    Agent.update(server, fn {rates, totals} ->
      cost = price(Map.get(rates, model), input, output)

      {rates,
       %{
         calls: totals.calls + 1,
         input_tokens: add(totals.input_tokens, input),
         output_tokens: add(totals.output_tokens, output),
         cost_usd: add(totals.cost_usd, cost)
       }}
    end)
  catch
    :exit, _reason -> :ok
  end

  @doc "Read model call count, token totals and estimated USD."
  def snapshot(server), do: Agent.get(server, fn {_rates, totals} -> totals end)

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
