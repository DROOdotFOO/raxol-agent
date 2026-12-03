defmodule Raxol.Broker.Actions.ProposeEquity do
  @moduledoc """
  Submit an equity proposal for customer approval in Robinhood.

  The host supplies `:broker_proposal` in the Action context, with
  `:executor`, `:account_number`, and `:intent_id`. Scope the ID to one
  logical order and keep it stable across model calls and retries. The
  executor supplies policy, quotes, account evidence, and authorization.

  Broker ASK decisions are answered by a human through the Broker. Robinhood
  approvals are answered by the customer in Robinhood. The result contains
  only a status for the model. The host can inspect the journal and reconcile
  unresolved submissions through the executor.
  """

  use Raxol.Agent.Action,
    name: "broker_propose_equity",
    description:
      "Propose a user-specified equity order for approval in Robinhood. Orders use regular " <>
        "hours and GFD. Supply exactly one sizing field: quantity in shares, or dollar_amount " <>
        "for a market buy. Limit and stop orders require whole shares. Supply limit_price for " <>
        "limit and stop_limit, and stop_price for stop_market and stop_limit. Omit unrelated " <>
        "fields. All numeric fields are positive decimal strings up to 24 bytes, with up to " <>
        "six fractional digits and no exponent notation.",
    sensitive: true,
    schema: [
      input: [
        symbol: [type: :string, required: true, description: "Equity ticker"],
        side: [type: :string, enum: ["buy", "sell"], required: true],
        type: [
          type: :string,
          enum: ["market", "limit", "stop_market", "stop_limit"],
          required: true
        ],
        quantity: [type: :string, description: "Positive decimal shares, up to 6 decimal places"],
        dollar_amount: [type: :string, description: "Positive decimal USD, market buys only"],
        limit_price: [type: :string, description: "Positive decimal limit price in USD"],
        stop_price: [type: :string, description: "Positive decimal stop price in USD"]
      ],
      output: [status: [type: :string, required: true]]
    ]

  alias Raxol.Broker.AgentTurn.Provenance
  alias Raxol.Broker.{Executor, Intent}

  @decimal_fields [:quantity, :dollar_amount, :limit_price, :stop_price]
  @input_fields [:symbol, :side, :type | @decimal_fields]

  @impl true
  def run(
        params,
        %{
          broker_proposal: %{executor: executor, account_number: account, intent_id: id}
        } = context
      )
      when is_binary(account) and account != "" and is_binary(id) and id != "" do
    opts = [provenance: provenance(context), id: Intent.agent_proposal_id(account, id)]

    with true <- Map.keys(params) -- @input_fields == [],
         {:ok, intent} <- build_intent(params, opts) do
      submit(executor, account, intent, lease(context))
    else
      _ -> {:error, :invalid_equity_terms}
    end
  end

  def run(_params, _context), do: {:error, :proposal_binding_required}

  defp provenance(%{broker_turn: turn}), do: Provenance.snapshot(turn)
  defp provenance(_context), do: :llm

  defp build_intent(%{symbol: symbol, side: side, type: type} = params, opts)
       when side in ["buy", "sell"] do
    direction = if side == "buy", do: :buy, else: :sell
    terms = Enum.map(@decimal_fields, &decimal(Map.get(params, &1)))
    order_intent(type, direction, symbol, terms, opts)
  end

  defp build_intent(_params, _opts), do: {:error, :invalid_equity_terms}

  defp decimal(nil), do: nil

  defp decimal(value) when is_binary(value) and byte_size(value) <= 24 do
    if Regex.match?(~r/\A[0-9]+(?:\.[0-9]{1,6})?\z/, value),
      do: Decimal.new(value),
      else: :invalid
  end

  defp decimal(_value), do: :invalid

  defp order_intent("market", :buy, symbol, [nil, %Decimal{} = amount, nil, nil], opts),
    do: Intent.buy_usd(symbol, amount, opts)

  defp order_intent("market", :buy, symbol, [%Decimal{} = qty, nil, nil, nil], opts),
    do: Intent.buy_shares(symbol, qty, opts)

  defp order_intent("market", :sell, symbol, [%Decimal{} = qty, nil, nil, nil], opts),
    do: Intent.sell(symbol, qty, opts)

  defp order_intent(
         "limit",
         side,
         symbol,
         [%Decimal{} = qty, nil, %Decimal{} = price, nil],
         opts
       ),
       do: Intent.limit(side, symbol, qty, price, opts)

  defp order_intent(
         "stop_market",
         side,
         symbol,
         [%Decimal{} = qty, nil, nil, %Decimal{} = stop],
         opts
       ),
       do: Intent.stop_market(side, symbol, qty, stop, opts)

  defp order_intent(
         "stop_limit",
         side,
         symbol,
         [%Decimal{} = qty, nil, %Decimal{} = price, %Decimal{} = stop],
         opts
       ),
       do: Intent.stop_limit(side, symbol, qty, stop, price, opts)

  defp order_intent(_type, _side, _symbol, _terms, _opts), do: {:error, :invalid_equity_terms}

  defp lease(%{broker_turn_owner: owner, broker_turn_deadline: deadline}),
    do: {owner, self(), deadline}

  defp lease(_context), do: nil

  defp submit(executor, account, intent, lease) do
    executor |> Executor.propose_equity(account, intent, lease) |> status()
  catch
    :exit, _reason -> {:ok, %{status: "outcome_unknown"}}
  end

  defp status({:ask, _group, _prompts}), do: summary("broker_review_required")
  defp status({:error, {:parked, _group}}), do: summary("broker_review_required")
  defp status({:deny, _group, _reason}), do: summary("refused")
  defp status({:error, :not_armed}), do: summary("not_armed")

  defp status({:error, :customer_approval_unconfirmed}),
    do: summary("customer_approval_unconfirmed")

  defp status({:ok, :duplicate}), do: summary("duplicate")
  defp status({:ok, {:proposal_resolved, resolution}}), do: resolved(resolution)
  defp status({:ok, %{journaled: false}}), do: summary("outcome_unknown")
  defp status({:ok, %{status: :unknown}}), do: summary("outcome_unknown")
  defp status({:ok, %{status: :failed}}), do: summary("refused")
  defp status({:ok, %{status: :placed}}), do: summary("existing_order")

  defp status({:ok, %{status: :pending_approval}}), do: summary("robinhood_approval_pending")
  defp status({:error, :proposal_terms_conflict}), do: summary("proposal_terms_conflict")
  defp status({:error, :proposal_identity_conflict}), do: summary("proposal_identity_conflict")

  defp status({:error, _reason}), do: summary("refused")

  defp resolved("pending"), do: summary("robinhood_approval_pending")
  defp resolved("declined"), do: summary("robinhood_declined")
  defp resolved("expired"), do: summary("robinhood_approval_expired")
  defp resolved(state) when state in ["placed", "approved"], do: summary("existing_order")
  defp resolved(_state), do: summary("outcome_unknown")

  defp summary(status), do: {:ok, %{status: status}}
end
