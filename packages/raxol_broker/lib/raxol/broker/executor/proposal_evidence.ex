defmodule Raxol.Broker.Executor.ProposalEvidence do
  @moduledoc false

  alias Raxol.Broker.Executor.Place
  alias Raxol.Broker.Intent
  alias Raxol.Broker.Journal.Codec
  alias Raxol.Broker.Response

  @approval "customer_approval_required"
  @decimal_fields ~w(quantity dollar_amount limit_price stop_price)
  @term_fields ~w(symbol side type) ++ @decimal_fields
  @binding_fields ~w(account_number time_in_force market_hours ref_id)
  @approved ~w(approved auto_approved auto-approved)
  @order_states ~w(new unconfirmed queued confirmed partially_filled filled cancelled canceled rejected failed expired voided)

  def journal_args(%Intent{} = intent, %{"proposal_only" => true, "account_number" => account})
      when is_binary(account),
      do: Place.equity_args(intent, account)

  def journal_args(%{"id" => _} = encoded, %{"proposal_only" => true} = placing) do
    case Codec.decode_intent(encoded) do
      {:ok, intent} -> journal_args(intent, placing)
      {:error, _} -> nil
    end
  end

  def journal_args(_intent, _placing), do: nil

  # Older records saved the approval identity, state and order identity in
  # detail. Those fields can prove a resolution only for that same approval.
  def resolution?(
        %{"resolution" => outcome, "detail" => %{"approval_id" => id} = detail},
        id,
        args
      )
      when is_binary(id) and byte_size(id) > 0 and outcome in ~w(approved declined expired),
      do: match?({:ok, ^outcome, _}, reconcile(detail, id, args))

  def resolution?(_record, _id, _args), do: false

  def normalize_terms(intent) do
    Map.new(Map.take(intent, [:qty, :notional, :limit, :stop]), fn
      {key, %Decimal{} = value} -> {key, Decimal.normalize(value)}
      {key, nil} -> {key, nil}
    end)
    |> then(&struct!(intent, &1))
  end

  def fingerprint(args) do
    Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(args)), case: :lower)
  end

  def reviewed?(response, [], args) do
    with {:ok, layers} <- layers(response),
         true <- Enum.any?(layers, &complete_review?(&1, args)) do
      Enum.all?(layers, &consistent_review?(&1, args))
    else
      _ -> false
    end
  end

  def reviewed?(_response, _warnings, _args), do: false

  defp complete_review?(layer, args) do
    layer[@approval] == true and
      Enum.any?(~w(order_checks alerts warnings), &Map.has_key?(layer, &1)) and
      Enum.all?(Map.take(args, @term_fields), fn {key, expected} ->
        matches_term?(key, layer[key], expected)
      end)
  end

  defp consistent_review?(layer, args) do
    request_matches?(layer, args) and
      Enum.all?(Map.take(layer, [@approval | ~w(order_checks alerts warnings errors)]), fn
        {@approval, flag} -> flag == true
        {"order_checks", checks} -> checks in [[], %{}]
        {_key, checks} -> checks == []
      end)
  end

  defp matches_term?(key, value, expected) when key in @decimal_fields do
    case {Response.decimal(value), Response.decimal(expected)} do
      {%Decimal{} = left, %Decimal{} = right} -> Decimal.eq?(left, right)
      _ -> false
    end
  end

  defp matches_term?(_key, value, expected), do: value == expected

  def placement(response, args) do
    with {:ok, layers} <- layers(response),
         true <- Enum.all?(layers, &request_matches?(&1, args)),
         {:ok, detail} <- disposition(layers),
         true <- Enum.any?(layers, &(disposition([&1]) == {:ok, detail})) do
      case detail do
        %{state: "pending", approval_id: id, order_id: nil} when is_binary(id) ->
          {:pending_approval, response}

        %{state: state, approval_id: id, order_id: order}
        when state in @approved and is_binary(id) and is_binary(order) ->
          {:placed, response}

        %{state: state, approval_id: nil, order_id: order}
        when state in @order_states and is_binary(order) ->
          {:placed, Map.put(response, "proposal_issue", "unexpected_direct_order")}

        _ ->
          {:unknown, response}
      end
    else
      _ -> {:unknown, response}
    end
  end

  # A conflicting identity or state cannot be used to query a proposal.
  def approval_id(response, args) do
    with {:ok, layers} <- layers(response),
         true <- Enum.all?(layers, &request_matches?(&1, args)),
         {:ok, detail} <- disposition(layers),
         false <- detail.order_id != nil and detail.state in ~w(pending declined expired) do
      detail.approval_id
    else
      _ -> nil
    end
  end

  def reconcile(row, expected_id, args) do
    row = Map.put(row, "approval_id", Map.get(row, "approval_id") || row["id"])

    layers = envelope_layers(row)

    with true <- Enum.all?(layers, &request_matches?(&1, args)),
         {:ok, %{approval_id: ^expected_id} = detail} <- disposition(layers),
         true <- Enum.any?(layers, &(disposition([&1]) == {:ok, detail})),
         true <- same_alias?(row["id"], expected_id) do
      reconcile_detail(detail)
    else
      _ -> {:error, :unverified_approval_evidence}
    end
  end

  defp reconcile_detail(%{state: "pending", order_id: nil}), do: :pending

  defp reconcile_detail(%{state: state, order_id: nil} = detail)
       when state in ~w(declined expired),
       do: {:ok, state, detail}

  defp reconcile_detail(%{state: state, order_id: id} = detail)
       when state in @approved and is_binary(id),
       do: {:ok, "approved", detail}

  defp reconcile_detail(_detail), do: {:error, :unreadable_approval_state}

  defp same_alias?(nil, _expected), do: true
  defp same_alias?(id, expected), do: id == expected

  defp request_matches?(layer, %{"account_number" => account} = args) when is_binary(account) do
    terms_match?(layer, args) and
      case Map.fetch(layer, "args") do
        :error -> true
        {:ok, %{} = echoed} -> terms_match?(echoed, args)
        _ -> false
      end
  end

  defp request_matches?(_layer, _args), do: false

  defp terms_match?(layer, args) do
    Enum.all?(Map.take(layer, @term_fields ++ @binding_fields), fn {key, value} ->
      matches_term?(key, value, args[key])
    end)
  end

  defp disposition(layers) do
    with {:ok, approval} <- value(layers, ["approval_id"]),
         {:ok, order} <- value(layers, ["order_id"]),
         {:ok, state} <- value(layers, ~w(state status)),
         {:ok, alias_id} <- value(layers, ["id"]),
         true <- alias_id in [nil, approval, order] do
      {:ok, %{approval_id: approval, order_id: order, state: state}}
    else
      _ -> :error
    end
  end

  defp value(layers, keys) do
    values = for layer <- layers, key <- keys, value = layer[key], value != nil, do: value

    case Enum.uniq(values) do
      [] -> {:ok, nil}
      [value] when is_binary(value) and byte_size(value) > 0 -> {:ok, value}
      _ -> :error
    end
  end

  defp layers(%{"content" => [_ | _] = blocks}) do
    Enum.reduce_while(blocks, {:ok, []}, fn
      %{"type" => "text", "text" => text}, {:ok, acc} when is_binary(text) ->
        case Jason.decode(text) do
          {:ok, %{} = body} -> {:cont, {:ok, envelope_layers(body) ++ acc}}
          _ -> {:halt, :error}
        end

      _block, _acc ->
        {:halt, :error}
    end)
  end

  defp layers(_response), do: :error

  defp envelope_layers(%{"data" => %{} = data} = body), do: [body | envelope_layers(data)]
  defp envelope_layers(body), do: [body]
end
