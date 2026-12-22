defmodule Raxol.Broker.AgentTurn.Reads do
  @moduledoc false

  alias Raxol.Agent.Action.Dynamic
  alias Raxol.Broker.AgentTurn.Provenance
  alias Raxol.Broker.{Feed, Intent, Response, Tools}
  alias Raxol.Broker.MCP.Client
  alias Raxol.Broker.Tools.Catalog

  def actions(client, %{"scope" => scope, "names" => live}) do
    available = MapSet.new(live)

    for %{"name" => tool} = captured <- Catalog.recorded_tools(),
        tool in Provenance.tools(),
        Catalog.classify(tool) == :read,
        MapSet.member?(available, tool) do
      %Dynamic{
        name: tool,
        description: captured["description"],
        input_schema: Catalog.schema(tool),
        invoke: fn params, %{broker_turn: turn} -> read(client, scope, turn, tool, params) end
      }
    end
  end

  defp read(client, scope, turn, tool, params) do
    args = Map.new(params, fn {key, value} -> {to_string(key), value} end)

    with :ok <- Tools.validate(tool, args),
         {:ok, body} <- client |> Client.hosted_read(tool, args, scope) |> Response.body(),
         {:ok, output} <- payload(tool, args, body) do
      source = Provenance.record(turn, tool)
      {:ok, %{source: source, untrusted: Provenance.external?(tool), data: output}}
    else
      {:error, _reason} -> {:error, :broker_read_failed}
    end
  catch
    :exit, _reason -> {:error, :broker_read_failed}
  end

  # Only validated, requested tickers and typed prices reach the model on
  # this path. Extra quote fields cannot carry text into a clean turn.
  defp payload("get_equity_quotes", %{"symbols" => symbols}, body) when is_list(symbols) do
    requested = MapSet.new(symbols, &String.upcase/1)

    quotes =
      for {symbol, quote} <- Feed.quotes(body),
          Intent.symbol?(symbol),
          MapSet.member?(requested, symbol),
          into: %{} do
        {symbol, Decimal.to_string(quote.last)}
      end

    if map_size(quotes) > 0, do: {:ok, quotes}, else: {:error, :missing_quotes}
  end

  defp payload("get_equity_quotes", _args, _body), do: {:error, :missing_quotes}
  defp payload(_tool, _args, body), do: {:ok, body}
end
