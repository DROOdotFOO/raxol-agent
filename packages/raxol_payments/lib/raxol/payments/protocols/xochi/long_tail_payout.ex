defmodule Raxol.Payments.Protocols.Xochi.LongTailPayout do
  @moduledoc false

  alias Raxol.Payments.Mandate
  alias Raxol.Payments.Mandate.{Route, RouteRecipient}
  alias Raxol.Payments.Protocols.Xochi.EIP712, as: Served
  alias Raxol.Payments.Xochi.Client
  alias Raxol.Payments.Xochi.Schemas.{QuoteRequest, QuoteResponse}

  @refusal {:error, {:authorization_mismatch, :long_tail_payout}}
  @network "eip155:8453"
  @bps 10_000
  @fee 35

  @spec preflight(Client.config(), QuoteRequest.t()) :: :ok | {:error, term()}
  def preflight(%{long_tail_payout: policy}, request) do
    if policy?(policy) and standard?(request), do: :ok, else: @refusal
  end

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
         true <- consistent?(gross, minimum, net),
         true <- authorized?(policy, request, recipient, net, quote, now) do
      :ok
    else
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

  # Producer rounds the fee in MAGIC first. Worker applies the proportion
  # directly to the minimum WETH proceeds. Reject dust if the two disagree.
  defp consistent?(gross, minimum, net) do
    fee = div(gross * @fee, @bps)
    retained = gross - fee

    fee > 0 and net == div(minimum * retained, gross) and
      net == div(minimum * (@bps - @fee), @bps)
  end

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
