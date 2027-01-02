defmodule Raxol.Payments.Mandate.RoutePayout do
  @moduledoc """
  Checks a selected executable quote against a live v2 mandate. Callers must
  supply settlement terms verified against a public execution binding. This
  module has no HTTP response decoder.

  Amounts and deductions are integers in the exact signed destination asset's
  base units. The fee list must account for every payout deduction. Fees already
  included in the quoted amounts are recorded but are not subtracted again.
  """

  alias Raxol.Payments.Mandate
  alias Raxol.Payments.Mandate.Route

  @doc "Recheck the executable payout for this mandate and quote ID."
  @spec validate(Mandate.t(), map(), String.t(), integer()) :: :ok | {:error, term()}
  def validate(mandate, terms, quote_id, now) when is_integer(now) do
    with signed when is_map(signed) <- Mandate.route(mandate),
         :ok <- Mandate.verify(mandate),
         true <- Mandate.covers_scope?(mandate, "execute"),
         false <- Mandate.expired?(mandate, now),
         :ok <- validate_binding(terms, quote_id, signed, now),
         {:ok, expected, guaranteed} <- net_amounts(terms) do
      assert_bounds(expected, guaranteed, signed, terms.enforced_min_net_out)
    else
      {:error, _} = error -> error
      _ -> {:error, :inactive_route_mandate}
    end
  end

  def validate(_mandate, _terms, _quote_id, _now), do: {:error, :invalid_executable_quote_binding}

  defp validate_binding(
         %{quote_id: quote_id, expires_at: expiry, route: route},
         quote_id,
         signed,
         now
       )
       when is_binary(quote_id) and quote_id != "" and is_integer(expiry) and expiry > now do
    if Route.matches_identity?(signed, route),
      do: :ok,
      else: {:error, :quote_route_mismatch}
  end

  defp validate_binding(_terms, _quote_id, _signed, _now),
    do: {:error, :invalid_executable_quote_binding}

  defp net_amounts(
         %{
           expected_out: expected,
           guaranteed_out: guaranteed,
           payout_fees: fees,
           enforced_min_net_out: enforced
         } = terms
       )
       when is_integer(expected) and is_integer(guaranteed) and is_list(fees) and
              is_integer(enforced) do
    deductions =
      Enum.reduce_while(fees, {:ok, 0}, fn fee, {:ok, sum} ->
        case deduction(fee, terms.route) do
          {:ok, amount} -> {:cont, {:ok, sum + amount}}
          :error -> {:halt, {:error, :invalid_payout_fee}}
        end
      end)

    with {:ok, deducted} <- deductions, do: {:ok, expected - deducted, guaranteed - deducted}
  end

  defp net_amounts(_terms), do: {:error, :missing_executable_payout_terms}

  defp deduction(%{network: network, asset: asset, amount: amount, included: included}, route)
       when is_integer(amount) and amount >= 0 and is_boolean(included) do
    if network === route["dest_network"] and asset === route["dest_asset"],
      do: {:ok, if(included, do: 0, else: amount)},
      else: :error
  end

  defp deduction(_fee, _route), do: :error

  defp assert_bounds(expected, guaranteed, signed, enforced) do
    floor = signed["min_net_out"]
    factor = 10_000 - signed["max_slippage_bps"]

    if expected >= guaranteed and guaranteed > 0 and guaranteed >= floor and
         10_000 * guaranteed >= factor * expected and
         enforced === guaranteed,
       do: :ok,
       else: {:error, :insufficient_guaranteed_net_payout}
  end
end
