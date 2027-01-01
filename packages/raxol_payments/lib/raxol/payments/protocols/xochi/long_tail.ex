defmodule Raxol.Payments.Protocols.Xochi.LongTail do
  @moduledoc false

  alias Raxol.Payments.{Assets, EIP712}
  alias Raxol.Payments.Protocols.Xochi.EIP712, as: Served
  alias Raxol.Payments.Protocols.Xochi.{IntentValidation, LongTailPayout}
  alias Raxol.Payments.Xochi.Client
  alias Raxol.Payments.Xochi.Schemas.{QuoteRequest, QuoteResponse}

  # @xochi/client 0.13.1, packages/client/src/shared/longTailSellers.ts
  # blob b9420f0bcc38a2cfb987fdff2f18581110eb72ef. Address pin only.
  @seller "0x8Cb3C058Ba992e0A0E1e3Ea2AeE821aE1979206D"
  @service {:riddler, "https://riddler.axol.io"}
  @arb 42_161
  @base 8453
  @magic "0x539bde0d7dbd336b79148aa742883198bbf60342"
  @max_uint 2 ** 256 - 1

  # A stripped response cannot turn the reviewed origin into a legacy solver pull.
  # Conversely a server cannot opt a different request into this seller policy.
  @spec required?(QuoteResponse.t(), QuoteRequest.t()) :: boolean()
  def required?(quote, request) do
    not is_nil(quote.sale) or magic_in_any_spelling?(request)
  end

  # The legacy pull check trims and re-prefixes the origin token and reads the
  # chain id from an integer or a decimal string. Recognize every spelling it
  # would accept, of either half, so none of them selects that path.
  defp magic_in_any_spelling?(%{from_chain_id: chain, from_token: token}) when is_binary(token),
    do: Served.uint(chain) == @arb and "0x" <> EIP712.normalize_address(token) == @magic

  defp magic_in_any_spelling?(_), do: false

  # The only spelling the sale itself accepts: integer chain id, 0x-prefixed token.
  defp canonical_magic?(%{from_chain_id: @arb, from_token: token}) when is_binary(token),
    do: String.downcase(token) == @magic

  defp canonical_magic?(_), do: false

  # Origin-only metadata from capability-routes-v2.json. Do not register
  # MAGIC as a general solver asset or infer eligibility from discovery.
  @spec source_decimals(map()) :: {:ok, 18} | :error
  def source_decimals(%{to_chain_id: @base, to_token: token} = params) do
    if canonical_magic?(params) and Assets.symbol_for(@base, token) == "WETH" and
         Map.get(params, :swap_kind) in [nil, "exact_input"] and
         Map.get(params, :settlement, "stealth") in ["public", "stealth"],
       do: {:ok, 18},
       else: :error
  end

  def source_decimals(_), do: :error

  # Reject a missing deployment before fetching a quote for a known sale.
  @spec preflight(Client.config(), QuoteRequest.t()) :: :ok | {:error, term()}
  def preflight(config, request) do
    cond do
      magic_in_any_spelling?(request) and not trusted_service?(config) ->
        {:error, {:authorization_mismatch, :pull_spender}}

      match?(%{long_tail_payout: _}, config) ->
        case source_decimals(request) do
          {:ok, 18} -> LongTailPayout.preflight(config, request)
          :error -> {:error, {:authorization_mismatch, :long_tail_payout}}
        end

      true ->
        :ok
    end
  end

  defp trusted_service?(%{base_url: "https://api.xochi.fi", long_tail_service: @service}),
    do: true

  defp trusted_service?(_), do: false

  @spec pinned?(Client.config() | nil, integer(), term(), integer(), term()) :: boolean()
  def pinned?(config, @arb, "0x" <> _ = spender, now, deadline)
      when is_integer(now) and is_integer(deadline) do
    trusted_service?(config) and EIP712.address?(spender, checksum: false) and
      String.downcase(spender) == String.downcase(@seller) and
      1_797_751_773 <= now and now <= deadline and deadline <= 9_007_199_254_740_991
  end

  def pinned?(_, _, _, _, _), do: false

  # The Permit2 shape and domain have already been checked. The standalone
  # preflight must bind the intent too, even when no signing call follows.
  @spec validate(QuoteResponse.t(), QuoteRequest.t(), Client.config() | nil, integer()) ::
          :ok | {:error, term()}
  def validate(quote, request, config, now) do
    pull = quote.pull_authorization["message"]
    deadline = Served.uint(pull["deadline"])

    with :ok <- QuoteRequest.validate(request),
         :ok <- IntentValidation.validate(quote, request),
         {:ok, minimum} <- terms(quote, request),
         true <- pinned?(config, request.from_chain_id, pull["spender"], now, deadline),
         :ok <- expiry(quote, request, now, deadline),
         :ok <- witness(quote.intent_id, minimum, pull["witness"]["orderId"]) do
      LongTailPayout.validate(config, request, quote, minimum, now)
    else
      false -> {:error, {:authorization_mismatch, :pull_spender}}
      {:error, _} = error -> error
    end
  end

  defp terms(
         %QuoteResponse{
           can_solve: true,
           expiry: served_expiry,
           sale: %{
             "quote_kind" => "firm",
             "expires_at" => expiry,
             "execution_order" => "atomic_sale",
             "route" =>
               %{"from_chain_id" => @arb, "to_chain_id" => @base, "settlement_type" => mode} =
                 route,
             "min_sale_proceeds" => %{
               "chain_id" => @arb,
               "asset_id" => asset,
               "decimals" => 18,
               "amount" => amount
             },
             "guaranteed_to_amount" => guarantee
           }
         } = quote,
         %QuoteRequest{to_chain_id: @base, swap_kind: "exact_input", settlement_preference: mode} =
           request
       )
       when mode in ["public", "stealth"] and is_integer(expiry) do
    minimum = proceeds_amount(amount)
    payout = Served.uint(guarantee)

    if Map.get(quote.sale, "settlement", "liquidate_then_pay") == "liquidate_then_pay" and
         canonical_magic?(request) and Assets.symbol_for(@base, request.to_token) == "WETH" and
         Assets.symbol_for(@arb, asset) == "WETH" and
         Map.get(route, "settlement", "liquidate_then_pay") == "liquidate_then_pay" and
         same_instant?(served_expiry, expiry) and bound?(quote, request, minimum, payout) do
      {:ok, minimum}
    else
      {:error, {:authorization_mismatch, :long_tail_terms}}
    end
  end

  defp terms(_, _), do: {:error, {:authorization_mismatch, :long_tail_terms}}

  # @xochi/signer requires a positive decimal string for this specific
  # commitment. Other fields, including deadlines, can be JSON integers.
  defp proceeds_amount(amount) when is_binary(amount) and byte_size(amount) <= 78 do
    if Regex.match?(~r/\A[1-9][0-9]*\z/, amount), do: String.to_integer(amount)
  end

  defp proceeds_amount(_), do: nil

  defp bound?(quote, request, minimum, payout) do
    intent = quote.eip712_data["message"]
    pull = quote.pull_authorization["message"]

    id?(quote.intent_id, intent["intentId"]) and id?(quote.quote_id, intent["quoteId"]) and
      minimum in 1..@max_uint and payout in 1..@max_uint and payout <= minimum and
      payout == Served.uint(intent["toAmount"]) and
      Served.uint(request.from_amount) in 1..@max_uint and
      Served.uint(pull["nonce"]) in 0..@max_uint and
      Served.uint_match?(pull["permitted"]["amount"], request.from_amount)
  end

  defp id?(<<_, _::binary>> = id, id), do: true
  defp id?(_, _), do: false

  # The Worker serves the integer `expires_at` and repeats it as an ISO 8601
  # `expiry` in one form: UTC, millisecond precision, zero milliseconds. The
  # integer is the term; the repeat may only be that rendering of it.
  defp same_instant?(expiry, expiry), do: true

  defp same_instant?(iso, expiry) when is_binary(iso) and is_integer(expiry) do
    case DateTime.from_unix(expiry) do
      {:ok, at} -> iso == DateTime.to_iso8601(%{at | microsecond: {0, 3}})
      _ -> false
    end
  end

  defp same_instant?(_, _), do: false

  defp expiry(quote, request, now, deadline) do
    expiry = quote.sale["expires_at"]

    if is_integer(expiry) and expiry > now and
         Served.uint(quote.eip712_data["message"]["deadline"]) == expiry and
         (is_nil(request.deadline) or
            (is_integer(request.deadline) and expiry <= request.deadline)) and
         deadline >= expiry and deadline <= expiry + 600,
       do: :ok,
       else: {:error, {:authorization_mismatch, :pull_expiry}}
  end

  # AtomicSeller.orderIdOf, ABI static words. The reviewed cross-chain
  # corridor has no same-chain recipient or payout leg.
  defp witness(id, minimum, order_id) do
    {:ok, token} = Assets.address(@arb, "WETH")

    words = [
      ExKeccak.hash_256("riddler.atomic-seller.order.v1"),
      <<@arb::256>>,
      address_word(@seller),
      ExKeccak.hash_256(id),
      address_word(token),
      <<minimum::256, 0::512>>
    ]

    expected = words |> IO.iodata_to_binary() |> ExKeccak.hash_256()

    if is_binary(order_id) and
         String.downcase(order_id) == "0x" <> Base.encode16(expected, case: :lower),
       do: :ok,
       else: {:error, {:authorization_mismatch, :pull_witness}}
  end

  defp address_word("0x" <> hex), do: <<0::96, Base.decode16!(hex, case: :mixed)::binary>>
end
