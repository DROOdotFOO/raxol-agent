defmodule Raxol.Payments.Mandate.Check do
  @moduledoc """
  Select the best Mandate envelope from the Store for a given scope
  and agent wallet.

  Pure module. No state. Reads from `Raxol.Payments.Mandate.Store`.

  ## Selection strategy

  Among the mandates an agent can present for a given scope, returns
  the one with the soonest `expires_at`. This drains short-lived
  envelopes first, leaving longer-lived ones available for later
  calls -- the same heuristic Permit2 callers use for nonce ordering.

  Expired mandates are filtered out. Unsigned mandates can't be in
  the Store in the first place (the Store rejects them in `put/2`).
  """

  alias Raxol.Payments.Mandate
  alias Raxol.Payments.Mandate.{Route, Store}

  @doc """
  Find the soonest-expiring active Mandate that covers `scope` and
  is addressed to `agent_wallet`.

  Reads from the singleton `Raxol.Payments.Mandate.Store`. The Store
  is a singleton (named ETS tables), so there is no `store` argument
  to swap targets -- start exactly one Store per node.
  """
  @spec select_for_scope(Mandate.scope(), String.t()) ::
          {:ok, Mandate.t()} | {:error, :no_mandate}
  def select_for_scope(scope, agent_wallet)
      when is_binary(scope) and is_binary(agent_wallet) do
    now = System.system_time(:second)

    agent_wallet
    |> Store.list_for_agent()
    |> Enum.filter(fn m ->
      is_nil(Mandate.route(m)) and Mandate.covers_scope?(m, scope) and
        not Mandate.expired?(m, now)
    end)
    |> Enum.min_by(& &1.expires_at, fn -> nil end)
    |> case do
      nil -> {:error, :no_mandate}
      %Mandate{} = m -> {:ok, m}
    end
  end

  @doc "Select a verified v2 mandate for an exact route and operation."
  @spec select_for_route(String.t(), String.t(), map(), integer()) ::
          {:ok, Mandate.t()} | {:error, :no_mandate}
  def select_for_route(scope, agent_wallet, route, now \\ System.system_time(:second))

  def select_for_route(scope, agent_wallet, route, now)
      when scope in ["quote", "execute"] and is_binary(agent_wallet) and is_map(route) and
             is_integer(now) do
    agent_wallet
    |> Store.list_for_agent()
    |> Enum.filter(&matches_route?(&1, scope, agent_wallet, route, now))
    |> Enum.min_by(& &1.expires_at, fn -> nil end)
    |> case do
      nil -> {:error, :no_mandate}
      mandate -> {:ok, mandate}
    end
  end

  def select_for_route(_scope, _agent_wallet, _route, _now), do: {:error, :no_mandate}

  defp matches_route?(mandate, scope, agent_wallet, route, now) do
    signed = Mandate.route(mandate)

    is_map(signed) and Route.matches_identity?(signed, route) and
      Mandate.verify(mandate) === :ok and
      mandate.agent_wallet === String.downcase(agent_wallet) and
      Mandate.covers_scope?(mandate, scope) and not Mandate.expired?(mandate, now)
  end
end
