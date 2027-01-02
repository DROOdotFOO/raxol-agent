defmodule Raxol.Payments.Xochi.Schemas.QuoteResponse do
  @moduledoc """
  A Xochi quote: the intent and quote ids to sign and execute, the delivered
  amount and fee, and the EIP-712 data or pull authorization the wallet signs.
  `can_solve` is false when no solver can fill the request.
  """
  import Raxol.Payments.Xochi.Schemas, only: [pick: 2]

  @enforce_keys [:intent_id, :quote_id]
  defstruct [
    :intent_id,
    :quote_id,
    :to_amount,
    :min_to_amount,
    :xochi_fee,
    :xochi_fee_rate,
    :estimated_gas_cost,
    :expiry,
    :eip712_data,
    :pull_authorization,
    :deposit_address,
    :deposit_attestation,
    :deposit_deadline,
    :payment_method,
    :sale,
    :error,
    can_solve: false,
    gasless: false,
    gasless_fee: nil,
    settlement_options: []
  ]

  @type t :: %__MODULE__{
          intent_id: String.t(),
          quote_id: String.t(),
          can_solve: boolean(),
          to_amount: String.t() | number() | nil,
          min_to_amount: String.t() | number() | nil,
          xochi_fee: String.t() | nil,
          xochi_fee_rate: String.t() | nil,
          estimated_gas_cost: String.t() | nil,
          expiry: term() | nil,
          gasless: boolean(),
          gasless_fee: String.t() | nil,
          eip712_data: map() | nil,
          pull_authorization: map() | nil,
          deposit_address: String.t() | nil,
          deposit_attestation: String.t() | nil,
          deposit_deadline: integer() | nil,
          sale: map() | nil,
          payment_method: String.t() | nil,
          settlement_options: [map()],
          error: String.t() | nil
        }

  @doc """
  A deposit-route quote: a non-EVM (Tron/Solana) origin with no gasless pull,
  so the quote carries a `deposit_address` the payer sends funds to (verify the
  `deposit_attestation` first) instead of EIP-712 typed data to sign.
  """
  @spec deposit_route?(t()) :: boolean()
  def deposit_route?(%__MODULE__{deposit_address: a}) when is_binary(a) and a != "", do: true
  def deposit_route?(_), do: false

  # The worker answers snake_case with `eip712`; simulators answer camelCase
  # with `eip712Data`. Both are read.
  @spec from_json(map()) :: t()
  def from_json(json) do
    %__MODULE__{
      intent_id: pick(json, ["intent_id", "intentId"]),
      quote_id: pick(json, ["quote_id", "quoteId"]),
      can_solve: pick(json, ["can_solve", "canSolve"]) || false,
      to_amount: pick(json, ["to_amount", "toAmount"]),
      min_to_amount: pick(json, ["min_to_amount", "minToAmount"]),
      xochi_fee: pick(json, ["xochi_fee", "xochiFee"]) || legacy_fee(json["fee"]),
      xochi_fee_rate: pick(json, ["xochi_fee_rate", "xochiFeeRate"]),
      estimated_gas_cost:
        pick(json, ["estimated_gas_cost", "estimatedGasCost", "estimated_gas_cost_usd"]),
      expiry: pick(json, ["expiry", "expires_at"]),
      gasless: pick(json, ["gasless"]) || false,
      gasless_fee: pick(json, ["gasless_fee", "gaslessFee"]),
      eip712_data: pick(json, ["eip712", "eip712Data"]),
      pull_authorization: pick(json, ["pull_authorization", "pullAuthorization"]),
      deposit_address: pick(json, ["deposit_address", "depositAddress"]),
      deposit_attestation: pick(json, ["deposit_attestation", "depositAttestation"]),
      deposit_deadline: pick(json, ["deposit_deadline", "depositDeadline"]),
      sale: sale(json),
      payment_method: pick(json, ["payment_method", "paymentMethod"]),
      settlement_options: pick(json, ["settlement_options", "settlementOptions"]) || [],
      error: pick(json, ["error", "reason"])
    }
  end

  defp legacy_fee(%{"fee_amount" => amount}), do: amount
  defp legacy_fee(_), do: nil

  # The opt-in profile recognizes one Worker contract. Unknown fields (including
  # extra deductions and conflicting aliases) must not disappear during parsing.
  @standard_fields ~w(success can_solve intent_id quote_id from_amount to_amount min_to_amount
    quote_kind execution_order payment_method expected_to_amount guaranteed_to_amount
    delivery min_sale_proceeds recipient_address gasless settlement route expires_at expiry
    expiry_basis eip712 pull_authorization claim_info settlement_options stream_topic
    estimated_gas_cost market_impact route_cost xochi_fee xochi_fee_rate cost_bps
    fee_breakdown fee_denomination)

  defp standard_wire?(%{"route" => route, "min_sale_proceeds" => proceeds} = json)
       when is_map(route) and is_map(proceeds) do
    Map.get(json, "success", true) == true and map_size(proceeds) == 4 and
      Map.keys(route) --
        ~w(from_chain_id to_chain_id settlement_type settlement expected_fill_seconds) == [] and
      Map.keys(json) -- @standard_fields == []
  end

  defp standard_wire?(_), do: false

  # Preserve the presence of sale markers, even null or malformed ones.
  # Only the producer's canonical shape can pass long-tail validation.
  defp sale(json) do
    route = json["route"]
    markers = ~w(execution_order executionOrder min_sale_proceeds minSaleProceeds)

    if Enum.any?(markers, &Map.has_key?(json, &1)) or
         json["settlement"] == "liquidate_then_pay" or
         (is_map(route) and route["settlement"] == "liquidate_then_pay") do
      json
      |> Map.take(~w(quote_kind execution_order min_sale_proceeds guaranteed_to_amount
                     expected_to_amount delivery from_amount recipient_address gasless
                     route expires_at settlement fee_breakdown fee_denomination))
      |> Map.put("standard_wire", standard_wire?(json))
    end
  end
end
