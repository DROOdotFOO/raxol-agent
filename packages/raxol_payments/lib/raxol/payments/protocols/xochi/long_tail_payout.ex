defmodule Raxol.Payments.Protocols.Xochi.LongTailPayout do
  @moduledoc false

  alias Raxol.Payments.Mandate
  alias Raxol.Payments.Mandate.{Route, RouteRecipient}
  alias Raxol.Payments.Protocols.Xochi.EIP712, as: Served
  alias Raxol.Payments.Xochi.Client
  alias Raxol.Payments.Xochi.Schemas.{QuoteRequest, QuoteResponse}

  @refusal {:error, {:authorization_mismatch, :long_tail_payout}}
  @over {:error, {:authorization_mismatch, :long_tail_max_fee}}
  @network "eip155:8453"
  @bps 10_000

  # The Standard volatile schedule. Solver, venue and routing are fixed rates
  # and price impact is whatever the producer states up to its cap.
  @tier "standard"
  @rates %{"solver" => 18, "venue" => 10, "routing" => 12}
  @impact_cap_bps 150
  @breakdown_fields ~w(tier asset_class gas_floor solver_fee_bps solver_fee price_impact_bps
    price_impact venue_fee_bps venue_fee routing_fee_bps routing_fee total_bps total_fee
    total_usd surplus_share_pct)

  @spec preflight(Client.config(), QuoteRequest.t()) :: :ok | {:error, term()}
  def preflight(%{long_tail_payout: policy} = config, request) do
    cond do
      not (policy?(policy) and standard?(request)) -> @refusal
      max_fee_bps(config) == :error -> @over
      true -> :ok
    end
  end

  defp max_fee_bps(%{long_tail_max_fee_bps: max}) when is_integer(max) and max in 0..@bps,
    do: {:ok, max}

  defp max_fee_bps(_), do: :error

  defp policy?(:standard_stealth), do: true
  defp policy?({:standard_stealth, %Mandate{}}), do: true
  defp policy?(_), do: false

  defp standard?(
         %QuoteRequest{
           settlement_preference: "stealth",
           gasless: false,
           swap_kind: "exact_input",
           max_from_amount: nil,
           attestations: []
         } = request
       ) do
    (is_nil(request.trust_score) or request.trust_score in 0..24) and
      request.slippage_bps in 0..9999 and
      (is_nil(request.recipient_address) or same_owner?(request.recipient_address, request.wallet))
  end

  defp standard?(_), do: false

  defp same_owner?(a, b) when is_binary(a) and is_binary(b),
    do: String.downcase(a) == String.downcase(b)

  defp same_owner?(_, _), do: false

  # Called only after LongTail checks both WETH contracts, the canonical
  # proceeds amount, the intent and the AtomicSeller order commitment.
  @spec validate(
          Client.config() | nil,
          QuoteRequest.t(),
          QuoteResponse.t(),
          pos_integer(),
          integer()
        ) ::
          :ok | {:error, term()}
  def validate(%{long_tail_payout: policy} = config, request, quote, minimum, now) do
    with :ok <- preflight(config, request),
         {:ok, recipient} <- recipient(request),
         {:ok, gross, net} <- amounts(quote, request),
         {:ok, fee} <- fee(gross, quote.sale),
         true <- net == div(minimum * (gross - fee), gross),
         {:ok, max} <- max_fee_bps(config),
         {:fee, true} <- {:fee, fee * @bps <= max * gross},
         true <- authorized?(policy, request, recipient, net, quote, now) do
      :ok
    else
      @over -> @over
      {:fee, false} -> @over
      _ -> @refusal
    end
  end

  def validate(_, _, _, _, _), do: :ok

  defp recipient(
         %{stealth_viewing_pub_key: "0x" <> view, stealth_spending_pub_key: spend} = request
       )
       when is_binary(spend) do
    meta = "st:eth:" <> spend <> view
    RouteRecipient.encode(@network, 1, %{chain_id: request.to_chain_id, meta_address: meta})
  end

  defp recipient(_), do: :error

  defp amounts(%QuoteResponse{gasless: false, gasless_fee: nil} = quote, request) do
    gross = request.from_amount
    net = quote.to_amount

    with %{
           "standard_wire" => true,
           "gasless" => false,
           "delivery" => "exact",
           "from_amount" => ^gross,
           "expected_to_amount" => ^net,
           "guaranteed_to_amount" => ^net,
           "recipient_address" => owner
         } <- quote.sale,
         true <- same_owner?(owner, request.wallet),
         %{"fromAmount" => ^gross, "toAmount" => ^net} <- quote.eip712_data["message"],
         ^gross <- quote.pull_authorization["message"]["permitted"]["amount"],
         true <- canonical?(gross) and canonical?(net) do
      {:ok, String.to_integer(gross), String.to_integer(net)}
    end
  end

  defp amounts(_, _), do: :error

  defp canonical?(s) when is_binary(s) and byte_size(s) <= 78,
    do: Regex.match?(~r/\A[1-9][0-9]*\z/, s)

  defp canonical?(_), do: false

  # The fee comes from the served breakdown, in origin units. Each layer is
  # the floored share of the gross at its rate and the total is the layers or
  # the gas floor, whichever is larger. A breakdown carrying anything else,
  # such as another tier or a promo discount, is not recognized.
  defp fee(gross, %{"fee_denomination" => "origin", "fee_breakdown" => %{} = breakdown}) do
    with true <- Enum.sort(Map.keys(breakdown)) == Enum.sort(@breakdown_fields),
         %{
           "tier" => @tier,
           "asset_class" => "volatile",
           "gas_floor" => gas_floor,
           "price_impact_bps" => impact
         } <- breakdown,
         true <- is_integer(impact) and impact in 0..@impact_cap_bps,
         rates = Map.put(@rates, "price_impact", impact),
         {:ok, layers} <- layers(gross, breakdown, rates),
         {:ok, floor} <- gas_floor(gas_floor),
         true <- breakdown["total_bps"] === Enum.sum(Map.values(rates)),
         total = max(layers, floor),
         true <- units(breakdown["total_fee"]) == total and chargeable?(total, gross) do
      {:ok, total}
    else
      _ -> :error
    end
  end

  defp fee(_, _), do: :error

  # The gas floor is the producer's own figure with no ceiling of its own. The
  # caller's maximum total fee is what caps it.
  defp chargeable?(total, gross), do: total in 1..(gross - 1)//1

  defp gas_floor(%{"amount" => amount} = floor) when map_size(floor) == 2 do
    case {units(amount), floor} do
      {units, %{"usd" => usd}} when is_integer(units) and is_binary(usd) -> {:ok, units}
      _ -> :error
    end
  end

  defp gas_floor(_), do: :error

  defp layers(gross, breakdown, rates) do
    Enum.reduce_while(rates, {:ok, 0}, fn {name, rate}, {:ok, sum} ->
      amount = div(gross * rate, @bps)

      if breakdown[rate_field(name)] === rate and units(breakdown[amount_field(name)]) == amount,
        do: {:cont, {:ok, sum + amount}},
        else: {:halt, :error}
    end)
  end

  defp rate_field("price_impact"), do: "price_impact_bps"
  defp rate_field(name), do: name <> "_fee_bps"

  defp amount_field("price_impact"), do: "price_impact"
  defp amount_field(name), do: name <> "_fee"

  defp units(s) when is_binary(s) and byte_size(s) <= 78 do
    if Regex.match?(~r/\A(0|[1-9][0-9]*)\z/, s), do: String.to_integer(s)
  end

  defp units(_), do: nil

  defp authorized?(:standard_stealth, _, _, _, _, _), do: true

  defp authorized?({:standard_stealth, mandate}, req, recipient, net, quote, now) do
    route = Mandate.route(mandate)

    identity = %{
      "origin_chain_id" => req.from_chain_id,
      "origin_token" => String.downcase(req.from_token),
      "origin_amount" => String.to_integer(req.from_amount),
      "dest_network" => @network,
      "dest_asset" => "erc20:" <> String.downcase(req.to_token),
      "recipient_mode" => 1,
      "recipient" => recipient
    }

    # Exact delivery has E == G, so the ratio bound holds identically.
    # Check the requested tolerance independently of that equality.
    # The mandate expires exclusively, while Permit2 accepts its deadline.
    is_map(route) and Mandate.verify(mandate) == :ok and
      Route.matches_identity?(route, identity) and
      mandate.agent_wallet == String.downcase(req.wallet) and
      Mandate.covers_scope?(mandate, "execute") and not Mandate.expired?(mandate, now) and
      mandate.expires_at > Served.uint(quote.pull_authorization["message"]["deadline"]) and
      net >= route["min_net_out"] and req.slippage_bps <= route["max_slippage_bps"]
  end
end
