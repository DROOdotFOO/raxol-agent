defmodule Raxol.Payments.FundingPreview do
  @moduledoc """
  Quote-only wallet funding estimates and public Xochi comparisons.

  The caller supplies a transport with the Req request options shown below.
  Supply a provider-scoped plain Req client without signing or auto-payment
  plugins. The transport is trusted to honor the request options and owns
  the base URL, HTTPS, credentials, exception and logging policy. Trustware
  requires a server-held `X-API-Key` and screens both wallet addresses.

      transport = fn options -> Req.request(req, options) end
      Raxol.Payments.preview_wallet_funding(:trustware, request, transport)

  The request in the result records the exact corridor supplied by the
  caller. Evidence identifies which terms were echoed on the response.
  The documented Trustware estimate echoes the input amount. Xochi can also
  echo chain IDs in its route and the recipient at the top level. These are
  provider assertions about indicative terms.

  A successful estimate requires a positive wire minimum no greater than
  the expected output. The indicative minimum does not verify honored
  slippage. Xochi expiry is checked against the clock after transport, or
  against the supplied `observed_at` on replay. Freshness describes that
  observation. The documented Trustware estimate has unknown freshness.

  Validated fees retain wire names and units. Trustware fee items carry their
  own token metadata. Xochi's `fee_denomination` applies to `fee_breakdown`
  and reflects the Worker's assertion. The validated fee projection requires
  a complete breakdown and known denomination. Standalone Xochi fee fields
  and partial or unknown-unit breakdowns are advisory. A breakdown whose
  components exceed the reported total is dropped. Omitted
  amounts are unknown. Treat totals, line items and output as distinct
  observations with potentially overlapping costs.

  Riddler owns route admission, liquidity at the requested size, independent
  pool safety evidence, and compatibility with Xochi-supported ramp pairs.
  The caller must establish those facts separately. After independently
  verified wallet delivery, any later trade needs its own Xochi quote and
  authorization.
  """

  alias Raxol.Payments.FundingPreview.Economics
  alias Raxol.Payments.FundingPreview.Request
  alias Raxol.Payments.Xochi.Schemas
  alias Raxol.Payments.Xochi.Schemas.QuoteRequest

  @type provider :: :trustware | :xochi
  @type transport :: (keyword() -> {:ok, Req.Response.t()} | {:error, term()})
  @type options :: [observed_at: DateTime.t()]
  @type observation_source :: :clock | :replay
  @type decline :: %{
          required(:category) => String.t() | :unknown,
          required(:observed_at) => DateTime.t(),
          required(:observation_source) => observation_source(),
          optional(:minimum_amount_usd) => number(),
          optional(:min_fillable_usd) => number(),
          optional(:max_order_usd) => number()
        }
  @type evidence :: %{atom() => :request_only | :response_echo}
  @type error ::
          :invalid_request
          | :invalid_response
          | :missing_preview_marker
          | :execution_material
          | {:declined, :xochi, decline()}
          | :missing_expiry
          | :invalid_expiry
          | :expired_preview
          | :missing_minimum
          | :nonpositive_minimum
          | :invalid_minimum
          | :transport_error
          | {:unmatched_term, atom()}
          | {:http, integer()}

  @enforce_keys [
    :provider,
    :request,
    :term_evidence,
    :expected_atoms,
    :minimum_atoms,
    :fees,
    :advisory_fees,
    :observed_at,
    :observation_source,
    :freshness
  ]
  defstruct @enforce_keys ++ [:expiry, :expected_usd]

  @typedoc "A fee observation or nested collection of observations in provider wire units."
  @type fee_value :: String.t() | number() | %{String.t() => fee_value()} | [fee_value()]

  @typedoc "Projected fee observations keyed by their provider wire names."
  @type fee_fields :: %{String.t() => fee_value()}

  @type t :: %__MODULE__{
          provider: provider(),
          request: Request.t(),
          term_evidence: evidence(),
          expected_atoms: String.t(),
          minimum_atoms: String.t(),
          fees: fee_fields(),
          advisory_fees: fee_fields(),
          observed_at: DateTime.t(),
          observation_source: observation_source(),
          freshness: :unknown | :valid_at_observation,
          expiry: String.t() | nil,
          expected_usd: String.t() | nil
        }

  @type result :: {:ok, t()} | {:error, error()}

  @trustware_terms [
    from_chain_id: ["fromChain"],
    to_chain_id: ["toChain"],
    from_token: ["fromToken"],
    to_token: ["toToken"],
    from_address: ["fromAddress"],
    to_address: ["toAddress"],
    from_amount: ["fromAmount"]
  ]
  @xochi_terms [
    from_chain_id: ["from_chain_id", "fromChainId"],
    to_chain_id: ["to_chain_id", "toChainId"],
    from_token: ["from_token", "fromToken"],
    to_token: ["to_token", "toToken"],
    from_address: ["wallet", "from_address", "fromAddress"],
    to_address: ["recipient_address", "recipientAddress"],
    from_amount: ["from_amount", "fromAmount"]
  ]

  @execution_fields ~w(intent_id quote_id intent transaction transactions tx_req tx_request
    execution actions approvals approval eip712 eip712_data typed_data pull_authorization
    pull_signature signature signature_request signed_transaction deposit_address deposit_attestation deposit_deadline
    stream_topic read_token claim_info escrow refundable_at)

  @max_uint256 Integer.pow(2, 256) - 1
  @decline_categories ~w(amount_too_small amount_too_large malformed_to_amount
    origin_pull_amount_mismatch served_payout_mismatch settlement_type_unavailable
    stealth_factory_untrusted refund_address_invalid gas_floor_unpriced conversion_unavailable
    inventory_unverified quote_holds_exhausted idempotency_key_in_flight idempotency_unavailable
    route_unsupported invalid_request auth unsupported_payment_method)

  @doc "Send a single estimate request with redirects and retries disabled."
  @spec preview(provider(), Request.t(), transport(), options()) :: result()
  def preview(provider, %Request{} = request, transport, options \\ [])
      when is_function(transport, 1) do
    with :ok <- Request.validate(request),
         {:ok, observation} <- observation_option(options),
         {:ok, path, body} <- encode(provider, request),
         {:ok, response} <- post(transport, path, body) do
      decode(provider, request, response, observe(observation))
    end
  end

  defp observation_option([]), do: {:ok, :clock}
  defp observation_option(observed_at: %DateTime{} = time), do: {:ok, {:replay, time}}
  defp observation_option(_), do: {:error, :invalid_request}

  defp observe(:clock), do: {:clock, DateTime.utc_now()}
  defp observe({:replay, time}), do: {:replay, time}

  defp encode(:trustware, request) do
    body = %{
      "fromChain" => to_string(request.from_chain_id),
      "toChain" => to_string(request.to_chain_id),
      "fromToken" => request.from_token,
      "toToken" => request.to_token,
      "fromAmount" => request.from_amount,
      "fromAddress" => request.from_address,
      "toAddress" => request.to_address
    }

    body =
      case request.slippage_bps do
        nil -> body
        bps when rem(bps, 100) == 0 -> Map.put(body, "slippage", div(bps, 100))
        bps -> Map.put(body, "slippage", bps / 100)
      end

    {:ok, "/api/v1/routes/quote", body}
  rescue
    ArithmeticError -> {:error, :invalid_request}
  end

  defp encode(:xochi, request) do
    quote_request = %QuoteRequest{
      wallet: request.from_address,
      from_chain_id: request.from_chain_id,
      to_chain_id: request.to_chain_id,
      from_token: request.from_token,
      to_token: request.to_token,
      from_amount: request.from_amount,
      recipient_address: request.to_address,
      settlement_preference: "public",
      slippage_bps: request.slippage_bps || 100
    }

    # Worker ingress accepts up to 5000. The pinned Riddler schema for the
    # comparison path accepts up to 500.
    with true <- quote_request.slippage_bps in 1..500,
         true <- canonical_xochi_amount?(request.from_amount),
         true <- is_integer(request.from_chain_id) and is_integer(request.to_chain_id),
         :ok <- Schemas.validate_eth_address(request.to_address),
         :ok <- QuoteRequest.validate(quote_request) do
      {:ok, "/api/intent/quote", Map.put(QuoteRequest.to_json(quote_request), "preview", true)}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp encode(_, _), do: {:error, :invalid_request}

  defp canonical_xochi_amount?(<<first, _::binary>> = amount) when first in ?1..?9,
    do: String.to_integer(amount) <= @max_uint256

  defp canonical_xochi_amount?(_), do: false

  defp post(transport, path, body) do
    case transport.(method: :post, url: path, json: body, redirect: false, retry: false) do
      {:ok, %Req.Response{}} = response -> response
      {:error, _reason} -> {:error, :transport_error}
      _ -> {:error, :invalid_response}
    end
  end

  defp decode(_, _, %Req.Response{status: status}, _)
       when is_integer(status) and status not in 200..299,
       do: {:error, {:http, status}}

  defp decode(provider, request, %Req.Response{status: status, body: body}, observation)
       when status in 200..299 and is_map(body) do
    if execution_material?(body) do
      {:error, :execution_material}
    else
      decode_body(provider, request, body, observation)
    end
  end

  defp decode(_, _, _, _), do: {:error, :invalid_response}

  defp decode_body(
         :trustware,
         request,
         %{"data" => %{"estimate" => %{"fromAmount" => from_amount} = estimate} = data} = body,
         {source, time}
       ) do
    with {:ok, evidence} <- bind_terms(request, @trustware_terms, [body, data, estimate]),
         true <- Request.positive_atoms?(from_amount) do
      validate_estimate(%__MODULE__{
        provider: :trustware,
        request: request,
        term_evidence: evidence,
        expected_atoms: estimate["toAmount"],
        minimum_atoms: estimate["toAmountMin"],
        expected_usd: Economics.usd(estimate["toAmountUsd"]),
        fees: Economics.trustware_fees(estimate),
        advisory_fees: %{},
        observed_at: time,
        observation_source: source,
        freshness: :unknown
      })
    else
      false -> {:error, :invalid_response}
      error -> error
    end
  end

  defp decode_body(
         :xochi,
         _,
         %{"preview" => true, "can_solve" => false, "success" => true} = body,
         {source, time}
       ) do
    with :ok <- validate_expiry(body["expiry"], time) do
      {:error, {:declined, :xochi, decline(body, source, time)}}
    end
  end

  defp decode_body(
         :xochi,
         request,
         %{"preview" => true, "can_solve" => true, "success" => true} = body,
         {source, time}
       ) do
    with :ok <- validate_expiry(body["expiry"], time),
         {:ok, route} <- response_route(body),
         {:ok, settlement_evidence} <- bind_settlement(body, route),
         {:ok, evidence} <- bind_terms(request, @xochi_terms, [body, route]) do
      {fees, advisory_fees} = Economics.xochi_fees(body)

      validate_estimate(%__MODULE__{
        provider: :xochi,
        request: request,
        term_evidence: Map.put(evidence, :settlement_type, settlement_evidence),
        expected_atoms: body["to_amount"],
        minimum_atoms: body["min_to_amount"],
        fees: fees,
        advisory_fees: advisory_fees,
        expiry: body["expiry"],
        observed_at: time,
        observation_source: source,
        freshness: :valid_at_observation
      })
    end
  end

  defp decode_body(:xochi, _, %{"preview" => true}, _), do: {:error, :invalid_response}
  defp decode_body(:xochi, _, _, _), do: {:error, :missing_preview_marker}
  defp decode_body(_, _, _, _), do: {:error, :invalid_response}

  defp decline(body, source, time) do
    category = body["error_category"]
    metadata = %{category: :unknown, observation_source: source, observed_at: time}

    case category do
      "amount_too_small" ->
        metadata
        |> Map.put(:category, category)
        |> put_positive_bound(body, "minimum_amount_usd", :minimum_amount_usd)
        |> put_positive_bound(body, "min_fillable_usd", :min_fillable_usd)

      "amount_too_large" ->
        metadata
        |> Map.put(:category, category)
        |> put_positive_bound(body, "max_order_usd", :max_order_usd)
        |> put_positive_bound(body, "min_fillable_usd", :min_fillable_usd)

      "no_liquidity" ->
        %{metadata | category: category}
        |> put_positive_bound(body, "max_order_usd", :max_order_usd)

      category when category in @decline_categories ->
        %{metadata | category: category}

      _ ->
        metadata
    end
  end

  defp put_positive_bound(metadata, body, key, field) do
    case body[key] do
      value when is_number(value) and value > 0 -> Map.put(metadata, field, value)
      _ -> metadata
    end
  end

  defp validate_expiry(nil, _), do: {:error, :missing_expiry}

  defp validate_expiry(expiry, observed_at) when is_binary(expiry) do
    case DateTime.from_iso8601(expiry) do
      {:ok, time, _offset} ->
        if DateTime.compare(time, observed_at) == :gt, do: :ok, else: {:error, :expired_preview}

      {:error, _} ->
        {:error, :invalid_expiry}
    end
  end

  defp validate_expiry(_, _), do: {:error, :invalid_expiry}

  defp bind_settlement(body, route) do
    keys = ~w(settlement_type settlementType settlement_preference settlementPreference)

    echoes =
      for source <- [body, route],
          key <- keys,
          {:ok, value} <- [Map.fetch(source, key)],
          do: value

    case term_evidence("public", echoes) do
      :mismatch -> {:error, {:unmatched_term, :settlement_type}}
      evidence -> {:ok, evidence}
    end
  end

  defp response_route(%{"route" => route}) when is_map(route), do: {:ok, route}
  defp response_route(%{"route" => _}), do: {:error, :invalid_response}
  defp response_route(_), do: {:ok, %{}}

  defp validate_estimate(%__MODULE__{expected_atoms: output, minimum_atoms: floor} = estimate) do
    with true <- Request.positive_atoms?(output),
         :ok <- validate_minimum(floor, output) do
      {:ok, estimate}
    else
      false -> {:error, :invalid_response}
      error -> error
    end
  end

  defp validate_minimum(nil, _), do: {:error, :missing_minimum}
  defp validate_minimum(0, _), do: {:error, :nonpositive_minimum}

  defp validate_minimum(floor, _) when is_integer(floor) and floor < 0,
    do: {:error, :nonpositive_minimum}

  defp validate_minimum(floor, output) when is_binary(floor) do
    if Regex.match?(~r/\A-?[0-9]{1,78}\z/, floor) do
      minimum = String.to_integer(floor)

      cond do
        minimum <= 0 -> {:error, :nonpositive_minimum}
        minimum > String.to_integer(output) -> {:error, :invalid_minimum}
        true -> :ok
      end
    else
      {:error, :invalid_minimum}
    end
  end

  defp validate_minimum(_, _), do: {:error, :invalid_minimum}

  defp bind_terms(request, fields, sources) do
    Enum.reduce_while(fields, {:ok, %{}}, fn {term, keys}, {:ok, evidence} ->
      echoes =
        for source <- sources, key <- keys, {:ok, value} <- [Map.fetch(source, key)], do: value

      expected = Map.fetch!(request, term)

      case term_evidence(expected, echoes) do
        :mismatch -> {:halt, {:error, {:unmatched_term, term}}}
        evidence_source -> {:cont, {:ok, Map.put(evidence, term, evidence_source)}}
      end
    end)
  end

  defp term_evidence(_expected, []), do: :request_only

  defp term_evidence(expected, echoes) do
    if Enum.all?(echoes, &same_term?(expected, &1)), do: :response_echo, else: :mismatch
  end

  defp same_term?(expected, actual) when is_integer(expected) and is_binary(actual),
    do: Integer.to_string(expected) == actual

  defp same_term?(expected, actual) when is_binary(expected) and is_integer(actual),
    do: expected == Integer.to_string(actual)

  defp same_term?(expected, actual) when is_binary(expected) and is_binary(actual) do
    if Schemas.validate_eth_address(expected) == :ok and
         Schemas.validate_eth_address(actual) == :ok do
      String.downcase(expected) == String.downcase(actual)
    else
      expected == actual
    end
  end

  defp same_term?(expected, actual), do: expected === actual

  defp execution_material?(body) when is_map(body) do
    Enum.any?(body, fn {key, value} ->
      (is_binary(key) and Macro.underscore(key) in @execution_fields) or
        execution_material?(value)
    end)
  end

  defp execution_material?(body) when is_list(body), do: Enum.any?(body, &execution_material?/1)
  defp execution_material?(_), do: false
end
