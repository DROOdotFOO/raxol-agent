defmodule Raxol.Payments.Mandate.RouteIssuer do
  @moduledoc """
  Trusted local interface for a human-approved offline route mandate. The host
  supplies an authorized wallet and stores the credential locally. This module
  is not an Agent Action and does not return an envelope.
  """

  alias Raxol.Payments.Mandate
  alias Raxol.Payments.Mandate.{Route, RouteRecipient, Store}

  @doc "Sign and store an approved v2 route locally, returning its offline status."
  @spec issue(map(), map(), module()) :: {:ok, map()} | {:error, term()}
  def issue(claims, route, wallet) do
    with :ok <- allow_issuance(route),
         attrs <- Map.put(claims, :human_wallet, wallet.address()),
         {:ok, mandate} <- build_mandate(attrs, route),
         {:ok, signed} <- Mandate.sign(mandate, wallet),
         :ok <- Store.put(signed) do
      {:ok, %{version: 2, status: :offline_only, envelope_hash: signed.envelope_hash}}
    end
  end

  defp allow_issuance(%{} = route) do
    with :ok <- Route.check_recipient_policy(route) do
      if Application.get_env(:raxol_payments, :route_mandate_issuance, false) == true,
        do: :ok,
        else: {:error, :route_mandate_issuance_disabled}
    end
  end

  defp allow_issuance(_), do: {:error, :invalid_route}

  defp build_mandate(attrs, route) do
    with {:ok, route} <- encode_recipient(route),
         :ok <- validate_route_fields(route),
         {:ok, base} <- Mandate.build(attrs),
         {_domain, _types, message} <- Mandate.typed_data(base),
         {:ok, mandate} <- Mandate.build_route(Map.merge(route, Route.wire_message(message))) do
      if Mandate.expired?(mandate), do: {:error, :route_mandate_expired}, else: {:ok, mandate}
    end
  end

  defp validate_route_fields(route) do
    if Route.valid_fields?(route), do: :ok, else: {:error, :invalid_route}
  end

  defp encode_recipient(%{"dest_network" => network, "recipient_mode" => mode} = route)
       when mode in ["0", "1", "2"] and not is_map_key(route, "recipient") do
    {address, route} = Map.pop(route, "recipient_address")

    with {:ok, recipient} <- RouteRecipient.encode(network, String.to_integer(mode), address) do
      {:ok, Map.put_new(route, "recipient", recipient)}
    end
  end

  defp encode_recipient(_route), do: {:error, :invalid_route}
end
