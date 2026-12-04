defmodule Raxol.Payments.FundingPreview.Economics do
  @moduledoc false

  @type value :: String.t() | number() | %{String.t() => value()} | [value()]
  @type fields :: %{String.t() => value()}

  @components ~w(solver_fee price_impact venue_fee routing_fee)
  @amount_fields @components ++ ["total_fee"]
  @rate_fields ~w(solver_fee_bps price_impact_bps venue_fee_bps routing_fee_bps
                  total_bps surplus_share_pct)
  @required_fields @amount_fields ++ @rate_fields ++ ~w(total_usd tier asset_class gas_floor)

  @doc false
  @spec usd(term()) :: String.t() | nil
  def usd(value), do: decimal(value, ~r/\A[0-9]{1,78}(?:\.[0-9]{1,78})?\z/)

  @doc false
  @spec trustware_fees(map()) :: fields()
  def trustware_fees(estimate) do
    %{}
    |> put("totalFeesUsd", usd(estimate["totalFeesUsd"]))
    |> put("fees", trustware_items(estimate["fees"]))
  end

  @doc false
  @spec xochi_fees(map()) :: {fields(), fields()}
  def xochi_fees(body) do
    advisory =
      project(body, ~w(xochi_fee gasless_fee), &atoms/1)
      |> put(
        "xochi_fee_rate",
        decimal(body["xochi_fee_rate"], ~r/\A[0-9]{1,78}(?:\.[0-9]{1,78})?%\z/)
      )
      |> put("estimated_gas_cost", usd(body["estimated_gas_cost"]))
      |> put("cost_bps", nonnegative(body["cost_bps"]))

    {fees, advisory_breakdown} =
      classify_breakdown(body["fee_breakdown"], body["fee_denomination"])

    {fees, Map.merge(advisory, advisory_breakdown)}
  end

  defp classify_breakdown(raw, unit) when is_map(raw) do
    fields = breakdown(raw)
    unit = allowed(unit, ~w(origin destination))

    cond do
      map_size(fields) == 0 or contradictory_total?(fields) ->
        {%{}, %{}}

      unit && complete_breakdown?(raw, fields) ->
        {%{"fee_breakdown" => fields, "fee_denomination" => unit}, %{}}

      true ->
        {%{}, put(%{"fee_breakdown" => fields}, "fee_denomination", unit)}
    end
  end

  defp classify_breakdown(_, _), do: {%{}, %{}}

  defp complete_breakdown?(raw, %{"gas_floor" => %{"amount" => _, "usd" => _}} = fields) do
    Enum.all?(@required_fields, &Map.has_key?(fields, &1)) and
      (not Map.has_key?(raw, "discount") or Map.has_key?(fields, "discount"))
  end

  defp complete_breakdown?(_, _), do: false

  defp contradictory_total?(%{"total_fee" => total} = fields) do
    sum =
      fields
      |> Map.take(@components)
      |> Map.values()
      |> Enum.map(&String.to_integer/1)
      |> Enum.sum()

    sum > String.to_integer(total)
  end

  defp contradictory_total?(_), do: false

  defp trustware_items(items) when is_list(items) do
    items = Enum.map(items, &trustware_item/1)

    if Enum.all?(items, &is_map/1), do: items
  end

  defp trustware_items(_), do: nil

  defp trustware_item(%{"token" => token, "amount" => amount, "type" => type} = item) do
    with type when is_binary(type) <- text(type),
         amount when is_binary(amount) <- atoms(amount),
         token when is_map(token) <- fee_token(token) do
      %{"type" => type, "amount" => amount, "token" => token}
      |> put("amountUsd", usd(item["amountUsd"]))
    else
      _ -> nil
    end
  end

  defp trustware_item(_), do: nil

  defp fee_token(%{"chainId" => chain, "address" => address, "decimals" => decimals} = token)
       when is_integer(decimals) and decimals >= 0 do
    with chain when is_binary(chain) <- decimal(chain, ~r/\A[^\s\p{C}]{1,256}\z/u),
         address when is_binary(address) <- decimal(address, ~r/\A[^\s\p{C}]{1,256}\z/u) do
      %{"chainId" => chain, "address" => address, "decimals" => decimals}
      |> put("symbol", text(token["symbol"]))
    else
      _ -> nil
    end
  end

  defp fee_token(_), do: nil

  defp breakdown(value) do
    value
    |> project(@amount_fields, &atoms/1)
    |> Map.merge(project(value, @rate_fields, &nonnegative/1))
    |> put("total_usd", usd(value["total_usd"]))
    |> put("tier", allowed(value["tier"], ~w(standard trusted verified premium institutional)))
    |> put("asset_class", allowed(value["asset_class"], ~w(stable volatile)))
    |> put("gas_floor", gas_floor(value["gas_floor"]))
    |> put("discount", discount(value["discount"]))
  end

  defp gas_floor(value) when is_map(value) do
    %{} |> put("amount", atoms(value["amount"])) |> put("usd", usd(value["usd"])) |> nonempty()
  end

  defp gas_floor(_), do: nil

  defp discount(%{"source" => source, "bps" => bps, "amount" => amount} = discount)
       when map_size(discount) == 3 and source in ["tier", "promo"] and is_integer(bps) and
              bps >= 0 do
    if amount = atoms(amount), do: %{"source" => source, "bps" => bps, "amount" => amount}
  end

  defp discount(_), do: nil

  defp project(map, keys, validator) do
    Map.new(for key <- keys, value = validator.(map[key]), do: {key, value})
  end

  defp atoms(value), do: decimal(value, ~r/\A[0-9]{1,78}\z/)

  defp decimal(value, regex) when is_binary(value) do
    if Regex.match?(regex, value), do: value
  end

  defp decimal(_, _), do: nil

  defp text(value) when is_binary(value) do
    if Regex.match?(~r/\A[^\p{C}]{1,256}\z/u, value) and String.trim(value) != "", do: value
  end

  defp text(_), do: nil

  defp nonnegative(value) when is_number(value) and value >= 0, do: value
  defp nonnegative(_), do: nil

  defp allowed(value, values) do
    if value in values, do: value
  end

  defp put(map, _, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  defp nonempty(map) when map_size(map) == 0, do: nil
  defp nonempty(map), do: map
end
