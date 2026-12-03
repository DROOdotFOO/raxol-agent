defmodule Raxol.Payments.LedgerJournalTest do
  use ExUnit.Case, async: false

  alias Raxol.Payments.{Ledger, SpendingPolicy}

  @moduletag :tmp_dir

  setup do
    old_deployment = Application.fetch_env(:raxol_payments, :deployment)
    old_identity = Application.fetch_env(:raxol_payments, :peer_ledger_id)
    Application.put_env(:raxol_payments, :deployment, :production)

    on_exit(fn ->
      restore_env(:deployment, old_deployment)
      restore_env(:peer_ledger_id, old_identity)
    end)

    :ok
  end

  test "a reopened ledger restores debits and the indexed release is applied once", %{
    tmp_dir: tmp
  } do
    path = Path.join(tmp, "accounting")
    amount = Decimal.new(2)
    policy = %{SpendingPolicy.unrestricted() | lifetime_max: amount}
    agent = "peer-agent"
    maker = {:peer_cashout, agent}
    {:ok, id} = Ledger.provision(path, [])
    Application.put_env(:raxol_payments, :peer_ledger_id, id)
    opts = [journal: {path, id}]

    {:ok, ledger} = Ledger.start_link(opts)
    assert :ok = Ledger.try_peer_spend(ledger, agent, amount, policy, %{}, "onramp")
    assert :ok = Ledger.try_peer_spend(ledger, maker, amount, policy, %{}, "maker")
    assert :ok = GenServer.stop(ledger)

    {:ok, ledger} = Ledger.start_link(opts)

    assert {:over_limit, :lifetime} =
             Ledger.try_peer_spend(ledger, agent, amount, policy, %{}, "other")

    assert {:over_limit, :lifetime} =
             Ledger.try_peer_spend(ledger, maker, amount, policy, %{}, "other")

    assert Ledger.peer_reserved?(ledger, agent, "onramp")
    assert :released = Ledger.release_peer_spend(ledger, agent, "onramp")
    assert :ok = Ledger.forget_peer_spend(ledger, maker, "maker")
    assert :ok = GenServer.stop(ledger)

    {:ok, ledger} = Ledger.start_link(opts)
    assert :noop = Ledger.release_peer_spend(ledger, agent, "onramp")
    assert :noop = Ledger.release_peer_spend(ledger, maker, "maker")
    assert Decimal.equal?(Ledger.get_totals(ledger, agent, policy).lifetime, 0)
    assert Decimal.equal?(Ledger.get_totals(ledger, maker, policy).lifetime, amount)
    assert :ok = GenServer.stop(ledger)
  end

  test "production refuses absent or replacement history and loads authoritative debits", %{
    tmp_dir: tmp
  } do
    path = Path.join(tmp, "original")
    replacement = Path.join(tmp, "replacement")
    agent = "peer-agent"
    amount = Decimal.new(2)
    policy = %{SpendingPolicy.unrestricted() | lifetime_max: amount}

    debit = %{agent_id: agent, amount: amount, timestamp_ms: 0, currency: "USDC", metadata: %{}}
    assert {:ok, id} = Ledger.provision(path, [debit])
    assert {:error, :eexist} = Ledger.provision(path, [])
    assert {:ok, other} = Ledger.provision(replacement, [])
    Application.put_env(:raxol_payments, :peer_ledger_id, id)

    assert {:error, :ledger_history_unavailable} =
             GenServer.start(Ledger, journal: {replacement, id})

    assert {:error, :ledger_history_unavailable} =
             GenServer.start(Ledger, journal: {Path.join(tmp, "missing"), id})

    {:ok, original} = Ledger.start_link(journal: {path, id})
    assert {:error, :ledger_history_unavailable} = GenServer.start(Ledger, journal: {path, id})

    assert {:over_limit, :lifetime} =
             Ledger.try_peer_spend(original, agent, amount, policy, %{}, "new")

    {:ok, unrelated} = Ledger.start_link(journal: {replacement, other})
    {:ok, ephemeral} = Ledger.start_link()

    for ledger <- [unrelated, ephemeral] do
      refute Ledger.peer_ready?(ledger, agent)

      assert {:over_limit, :ledger_history_unavailable} =
               Ledger.try_peer_spend(ledger, agent, amount, policy, %{}, "new")

      assert {:error, :ledger_history_unavailable} =
               Ledger.release_peer_spend(ledger, agent, "old")

      assert :ok = GenServer.stop(ledger)
    end

    assert :ok = GenServer.stop(original)
  end

  defp restore_env(key, {:ok, value}), do: Application.put_env(:raxol_payments, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:raxol_payments, key)
end
