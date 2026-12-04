defmodule Raxol.Payments.FundingPreview do
  @moduledoc """
  Quote-only wallet funding estimates and public Xochi comparisons.

  The caller supplies a transport with the Req request options shown below.
  Supply a plain Req client without signing or auto-payment plugins and
  select the base URL for the provider. Trustware requires a server-held
  `X-API-Key` and screens both submitted wallet addresses.

      transport = fn options -> Req.request(req, options) end
      Raxol.Payments.preview_wallet_funding(:trustware, request, transport)

  The request in the result records the exact corridor supplied by the
  caller. Evidence identifies which terms were echoed on the response.
  The documented Trustware estimate echoes the input amount. Xochi can also
  echo chain IDs in its route and the recipient at the top level. These are
  provider assertions about indicative terms.

  Fee fields retain their original wire names and units. Trustware fee items
  carry their own token metadata. Xochi's `fee_denomination`, when present,
  applies to `fee_breakdown`. Omitted amounts or denominations are unknown.
  A successful estimate requires a positive wire minimum no greater than the
  expected output. The estimate's minimum is indicative.

  Riddler owns route admission, liquidity at the requested size, independent
  pool safety evidence, and compatibility with Xochi-supported ramp pairs.
  The caller must establish those facts separately. After independently
  verified wallet delivery, any later trade needs its own Xochi quote and
  authorization.
  """

  alias Raxol.Payments.FundingPreview.Request
  alias Raxol.Payments.Xochi.Schemas
  alias Raxol.Payments.Xochi.Schemas.QuoteRequest

  @type provider :: :trustware | :xochi
  @type transport :: (keyword() -> {:ok, Req.Response.t()} | {:error, term()})
  @type evidence :: %{atom() => :request_only | :response_echo}
  @type error ::
          :invalid_request
          | :invalid_response
          | :missing_preview_marker
          | :execution_material
          | :no_route
          | :missing_minimum
          | :nonpositive_minimum
          | :invalid_minimum
          | :transport_error
          | {:unmatched_term, atom()}
          | {:http, integer()}

  @enforce_keys [:provider, :request, :term_evidence, :expected_atoms, :minimum_atoms, :fees]
  defstruct @enforce_keys ++ [:expiry, :expected_usd]

  @type t :: %__MODULE__{
          provider: provider(),
          request: Request.t(),
          term_evidence: evidence(),
          expected_atoms: String.t(),
          minimum_atoms: String.t(),
          fees: %{String.t() => term()},
          expiry: String.t() | integer() | nil,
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

  @doc "Send a single estimate request with redirects and retries disabled."
  @spec preview(provider(), Request.t(), transport()) :: result()
  def preview(provider, %Request{} = request, transport) when is_function(transport, 1) do
    with :ok <- Request.validate(request),
         {:ok, path, body} <- encode(provider, request),
         {:ok, response} <- post(transport, path, body) do
      decode(provider, request, response)
    end
  end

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

    with true <- is_integer(request.from_chain_id) and is_integer(request.to_chain_id),
         :ok <- Schemas.validate_eth_address(request.to_address),
         :ok <- QuoteRequest.validate(quote_request) do
      {:ok, "/api/intent/quote", Map.put(QuoteRequest.to_json(quote_request), "preview", true)}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp encode(_, _), do: {:error, :invalid_request}

  defp post(transport, path, body) do
    case transport.(method: :post, url: path, json: body, redirect: false, retry: false) do
      {:ok, %Req.Response{}} = response -> response
      {:error, _reason} -> {:error, :transport_error}
      _ -> {:error, :invalid_response}
    end
  end

  defp decode(:trustware, _, %Req.Response{status: 404, body: %{"code" => "no_route_available"}}),
    do: {:error, :no_route}

  defp decode(_, _, %Req.Response{status: status}) when status not in 200..299,
    do: {:error, {:http, status}}

  defp decode(provider, request, %Req.Response{body: body}) when is_map(body) do
    if execution_material?(body) do
      {:error, :execution_material}
    else
      decode_body(provider, request, body)
    end
  end

  defp decode(_, _, _), do: {:error, :invalid_response}

  defp decode_body(
         :trustware,
         request,
         %{"data" => %{"estimate" => %{"fromAmount" => from_amount} = estimate} = data} = body
       ) do
    with {:ok, evidence} <- bind_terms(request, @trustware_terms, [body, data, estimate]),
         true <- Request.positive_atoms?(from_amount) do
      validate_estimate(%__MODULE__{
        provider: :trustware,
        request: request,
        term_evidence: evidence,
        expected_atoms: estimate["toAmount"],
        minimum_atoms: estimate["toAmountMin"],
        expected_usd: estimate["toAmountUsd"],
        fees: Map.take(estimate, ~w(fees totalFeesUsd))
      })
    else
      false -> {:error, :invalid_response}
      error -> error
    end
  end

  defp decode_body(:xochi, _, %{"preview" => true, "can_solve" => false, "success" => true}),
    do: {:error, :no_route}

  defp decode_body(
         :xochi,
         request,
         %{"preview" => true, "can_solve" => true, "success" => true} = body
       ) do
    with {:ok, route} <- response_route(body),
         {:ok, evidence} <- bind_terms(request, @xochi_terms, [body, route]) do
      validate_estimate(%__MODULE__{
        provider: :xochi,
        request: request,
        term_evidence: evidence,
        expected_atoms: body["to_amount"],
        minimum_atoms: body["min_to_amount"],
        fees: Map.take(body, ~w(xochi_fee xochi_fee_rate fee_breakdown fee_denomination
                           estimated_gas_cost cost_bps gasless_fee)),
        expiry: body["expiry"]
      })
    end
  end

  defp decode_body(:xochi, _, %{"preview" => true}), do: {:error, :invalid_response}
  defp decode_body(:xochi, _, _), do: {:error, :missing_preview_marker}
  defp decode_body(_, _, _), do: {:error, :invalid_response}

  defp response_route(%{"route" => route}) when is_map(route), do: {:ok, route}
  defp response_route(%{"route" => _}), do: {:error, :invalid_response}
  defp response_route(_), do: {:ok, %{}}

  defp validate_estimate(%__MODULE__{expected_atoms: output, minimum_atoms: floor} = estimate) do
    with true <- Request.positive_atoms?(output),
         :ok <- validate_minimum(floor, output),
         true <- is_nil(estimate.expected_usd) or is_binary(estimate.expected_usd),
         true <-
           is_nil(estimate.expiry) or is_binary(estimate.expiry) or is_integer(estimate.expiry) do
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
