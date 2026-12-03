defmodule Raxol.Payments.Ramp.CompositionTest do
  use ExUnit.Case, async: false
  alias Raxol.Payments.{Checkpoint, Failure, Ledger, Ramp, Ramps, SpendingPolicy}
  alias Raxol.Payments.Ramp.Composition
  alias Raxol.Payments.Test.ExecuteXochiIntentCase, as: XochiFixture

  alias Raxol.Payments.Xochi.{ReadTokenStore, SettlementState}

  @usdc "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913"
  @arb "0xaf88d065e77c8cc2239327c5edb3a432268e5831"
  @recipient "0x1111111111111111111111111111111111111111"

  defmodule Wallet do
    def address, do: "0x1111111111111111111111111111111111111111"
  end

  # In-memory leg ports exercise orchestration independently of provider I/O.
  # Their operation records survive the caller, just like the production ports.
  defmodule CompletedOnramp do
    def reconcile(_, _operation), do: {:ok, :completed}
  end

  defmodule MemoryPeer do
    def run(_, _, %{result: :clean_denial}), do: {:error, :approval_required}

    def run(operation, _, context) do
      send(self(), {:peer, :approve, operation})
      :ok = Checkpoint.put_new(context.checkpoint, "memory_peer:" <> operation, %{})
      result(context)
    end

    def resume(operation, context) do
      send(self(), {:peer, :resume, operation})
      result(context)
    end

    def status(operation, context) do
      send(self(), {:peer, :status, operation})
      result(context)
    end

    defp result(%{result: :unknown}), do: {:error, :in_doubt}
    defp result(context), do: {:ok, context.snapshot}
  end

  defmodule MemoryRoute do
    def run(params, context) do
      send(self(), {:xochi_execute, params, Map.keys(context)})

      :ok =
        Checkpoint.put_new(context.checkpoint, context.idempotency_key, %{intent_id: "route_1"})

      {:ok, %{intent_id: "route_1", status: "processing"}}
    end
  end

  defmodule InterruptedRoute do
    def run(_, context) do
      :ok =
        Checkpoint.put_new(context.checkpoint, context.idempotency_key, %{intent_id: "route_1"})

      raise "interrupted"
    end
  end

  defmodule MemoryPoll do
    def run(params, _) do
      send(self(), {:xochi_poll, params.intent_id})

      {:ok,
       %{
         intent_id: params.intent_id,
         status: "completed",
         terminal: true,
         settlement_confirmed: true,
         settlement_chain_id: 8453,
         settlement_type: "public"
       }}
    end
  end

  defmodule RefundedPoll do
    def run(_, _), do: {:error, Failure.from({:settlement, :refunded, nil})}
  end

  defmodule UnconfirmedPoll do
    def run(params, _),
      do:
        {:ok,
         %{
           intent_id: params.intent_id,
           status: "completed",
           settlement_confirmed: false,
           settlement_chain_id: 8453,
           settlement_type: "public"
         }}
  end

  defmodule InterruptedCheckpoint do
    alias Checkpoint.ETS

    defdelegate fetch(table, key), to: ETS
    defdelegate sweep_expired(table, now), to: ETS
    defdelegate delete(table, key), to: ETS

    def put_new(table, key, record) do
      if record[:composition] && Process.get(:interrupt_child) == :before do
        Process.exit(self(), :kill)
      end

      result = ETS.put_new(table, key, record)

      if record[:composition] && Process.get(:interrupt_child) == :after do
        Process.exit(self(), :kill)
      end

      result
    end

    def put(table, "ramp_composition:" <> _ = key, %{xochi: %{state: :completed}} = record) do
      if Process.get(:interrupt_delivery, false), do: Process.exit(self(), :kill)
      ETS.put(table, key, record)
    end

    def put(table, key, record) do
      if record[:phase] == :dispatched and Process.get(:interrupt_onramp, false) do
        Process.exit(self(), :kill)
      end

      :ok = ETS.put(table, key, record)

      if Process.get(:interrupt_composition, false) and
           String.starts_with?(key, "ramp_composition:") do
        Process.exit(self(), :kill)
      end

      :ok
    end
  end

  defp setup_plan(direction) do
    money = %{
      "atomic" => "500000",
      "asset" => %{
        "kind" => "crypto",
        "chain_id" => "eip155:8453",
        "asset_id" => @usdc,
        "decimals" => 6
      }
    }

    preview = %Ramp.Preview{operation_id: "peer_1", pay: money, receive: money}
    intent = %Ramp.Intent{direction: direction, recipient: @recipient}

    route =
      if direction == "onramp" do
        %{
          from_chain_id: 8453,
          from_token: @usdc,
          to_chain_id: 42_161,
          to_token: @arb,
          settlement: "public",
          recipient_address: @recipient,
          min_to_amount: "400000"
        }
      else
        %{
          from_chain_id: 42_161,
          from_token: @arb,
          to_chain_id: 8453,
          to_token: @usdc,
          settlement: "public",
          recipient_address: @recipient,
          min_to_amount: "500000"
        }
      end

    plan = %{
      direction: direction,
      peer_operation: "peer_1",
      route: route,
      atomic: "500000",
      decimals: 6,
      peer_atomic: "500000",
      recipient: @recipient
    }

    context = %{
      checkpoint: Checkpoint.ETS.new(),
      peer_api: MemoryPeer,
      execute_api: MemoryRoute,
      poll_api: MemoryPoll,
      peer_approval: %{},
      peer_context: %{
        preview: preview,
        intent: intent,
        snapshot: %Ramp.Snapshot{
          operation_id: "peer_1",
          peer: %{"state" => "completed", "payout_state" => "released"}
        }
      },
      xochi_context: %{
        wallet: Wallet,
        policy: SpendingPolicy.unrestricted(),
        on_confirm: fn _, target ->
          send(self(), {:approval, target})
          :approve
        end,
        xochi_config: %{
          base_url: "https://xochi.test",
          req_options: [plug: {Req.Test, __MODULE__}]
        }
      }
    }

    {plan, context}
  end

  test "held or pending Peer cannot even quote the post-route" do
    {plan, c} = setup_plan("onramp")
    assert {:ok, _} = Composition.create("c", plan, c)
    assert {:error, :leg_not_ready} = Composition.advance("c", :xochi, :approve, c)

    held =
      put_in(c.peer_context.snapshot.peer, %{"state" => "completed", "payout_state" => "held"})

    assert {:ok, %{peer: %{state: :pending}}} = Composition.advance("c", :peer, :approve, held)
    assert {:error, :leg_not_ready} = Composition.advance("c", :xochi, :approve, c)
    assert {:ok, _} = Composition.advance("c", :peer, :status, c)
    assert {:ok, _} = Composition.advance("c", :xochi, :approve, c)
    assert_received {:approval, "xochi"}
    assert_received {:xochi_execute, %{amount: "0.500000"}, _}
  end

  test "onramp partial success retries a fresh Xochi quote only and inspects real HTTP payloads" do
    {plan, c} = setup_plan("onramp")
    c = Map.drop(c, [:execute_api, :poll_api])

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(self(), {:quote_payload, Jason.decode!(body)})
      Req.Test.json(conn, %{can_solve: false, reason: "insufficient_liquidity"})
    end)

    assert {:ok, _} = Composition.create("c", plan, c)
    assert {:ok, _} = Composition.advance("c", :peer, :approve, c)
    assert_received {:peer, :approve, "peer_1"}

    assert {:ok, %{state: :partial_success, peer: %{state: :completed}, xochi: %{state: :failed}}} =
             Composition.advance("c", :xochi, :approve, c)

    assert_received {:quote_payload, payload}
    assert payload["from_amount"] == "500000"
    assert payload["from_chain_id"] == 8453
    refute Enum.any?(Map.keys(payload), &String.contains?(&1, "peer"))

    assert Map.keys(payload) --
             ~w(deadline gasless wallet from_chain_id to_chain_id from_token to_token from_amount slippage_bps trust_score settlement_preference recipient_address stealth_spending_pub_key stealth_viewing_pub_key swap_kind output_amount max_from_amount) ==
             []

    refute "peer_1" in Map.values(payload)

    assert {:ok, %{peer: %{state: :completed}, xochi: %{attempt: 2}}} =
             Composition.advance("c", :xochi, :approve, c)

    assert_received {:quote_payload, _}
    refute_received {:peer, _, _}
    assert {:ok, record} = Checkpoint.fetch(c.checkpoint, "ramp_composition:c")
    refute Map.has_key?(record, :state)
  end

  test "offramp Peer failure retains prerequisite and recovers only Peer" do
    {plan, c} = setup_plan("offramp")
    assert {:ok, _} = Composition.create("c", plan, c)
    assert {:error, :leg_not_ready} = Composition.advance("c", :peer, :approve, c)
    assert {:ok, _} = Composition.advance("c", :xochi, :approve, c)
    assert {:error, :leg_not_ready} = Composition.advance("c", :peer, :approve, c)

    assert {:ok, %{xochi: %{state: :pending}}} =
             Composition.advance("c", :xochi, :status, %{c | poll_api: UnconfirmedPoll})

    assert {:error, :leg_not_ready} = Composition.advance("c", :peer, :approve, c)
    assert {:ok, %{xochi: %{state: :completed}}} = Composition.advance("c", :xochi, :status, c)
    failed = put_in(c.peer_context[:result], :unknown)

    assert {:ok, %{state: :partial_success, xochi: %{state: :completed}}} =
             Composition.advance("c", :peer, :approve, failed)

    assert {:error, :leg_not_ready} = Composition.advance("c", :xochi, :approve, c)
    assert {:ok, %{state: :completed}} = Composition.advance("c", :peer, :resume, c)
    assert_received {:peer, :resume, "peer_1"}
    assert_received {:xochi_execute, _, _}
    refute_received {:xochi_execute, _, _}
  end

  test "interrupted route confirmation allows fresh consent without dispatching" do
    {plan, c} = setup_plan("offramp")
    assert {:ok, _} = Composition.create("c", plan, c)
    owner = self()

    interrupted =
      put_in(c.xochi_context.on_confirm, fn _, _ ->
        send(owner, :prompting)

        receive do
          :continue -> :approve
        end
      end)

    {pid, ref} = spawn_monitor(fn -> Composition.advance("c", :xochi, :approve, interrupted) end)
    assert_receive :prompting
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    assert {:ok, %{xochi: %{state: :ready, attempt: 0}}} = Composition.status("c", c)

    assert {:ok, %{xochi: %{state: :pending, attempt: 1}}} =
             Composition.advance("c", :xochi, :approve, c)

    assert_received {:approval, "xochi"}
    assert_received {:xochi_execute, _, _}
  end

  test "built-in handoffs recover only when the child proves no dispatch" do
    for {direction, leg, adapter} <- [
          {"offramp", :xochi, :execute_api},
          {"onramp", :peer, :peer_api}
        ] do
      {plan, c} = setup_plan(direction)
      {_, table} = c.checkpoint
      adapters = if leg == :xochi, do: [adapter, :poll_api], else: [adapter]
      c = c |> Map.drop(adapters) |> Map.put(:checkpoint, {InterruptedCheckpoint, table})
      assert {:ok, _} = Composition.create("c", plan, c)

      {pid, ref} =
        spawn_monitor(fn ->
          Process.put(:interrupt_composition, true)
          Composition.advance("c", leg, :approve, c)
        end)

      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      assert {:ok, unsure} = Composition.status("c", c)
      assert unsure[leg].state == :in_doubt
      assert {:error, :leg_not_ready} = Composition.advance("c", leg, :approve, c)
      assert {:ok, recovered} = Composition.advance("c", leg, :status, c)
      assert recovered[leg].state == :ready
    end
  end

  for expiry <- [:before_confirmation, :during_confirmation, :interrupted_confirmation] do
    test "an expired unstarted Peer leg can be replaced after #{expiry}" do
      {plan, context} = setup_plan("onramp")
      clock = start_supervised!({Agent, fn -> ~U[2026-11-16 12:00:00Z] end})
      ledger = start_supervised!({Ledger, []})
      peer = peer_fixture(clock, ledger, self(), context.checkpoint)
      first = fresh_peer_preview(peer)
      plan = %{plan | peer_operation: first.operation_id, peer_atomic: first.receive["atomic"]}
      context = Map.delete(context, :peer_api)
      initial = reviewed_peer(context, peer, first, "first")
      assert {:ok, _} = Composition.create("c", plan, initial)
      expiry = unquote(expiry)

      assert {:ok, %{peer: %{state: :replacement_required}}} =
               expire_unstarted(initial, clock, expiry)

      refute_received {:widget, _}
      assert Decimal.equal?(Ledger.get_totals(ledger, peer.agent_id, peer.policy).lifetime, 0)

      assert {:error, :quote_expired} =
               Ramps.status(
                 first.operation_id,
                 Map.put(initial.peer_context, :checkpoint, context.checkpoint)
               )

      fresh = fresh_peer_preview(peer)
      next = reviewed_peer(context, peer, fresh, "replacement")
      wrong = put_in(next.peer_context.agent_id, "other")

      assert {:error, :reconcile_required} =
               Composition.retry_peer("c", fresh.operation_id, wrong)

      assert {:ok, %{peer: %{state: :ready}, peer_history: [%{state: :replacement_required}]}} =
               Composition.retry_peer("c", fresh.operation_id, next)

      refute_received :peer_consent
      assert {:ok, %{peer: %{state: :in_doubt}}} = Composition.advance("c", :peer, :approve, next)
      assert_received :peer_consent
      assert_received {:widget, :intent_signaling}
    end
  end

  for offset <- [0, 1] do
    test "an inspection-only Peer leg with net offset #{offset} requires a fresh exact-fiat approval" do
      {plan, context} = setup_plan("onramp")
      context = Map.delete(context, :peer_api)
      clock = start_supervised!({Agent, fn -> ~U[2026-11-16 12:00:00Z] end})
      ledger = start_supervised!({Ledger, []})

      token = peer_fixture(clock, ledger, self(), context.checkpoint, unquote(offset))
      inspected = fresh_peer_preview(token)

      plan = %{
        plan
        | peer_operation: inspected.operation_id,
          peer_atomic: inspected.receive["atomic"]
      }

      initial = reviewed_peer(context, token, inspected, "inspection")
      assert {:ok, _} = Composition.create("c", plan, initial)

      assert {:ok, %{peer: %{state: :replacement_required}}} =
               Composition.advance("c", :peer, :approve, initial)

      assert {:error, :fresh_quote_required} = Ramps.status(inspected.operation_id, token)
      refute_received :peer_consent
      refute_received {:widget, _}
      assert Decimal.equal?(Ledger.get_totals(ledger, token.agent_id, token.policy).lifetime, 0)

      fiat = peer_fixture(clock, ledger, self(), context.checkpoint)
      fresh = fresh_peer_preview(fiat)
      next = reviewed_peer(context, fiat, fresh, "fresh")
      approve_replacement(unquote(offset), plan, fresh, next)
      assert_received :peer_consent
      assert_received {:widget, :intent_signaling}
      refute_received {:widget, _}
      assert Decimal.equal?(Ledger.get_totals(ledger, fiat.agent_id, fiat.policy).lifetime, 100)
    end
  end

  defp approve_replacement(0, _plan, fresh, context) do
    assert {:ok, %{peer: %{state: :ready}, peer_history: [%{state: :replacement_required}]}} =
             Composition.retry_peer("c", fresh.operation_id, context)

    assert {:ok, %{peer: %{state: :in_doubt}}} =
             Composition.advance("c", :peer, :approve, context)
  end

  defp approve_replacement(1, plan, fresh, context) do
    assert {:error, :reconcile_required} =
             Composition.retry_peer("c", fresh.operation_id, context)

    assert {:ok, %{peer: %{state: :replacement_required}}} = Composition.status("c", context)

    restarted = %{plan | peer_operation: fresh.operation_id, peer_atomic: fresh.receive["atomic"]}
    assert {:ok, %{peer: %{state: :ready}}} = Composition.create("fresh", restarted, context)

    assert {:ok, %{peer: %{state: :in_doubt}}} =
             Composition.advance("fresh", :peer, :approve, context)
  end

  defp expire_unstarted(context, clock, :before_confirmation) do
    Agent.update(clock, &DateTime.add(&1, 61))
    Composition.advance("c", :peer, :status, context)
  end

  defp expire_unstarted(context, clock, :during_confirmation) do
    delayed =
      put_in(context.peer_context.on_confirm, fn _, _ ->
        Agent.update(clock, &DateTime.add(&1, 61))
        :approve
      end)

    Composition.advance("c", :peer, :approve, delayed)
  end

  defp expire_unstarted(context, clock, :interrupted_confirmation) do
    interrupted =
      put_in(context.peer_context.on_confirm, fn _, _ -> Process.exit(self(), :kill) end)

    {pid, ref} = spawn_monitor(fn -> Composition.advance("c", :peer, :approve, interrupted) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    Agent.update(clock, &DateTime.add(&1, 61))
    Composition.advance("c", :peer, :status, context)
  end

  test "completed Peer status can finish index retirement on the original ledger" do
    {plan, context} = setup_plan("onramp")
    clock = start_supervised!({Agent, fn -> ~U[2026-11-16 12:00:00Z] end})
    ledger = start_supervised!({Ledger, []})
    other = start_supervised!(Supervisor.child_spec({Ledger, []}, id: :replacement_ledger))
    peer = peer_fixture(clock, ledger, self(), context.checkpoint)
    preview = fresh_peer_preview(peer)
    plan = %{plan | peer_operation: preview.operation_id, peer_atomic: preview.receive["atomic"]}
    c = reviewed_peer(Map.delete(context, :peer_api), peer, preview, "first")
    assert {:ok, _} = Composition.create("c", plan, c)
    assert {:ok, _} = Composition.advance("c", :peer, :approve, c)
    assert_received {:widget, :intent_signaling}

    {:ok, %{action_ref: ref}} =
      Checkpoint.fetch(c.checkpoint, "peer_onramp:" <> preview.operation_id)

    done = put_in(c.peer_context[:onramp_reader], {CompletedOnramp, nil})

    assert {:ok, %{peer: %{state: :completed}}} =
             Composition.advance("c", :peer, :status, put_in(done.peer_context.ledger, other))

    assert Ledger.peer_reserved?(ledger, peer.agent_id, ref)
    assert {:ok, %{peer: %{state: :completed}}} = Composition.advance("c", :peer, :status, done)
    refute Ledger.peer_reserved?(ledger, peer.agent_id, ref)
    assert Decimal.equal?(Ledger.get_totals(ledger, peer.agent_id, peer.policy).lifetime, 100)
    assert {:error, :leg_not_ready} = Composition.advance("c", :peer, :approve, done)
    refute_received {:widget, _}
  end

  @tag :tmp_dir
  test "a production route refuses an invalid ledger before consent and can retry", %{
    tmp_dir: tmp
  } do
    {plan, context} = setup_plan("offramp")
    ephemeral = start_supervised!({Ledger, []})
    path = Path.join(tmp, "budget")
    {:ok, identity} = Ledger.provision(path, [])
    configure_production(identity)
    {:ok, durable} = Ledger.start_link(journal: {path, identity})
    c = built_in_route(context, ephemeral, fn -> 0 end, &successful_route/1)

    assert {:ok, _} = Composition.create("c", plan, c)
    assert {:error, :ledger_history_unavailable} = Composition.advance("c", :xochi, :approve, c)
    assert {:ok, %{xochi: %{state: :ready, attempt: 0}}} = Composition.status("c", c)
    refute_received {:approval, "xochi"}
    refute_received {:quote_body, _}

    fixed = put_in(c.xochi_context.ledger, durable)
    denied = put_in(fixed.xochi_context.on_confirm, fn _, _ -> :deny end)

    assert {:ok, %{xochi: %{state: :failed, receipt: %{failure_code: :approval_required}}}} =
             Composition.advance("c", :xochi, :approve, denied)

    assert Decimal.equal?(route_total(fixed), 0)

    assert {:ok, %{xochi: %{state: :pending, attempt: 2}}} =
             Composition.advance("c", :xochi, :approve, fixed)

    assert Decimal.equal?(route_total(fixed), Decimal.new("0.5"))
    assert :ok = GenServer.stop(durable)
  end

  test "built-in execution rejects a custom poll adapter before requesting consent" do
    {plan, context} = setup_plan("offramp")
    c = Map.delete(context, :execute_api)
    assert {:ok, _} = Composition.create("c", plan, c)
    assert {:error, :unsupported_route_adapters} = Composition.advance("c", :xochi, :approve, c)
    assert {:ok, %{xochi: %{attempt: 0, state: :ready}}} = Composition.status("c", c)
    refute_received {:approval, "xochi"}
    refute_received {:xochi_poll, _}
  end

  defp configure_production(identity) do
    for {key, value} <- [deployment: :production, peer_ledger_id: identity] do
      previous = Application.fetch_env(:raxol_payments, key)
      Application.put_env(:raxol_payments, key, value)

      on_exit(fn -> restore_env(key, previous) end)
    end
  end

  defp restore_env(key, {:ok, original}), do: Application.put_env(:raxol_payments, key, original)
  defp restore_env(key, :error), do: Application.delete_env(:raxol_payments, key)

  for reason <- [:expiry, :historical_consent] do
    test "an undispatched Peer debit is released on #{reason} before a fresh leg can be approved" do
      {plan, context} = setup_plan("onramp")
      {_, table} = context.checkpoint
      store = {InterruptedCheckpoint, table}
      clock = start_supervised!({Agent, fn -> ~U[2026-11-16 12:00:00Z] end})
      ledger = start_supervised!({Ledger, []})
      owner = self()
      peer = peer_fixture(clock, ledger, owner, store)
      first = fresh_peer_preview(peer)
      plan = %{plan | peer_operation: first.operation_id, peer_atomic: first.receive["atomic"]}
      context = context |> Map.delete(:peer_api) |> Map.put(:checkpoint, store)
      initial = reviewed_peer(context, peer, first, "first")
      assert {:ok, _} = Composition.create("c", plan, initial)

      {pid, ref} =
        spawn_monitor(fn ->
          Process.put(:interrupt_onramp, true)
          Composition.advance("c", :peer, :approve, initial)
        end)

      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      assert_received :peer_consent
      refute_received {:widget, _}
      assert Decimal.equal?(Ledger.get_totals(ledger, peer.agent_id, peer.policy).lifetime, 100)

      expected = retire_undispatched_quote(unquote(reason), clock, store, first.operation_id)

      assert {:ok, %{peer: %{state: :replacement_required}}} =
               Composition.advance("c", :peer, :status, initial)

      assert {:error, ^expected} = Ramps.status(first.operation_id, peer)

      assert Decimal.equal?(Ledger.get_totals(ledger, peer.agent_id, peer.policy).lifetime, 0)
      assert {:error, :leg_not_ready} = Composition.advance("c", :peer, :approve, initial)

      fresh = fresh_peer_preview(peer)
      next = reviewed_peer(context, peer, fresh, "fresh")
      wrong = put_in(next.peer_context.agent_id, "other")

      assert {:error, :reconcile_required} =
               Composition.retry_peer("c", fresh.operation_id, wrong)

      assert {:ok, %{peer: %{state: :ready}, peer_history: [%{state: :replacement_required}]}} =
               Composition.retry_peer("c", fresh.operation_id, next)

      refute_received :peer_consent
      assert {:ok, %{peer: %{state: :in_doubt}}} = Composition.advance("c", :peer, :approve, next)
      assert_received :peer_consent
      assert_received {:widget, :intent_signaling}
      assert Decimal.equal?(Ledger.get_totals(ledger, peer.agent_id, peer.policy).lifetime, 100)

      assert {:error, :reconcile_required} =
               Composition.retry_peer("c", first.operation_id, initial)
    end
  end

  defp retire_undispatched_quote(:expiry, clock, _store, _operation) do
    Agent.update(clock, &DateTime.add(&1, 61))
    :quote_expired
  end

  defp retire_undispatched_quote(:historical_consent, _clock, store, operation) do
    key = "peer_onramp:" <> operation
    assert {:ok, record} = Checkpoint.fetch(store, key)
    assert :ok = Checkpoint.put(store, key, Map.delete(record, :validated_consent))
    :fresh_quote_required
  end

  test "built-in route releases an interrupted pre-submit debit against its original ledger" do
    {plan, context} = setup_plan("offramp")
    ledger = start_supervised!({Ledger, []})
    other = start_supervised!(Supervisor.child_spec({Ledger, []}, id: :replacement_ledger))
    c = built_in_route(context, ledger, fn -> 0 end, &successful_route/1)

    assert {:ok, _} = Composition.create("c", plan, c)
    interrupt_route(c, :before)
    assert Decimal.equal?(route_total(c), Decimal.new("0.5"))

    assert {:ok, %{xochi: %{state: :in_doubt}}} =
             Composition.advance("c", :xochi, :status, put_in(c.xochi_context.ledger, other))

    assert {:ok, %{xochi: %{state: :ready}}} = Composition.advance("c", :xochi, :status, c)
    assert Decimal.equal?(route_total(c), 0)

    assert {:ok, %{xochi: %{state: :pending, attempt: 2}}} =
             Composition.advance("c", :xochi, :approve, c)

    assert Decimal.equal?(route_total(c), Decimal.new("0.5"))
  end

  test "retained route can reconcile without the companion owner row, even after expiry sweeps" do
    {plan, context} = setup_plan("offramp")
    ledger = start_supervised!({Ledger, []})
    clock = start_supervised!({Agent, fn -> 0 end})
    owner = self()

    c =
      built_in_route(context, ledger, fn -> Agent.get(clock, & &1) end, fn conn ->
        case conn.request_path do
          "/api/intent/quote" ->
            XochiFixture.serve_quote(conn, to_amount: "500000")

          "/api/intent/execute" ->
            flunk("submission must not be replayed")

          _ ->
            send(owner, :owner_view_polled)

            conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_resp(404, "{}")
        end
      end)

    assert {:ok, _} = Composition.create("c", plan, c)
    interrupt_route(c, :after)
    assert Decimal.equal?(route_total(c), Decimal.new("0.5"))

    attempt = Checkpoint.derive_key(["ramp-route", "c", 1])

    assert {:ok, %{deadline: deadline, intent_id: intent_id}} =
             Checkpoint.fetch(c.checkpoint, attempt)

    after_expiry = deadline + 90_000
    Agent.update(clock, fn _ -> after_expiry end)
    assert :ok = Checkpoint.sweep_expired(c.checkpoint, after_expiry)

    wrong = put_in(c.xochi_context.agent_id, "other")
    assert {:ok, %{xochi: %{state: :in_doubt}}} = Composition.advance("c", :xochi, :status, wrong)
    refute_received :owner_view_polled

    assert {:ok,
            %{
              xochi: %{
                state: :failed,
                operation: ^intent_id,
                receipt: %{failure_code: :never_dispatched}
              }
            }} =
             Composition.advance("c", :xochi, :status, c)

    assert_received :owner_view_polled
    assert Decimal.equal?(route_total(c), 0)

    assert {:ok, %{xochi: %{state: :failed}}} = Composition.advance("c", :xochi, :status, c)
    refute_received :owner_view_polled
    assert Decimal.equal?(route_total(c), 0)
  end

  test "retained route polls with its private read capability after sweep and refunds once" do
    {plan, context} = setup_plan("offramp")
    ledger = start_supervised!({Ledger, []})
    clock = start_supervised!({Agent, fn -> 0 end})
    token = String.duplicate("C", 43)

    c =
      built_in_route(context, ledger, fn -> Agent.get(clock, & &1) end, fn conn ->
        case conn.request_path do
          "/api/intent/quote" ->
            XochiFixture.serve_quote(conn, to_amount: "500000")

          "/api/intent/execute" ->
            Req.Test.json(conn, %{
              "success" => true,
              "intentId" => "int_1",
              "status" => "executing",
              "readToken" => token
            })

          _ ->
            assert Plug.Conn.get_req_header(conn, "x-xochi-read-token") == [token]
            send(self(), :polled_owner_view)

            Req.Test.json(conn, %{
              "intent_id" => "int_1",
              "status" => "refunded",
              "refund_reason" => "synthetic provider note"
            })
        end
      end)

    assert {:ok, _} = Composition.create("c", plan, c)
    assert {:ok, %{xochi: %{state: :pending}}} = Composition.advance("c", :xochi, :approve, c)
    assert Decimal.equal?(route_total(c), Decimal.new("0.5"))

    attempt = Checkpoint.derive_key(["ramp-route", "c", 1])

    assert {:ok, %{deadline: deadline, intent_id: "int_1"}} =
             Checkpoint.fetch(c.checkpoint, attempt)

    after_expiry = deadline + 90_000
    Agent.update(clock, fn _ -> after_expiry end)
    Checkpoint.sweep_expired(c.checkpoint, after_expiry)

    assert {:ok, %{xochi: %{state: :failed, receipt: %{failure_code: :refunded}}}} =
             Composition.advance("c", :xochi, :status, c)

    assert_received :polled_owner_view
    assert {:ok, %{status: :refunded} = proof} = terminal_proof(c)
    assert map_size(proof) == 1

    # A restored terminal row from the prior version can replay without
    # another provider request and is compacted before it is retained again.
    old_return = {:error, Failure.from({:settlement, :refunded, "synthetic note"})}

    :ok =
      SettlementState.commit_terminal(
        c.checkpoint,
        "https://xochi.test",
        "agent:route-agent",
        "int_1",
        %{status: :refunded, return: old_return},
        after_expiry,
        retain: true
      )

    assert {:ok, %{xochi: %{state: :failed}}} = Composition.advance("c", :xochi, :status, c)
    refute_received :polled_owner_view
    assert {:ok, ^proof} = terminal_proof(c)
    assert Decimal.equal?(route_total(c), 0)
  end

  @tag :tmp_dir
  test "delivered funds unlock the sibling while terminal accounting survives ledger reopen", %{
    tmp_dir: tmp
  } do
    {plan, context} = setup_plan("offramp")
    path = Path.join(tmp, "accounting")
    {:ok, identity} = Ledger.provision(path, [])
    opts = [journal: {path, identity}]
    {:ok, ledger} = Ledger.start_link(opts)
    provider = start_supervised!({Agent, fn -> "settling" end})
    token = String.duplicate("C", 43)

    c =
      built_in_route(
        context,
        ledger,
        fn -> Process.get(:receipt_now, 0) end,
        delivery_fixture(provider, token)
      )

    assert {:ok, _} = Composition.create("c", plan, c)
    assert {:ok, %{xochi: %{state: :pending}}} = Composition.advance("c", :xochi, :approve, c)
    assert_received :route_dispatched

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.put(:interrupt_delivery, true)
        Composition.advance("c", :xochi, :status, c)
      end)

    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    assert {:ok, %{xochi: %{state: :in_doubt}}} = Composition.status("c", c)
    assert {:error, :leg_not_ready} = Composition.advance("c", :peer, :approve, c)

    attempt = Checkpoint.derive_key(["ramp-route", "c", 1])
    assert {:ok, %{deadline: deadline}} = Checkpoint.fetch(c.checkpoint, attempt)
    assert Ledger.peer_reserved?(ledger, "route-agent", attempt)

    :ok = GenServer.stop(ledger)
    {:ok, restored} = Ledger.start_link(opts)
    recovered = put_in(c.xochi_context.ledger, restored)
    Process.put(:receipt_now, deadline + 90_000)
    assert :ok = Checkpoint.sweep_expired(c.checkpoint, deadline + 90_000)
    Agent.update(provider, fn _ -> "missing" end)

    expected = %{
      settlement_confirmed: true,
      legs_withheld: false,
      settlement_type: "public",
      settlement_chain_id: 8453
    }

    assert {:ok, %{xochi: %{state: :completed, accounting_pending: true, delivery: ^expected}}} =
             Composition.advance("c", :xochi, :status, recovered)

    assert_received {:owner_poll, "missing"}
    assert :error = terminal_proof(recovered)
    assert Ledger.peer_reserved?(restored, "route-agent", attempt)
    assert Decimal.equal?(route_total(recovered), Decimal.new("0.5"))

    assert {:ok, %{peer: %{state: :completed}}} =
             Composition.advance("c", :peer, :approve, recovered)

    assert_received {:peer, :approve, _}

    assert {:ok, %{xochi: %{state: :completed, accounting_pending: true, delivery: ^expected}}} =
             Composition.advance("c", :xochi, :status, recovered)

    assert_received {:owner_poll, "missing"}
    assert Ledger.peer_reserved?(restored, "route-agent", attempt)

    Agent.update(provider, fn _ -> "completed" end)

    assert {:ok,
            %{
              state: :completed,
              xochi: %{
                state: :completed,
                accounting_pending: false,
                delivery: ^expected,
                receipt: %{
                  settlement_chain_id: 8453,
                  settlement_type: "public",
                  settlement_confirmed: true
                }
              }
            }} =
             Composition.advance("c", :xochi, :status, recovered)

    assert_received {:owner_poll, "completed"}
    refute Ledger.peer_reserved?(restored, "route-agent", attempt)
    assert Decimal.equal?(route_total(recovered), Decimal.new("0.5"))

    assert {:ok, %{status: :completed, settlement_type: nil} = proof} =
             terminal_proof(recovered)

    assert Map.keys(proof) |> Enum.sort() ==
             Enum.sort([
               :status,
               :settlement_type,
               :settlement_confirmed,
               :settlement_chain_id,
               :legs_withheld
             ])

    assert ReadTokenStore.fetch(
             recovered.checkpoint,
             "https://xochi.test",
             "agent:route-agent",
             "int_1",
             0
           ) == nil

    assert {:error, :leg_not_ready} = Composition.advance("c", :xochi, :status, recovered)
    assert {:error, :leg_not_ready} = Composition.advance("c", :xochi, :approve, recovered)
    assert {:error, :leg_not_ready} = Composition.advance("c", :peer, :approve, recovered)
    refute_received :route_dispatched
    assert :ok = GenServer.stop(restored)
  end

  test "ordinary provider expiry retains the charge and does not permit route retry" do
    {plan, context} = setup_plan("offramp")
    ledger = start_supervised!({Ledger, []})
    provider = start_supervised!({Agent, fn -> "expired" end})

    c =
      built_in_route(
        context,
        ledger,
        fn -> 0 end,
        delivery_fixture(provider, String.duplicate("C", 43))
      )

    assert {:ok, _} = Composition.create("c", plan, c)
    assert {:ok, %{xochi: %{state: :pending}}} = Composition.advance("c", :xochi, :approve, c)
    assert_received :route_dispatched

    assert {:ok, %{xochi: %{state: :failed, receipt: %{failure_code: :expired}}}} =
             Composition.advance("c", :xochi, :status, c)

    assert {:error, :leg_not_ready} = Composition.advance("c", :xochi, :approve, c)
    assert {:error, :leg_not_ready} = Composition.advance("c", :peer, :approve, c)
    assert Decimal.equal?(route_total(c), Decimal.new("0.5"))
    assert {:ok, %{status: :expired}} = terminal_proof(c)
    refute_received :route_dispatched
  end

  for {first, next} <- [
        {{"public", nil}, {"stealth", 8453}},
        {{nil, 8453}, {"public", 42_161}}
      ] do
    test "separate partial facts cannot establish Base delivery #{inspect(first)}" do
      {plan, context} = setup_plan("offramp")
      ledger = start_supervised!({Ledger, []})
      provider = start_supervised!({Agent, fn -> unquote(Macro.escape(first)) end})

      c =
        built_in_route(
          context,
          ledger,
          fn -> 0 end,
          delivery_fixture(provider, String.duplicate("C", 43))
        )

      assert {:ok, _} = Composition.create("c", plan, c)
      assert {:ok, _} = Composition.advance("c", :xochi, :approve, c)
      assert {:ok, %{xochi: %{state: :pending}}} = Composition.advance("c", :xochi, :status, c)

      Agent.update(provider, fn _ -> unquote(Macro.escape(next)) end)
      assert {:ok, %{xochi: %{state: :pending}}} = Composition.advance("c", :xochi, :status, c)
      assert {:error, :leg_not_ready} = Composition.advance("c", :peer, :approve, c)

      Agent.update(provider, fn _ -> "settling" end)

      assert {:ok,
              %{
                xochi: %{
                  state: :completed,
                  delivery: %{settlement_type: "public", settlement_chain_id: 8453}
                }
              }} =
               Composition.advance("c", :xochi, :status, c)

      Agent.update(provider, fn _ -> unquote(Macro.escape(next)) end)

      assert {:ok,
              %{
                xochi: %{
                  state: :completed,
                  delivery: %{settlement_type: "public", settlement_chain_id: 8453}
                }
              }} =
               Composition.advance("c", :xochi, :status, c)
    end
  end

  for {terminal, failure, interrupt_first, total} <- [
        {"expired", :expired, true, "0.5"},
        {"refunded", :refunded, true, "0"},
        {"refunded", :refunded, false, "0"}
      ] do
    test "delivery survives #{terminal} and replay (initial interruption: #{interrupt_first})" do
      {plan, context} = setup_plan("offramp")
      ledger = start_supervised!({Ledger, []})
      provider = start_supervised!({Agent, fn -> "settling" end})

      c =
        built_in_route(
          context,
          ledger,
          fn -> 0 end,
          delivery_fixture(provider, String.duplicate("C", 43))
        )

      assert {:ok, _} = Composition.create("c", plan, c)
      assert {:ok, _} = Composition.advance("c", :xochi, :approve, c)
      assert_received :route_dispatched

      if unquote(interrupt_first) do
        interrupt_delivery_status(c)
        assert {:ok, %{xochi: %{state: :in_doubt}}} = Composition.status("c", c)
      else
        assert {:ok, %{xochi: %{state: :completed}}} =
                 Composition.advance("c", :xochi, :status, c)
      end

      Agent.update(provider, fn _ -> unquote(terminal) end)
      interrupt_delivery_status(c)
      assert Decimal.equal?(route_total(c), Decimal.new(unquote(total)))

      assert {:ok,
              %{
                xochi: %{
                  state: :completed,
                  accounting_pending: false,
                  delivery: %{settlement_type: "public", settlement_chain_id: 8453},
                  receipt: %{failure_code: unquote(failure)}
                }
              }} = Composition.advance("c", :xochi, :status, c)

      assert Decimal.equal?(route_total(c), Decimal.new(unquote(total)))
      assert {:error, :leg_not_ready} = Composition.advance("c", :xochi, :approve, c)
      assert {:ok, %{peer: %{state: :completed}}} = Composition.advance("c", :peer, :approve, c)
      refute_received :route_dispatched
    end
  end

  defp interrupt_delivery_status(context) do
    {pid, monitor} =
      spawn_monitor(fn ->
        Process.put(:interrupt_delivery, true)
        Composition.advance("c", :xochi, :status, context)
      end)

    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
  end

  test "legacy child-only delivery without provenance cannot authorize either leg" do
    {plan, context} = setup_plan("offramp")
    ledger = start_supervised!({Ledger, []})
    provider = start_supervised!({Agent, fn -> "settling" end})

    c =
      built_in_route(
        context,
        ledger,
        fn -> 0 end,
        delivery_fixture(provider, String.duplicate("C", 43))
      )

    assert {:ok, _} = Composition.create("c", plan, c)
    assert {:ok, _} = Composition.advance("c", :xochi, :approve, c)
    interrupt_delivery_status(c)

    ref = Checkpoint.derive_key(["ramp-route", "c", 1])

    key =
      Checkpoint.derive_key([
        :xochi_delivery,
        "https://xochi.test",
        "agent:route-agent",
        ref,
        "int_1"
      ])

    assert {:ok, %{proven_observation: old_facts}} = Checkpoint.fetch(c.checkpoint, key)
    :ok = Checkpoint.put(c.checkpoint, key, old_facts)
    Agent.update(provider, fn _ -> "refunded" end)

    assert {:ok,
            %{
              xochi: %{
                state: :failed,
                receipt: %{delivery_unverified: true, failure_code: :refunded}
              }
            }} =
             Composition.advance("c", :xochi, :status, c)

    assert Decimal.equal?(route_total(c), 0)
    assert {:error, :leg_not_ready} = Composition.advance("c", :xochi, :approve, c)
    assert {:error, :leg_not_ready} = Composition.advance("c", :peer, :approve, c)
  end

  test "omitted Xochi settlement submits stealth and requires a matching delivery" do
    {plan, context} = setup_plan("onramp")

    route =
      plan.route
      |> Map.delete(:settlement)
      |> Map.put(:recipient_meta_address, XochiFixture.recipient_meta())

    plan = %{plan | route: route}
    ledger = start_supervised!({Ledger, []})
    provider = start_supervised!({Agent, fn -> {"public", 42_161} end})
    delivery = delivery_fixture(provider, String.duplicate("C", 43))

    c =
      built_in_route(context, ledger, fn -> 0 end, fn conn ->
        case conn.request_path do
          "/api/intent/execute" ->
            Req.Test.json(conn, %{
              "success" => true,
              "intentId" => "int_1",
              "status" => "executing",
              "stealthAddress" => "0xstealth",
              "readToken" => String.duplicate("C", 43)
            })

          _ ->
            delivery.(conn)
        end
      end)

    assert {:ok, _} = Composition.create("c", plan, c)
    assert {:ok, %{peer: %{state: :completed}}} = Composition.advance("c", :peer, :approve, c)
    assert {:ok, %{xochi: %{state: :pending}}} = Composition.advance("c", :xochi, :approve, c)
    assert_received {:quote_body, %{"settlement_preference" => "stealth"}}
    assert {:ok, %{xochi: %{state: :pending}}} = Composition.advance("c", :xochi, :status, c)

    Agent.update(provider, fn _ -> {"stealth", 42_161} end)

    assert {:ok, %{xochi: %{state: :completed, delivery: %{settlement_type: "stealth"}}}} =
             Composition.advance("c", :xochi, :status, c)
  end

  for existing <- [:missing, :unversioned] do
    test "indexed historical completion reverifies with #{existing} child evidence" do
      {plan, context} = setup_plan("offramp")
      ledger = start_supervised!({Ledger, []})
      provider = start_supervised!({Agent, fn -> "settling" end})

      c =
        built_in_route(
          context,
          ledger,
          fn -> 0 end,
          delivery_fixture(provider, nil)
        )

      assert {:ok, _} = Composition.create("c", plan, c)
      assert {:ok, _} = Composition.advance("c", :xochi, :approve, c)
      assert {:ok, %{xochi: %{delivery: prior}}} = Composition.advance("c", :xochi, :status, c)
      assert_received :route_dispatched
      Agent.update(provider, fn _ -> "completed" end)

      assert {:ok, %{xochi: %{accounting_pending: false}}} =
               Composition.advance("c", :xochi, :status, c)

      key = "ramp_composition:c"
      {:ok, parent} = Checkpoint.fetch(c.checkpoint, key)

      legacy =
        update_in(
          parent.xochi,
          &(&1 |> Map.delete(:delivery_verified) |> Map.put(:accounting_pending, false))
        )

      :ok = Checkpoint.put(c.checkpoint, key, legacy)
      ref = Checkpoint.derive_key(["ramp-route", "c", 1])

      observation_key =
        Checkpoint.derive_key([
          :xochi_delivery,
          "https://xochi.test",
          "agent:route-agent",
          ref,
          "int_1"
        ])

      if unquote(existing) == :missing do
        :ok = Checkpoint.delete(c.checkpoint, observation_key)
      else
        :ok = Checkpoint.put(c.checkpoint, observation_key, %{observation: prior})
      end

      assert {:ok, terminal_before} = terminal_proof(c)

      assert {:error, :leg_not_ready} = Composition.advance("c", :peer, :approve, c)
      assert {:error, :leg_not_ready} = Composition.advance("c", :xochi, :approve, c)

      Agent.update(provider, fn _ -> {"public", nil} end)
      assert {:ok, %{xochi: %{state: :completed}}} = Composition.advance("c", :xochi, :status, c)
      assert_received {:owner_poll, {"public", nil}}
      assert {:error, :leg_not_ready} = Composition.advance("c", :peer, :approve, c)

      Agent.update(provider, fn _ -> {"stealth", 8453} end)
      assert {:ok, %{xochi: %{state: :completed}}} = Composition.advance("c", :xochi, :status, c)
      assert {:error, :leg_not_ready} = Composition.advance("c", :peer, :approve, c)

      Agent.update(provider, fn _ -> "settling" end)

      assert {:ok, %{xochi: %{state: :completed, delivery: ^prior}}} =
               Composition.advance("c", :xochi, :status, c)

      assert {:ok, ^terminal_before} = terminal_proof(c)
      assert {:error, :leg_not_ready} = Composition.advance("c", :xochi, :status, c)
      assert {:ok, %{peer: %{state: :completed}}} = Composition.advance("c", :peer, :approve, c)
      assert {:error, :leg_not_ready} = Composition.advance("c", :peer, :approve, c)
      assert Decimal.equal?(route_total(c), Decimal.new("0.5"))
      refute_received :route_dispatched
    end
  end

  test "pre-marker completion waits for bound owner evidence and preserves started sibling status" do
    {plan, context} = setup_plan("offramp")
    ledger = start_supervised!({Ledger, []})
    provider = start_supervised!({Agent, fn -> {"public", nil} end})
    c = built_in_route(context, ledger, fn -> 0 end, delivery_fixture(provider, nil))
    assert {:ok, _} = Composition.create("c", plan, c)
    {:ok, parent} = Checkpoint.fetch(c.checkpoint, "ramp_composition:c")

    receipt = %{
      intent_id: "int_1",
      status: "completed",
      settlement_confirmed: true,
      settlement_chain_id: 8453,
      settlement_type: "public"
    }

    # The integrated-base writer kept exactly these leg fields.
    legacy = %{
      parent
      | xochi: %{state: :completed, operation: "int_1", receipt: receipt, attempt: 1}
    }

    :ok = Checkpoint.put(c.checkpoint, "ramp_composition:c", legacy)

    assert {:error, :delivery_verification_required} =
             Composition.advance("c", :peer, :approve, c)

    assert {:error, :delivery_verification_required} =
             Composition.advance("c", :xochi, :status, c)

    refute_received {:owner_poll, _}

    started = put_in(legacy.peer.state, :pending)
    :ok = Checkpoint.put(c.checkpoint, "ramp_composition:started", started)

    assert {:ok, %{peer: %{state: :completed}}} =
             Composition.advance("started", :peer, :status, c)

    assert_received {:peer, :status, "peer_1"}

    ref = Checkpoint.derive_key(["ramp-route", "c", 1])

    :ok =
      Checkpoint.put(c.checkpoint, ref, %{
        intent_id: "int_1",
        status: :in_flight,
        summary: receipt
      })

    :ok =
      SettlementState.bind(
        c.checkpoint,
        "https://xochi.test",
        "agent:route-agent",
        "int_1",
        nil,
        0,
        dispatch_key: ref
      )

    assert {:error, :delivery_verification_required} =
             Composition.advance("c", :xochi, :status, c)

    assert_received {:owner_poll, {"public", nil}}

    assert {:error, :delivery_verification_required} =
             Composition.advance("c", :peer, :approve, c)

    Agent.update(provider, fn _ -> "settling" end)

    assert {:ok, %{xochi: %{state: :completed, delivery: %{settlement_chain_id: 8453}}}} =
             Composition.advance("c", :xochi, :status, c)

    assert {:error, :leg_not_ready} = Composition.advance("c", :xochi, :status, c)
    assert {:ok, %{peer: %{state: :completed}}} = Composition.advance("c", :peer, :approve, c)
    refute_received :route_dispatched
  end

  defp delivery_fixture(provider, token) do
    fn conn ->
      case conn.request_path do
        "/api/intent/quote" ->
          XochiFixture.serve_quote(conn, to_amount: "500000")

        "/api/intent/execute" ->
          send(self(), :route_dispatched)

          Req.Test.json(conn, %{
            "success" => true,
            "intentId" => "int_1",
            "status" => "executing",
            "readToken" => token
          })

        _ ->
          status = Agent.get(provider, & &1)
          assert Plug.Conn.get_req_header(conn, "x-xochi-read-token") == List.wrap(token)
          send(self(), {:owner_poll, status})

          delivery_response(conn, status)
      end
    end
  end

  defp delivery_response(conn, {type, chain}) do
    Req.Test.json(conn, %{
      "intent_id" => "int_1",
      "status" => "settling",
      "settlement_type" => type,
      "settlement_chain_id" => chain,
      "settlement_confirmed" => true
    })
  end

  defp delivery_response(conn, "missing") do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(404, "{}")
  end

  defp delivery_response(conn, "settling") do
    Req.Test.json(conn, %{
      "intent_id" => "int_1",
      "status" => "settling",
      "settlement_type" => "public",
      "settlement_chain_id" => 8453,
      "settlement_confirmed" => true
    })
  end

  defp delivery_response(conn, status),
    do:
      Req.Test.json(conn, %{
        "intent_id" => "int_1",
        "status" => status,
        "substatus_message" => "synthetic note"
      })

  defp terminal_proof(c),
    do:
      SettlementState.terminal(
        c.checkpoint,
        "https://xochi.test",
        "agent:route-agent",
        "int_1",
        0
      )

  defp interrupt_route(context, point) do
    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:interrupt_child, point)
        Composition.advance("c", :xochi, :approve, context)
      end)

    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end

  defp built_in_route(context, ledger, clock, plug) do
    {_, table} = context.checkpoint

    xochi =
      Map.merge(context.xochi_context, %{
        ledger: ledger,
        agent_id: "route-agent",
        wallet: XochiFixture.SpyWallet,
        clock: clock,
        policy: XochiFixture.policy(%{lifetime_max: Decimal.new("0.5")}),
        xochi_config: %{XochiFixture.config() | req_options: [plug: plug]}
      })

    context
    |> Map.drop([:execute_api, :poll_api])
    |> Map.merge(%{checkpoint: {InterruptedCheckpoint, table}, xochi_context: xochi})
  end

  defp route_total(%{xochi_context: xochi}),
    do: Ledger.get_totals(xochi.ledger, xochi.agent_id, xochi.policy).lifetime

  defp successful_route(%{request_path: "/api/intent/quote"} = conn),
    do: XochiFixture.serve_quote(conn, to_amount: "500000")

  defp successful_route(conn),
    do: Req.Test.json(conn, %{"success" => true, "intentId" => "int_1", "status" => "executing"})

  defp reviewed_peer(context, peer, preview, command) do
    Map.merge(context, %{
      peer_context: Map.put(peer, :preview, preview),
      peer_approval: %{
        quote_id: preview.quote_id,
        command: %{expected_revision: "0", idempotency_key: command}
      }
    })
  end

  defp fresh_peer_preview(peer) do
    {:ok, [offer]} = Ramps.discover(peer.intent, peer)
    {:ok, preview} = Ramps.preview(peer.intent, offer.offer_id, offer.capability_revision, peer)
    preview
  end

  defp peer_fixture(clock, ledger, owner, checkpoint, token_offset \\ nil) do
    fixture = Path.expand("../../../fixtures/ramp/peer_quote_v3.json", __DIR__)
    body = fixture |> File.read!() |> Jason.decode!()
    {body, net} = quote_for_side(body, token_offset)
    orchestrator = body["responseObject"]["orchestratorAddress"]
    fiat = %{"kind" => "fiat", "currency" => "USD", "decimals" => 2}

    crypto = %{
      "kind" => "crypto",
      "chain_id" => "eip155:8453",
      "asset_id" => @usdc,
      "symbol" => "USDC",
      "decimals" => 6
    }

    intent = %Ramp.Intent{
      contract_version: "ramp/1",
      kind: "intent",
      direction: "onramp",
      recipient: @recipient,
      fiat: fiat,
      crypto: crypto,
      exact:
        if(net,
          do: %{"side" => "crypto", "money" => %{"asset" => crypto, "atomic" => net}},
          else: %{"side" => "fiat", "money" => %{"asset" => fiat, "atomic" => "10000"}}
        )
    }

    %{
      ledger: ledger,
      policy: SpendingPolicy.unrestricted(),
      agent_id: "onramp-agent",
      intent: intent,
      user: @recipient,
      orchestrator: orchestrator,
      interaction_ready: true,
      ready_rails: ["revolut"],
      checkpoint: checkpoint,
      now: fn -> Agent.get(clock, & &1) end,
      on_confirm: fn _, _ ->
        send(owner, :peer_consent)
        :approve
      end,
      widget: fn stage, _, _ ->
        send(owner, {:widget, stage})
        :pending
      end,
      req_options: [plug: fn conn -> peer_quote(conn, clock, body) end]
    }
  end

  defp quote_for_side(body, nil), do: {body, nil}

  defp quote_for_side(body, offset) do
    net = Integer.to_string(99_000_000 + offset)
    gross = Integer.to_string(100_000_000 + offset)
    path = ["responseObject", "platformQuotes", Access.at(0), "bestQuote"]

    updated =
      body
      |> put_in(path ++ ["tokenAmount"], net)
      |> put_in(path ++ ["intent", "amount"], gross)

    {updated, net}
  end

  defp peer_quote(conn, clock, body) do
    now = Agent.get(clock, & &1)
    expiry = now |> DateTime.add(60) |> DateTime.to_iso8601()

    body =
      body
      |> put_in(["responseObject", "quoteExpiresAt"], expiry)
      |> put_in(
        ["responseObject", "platformQuotes", Access.at(0), "bestQuote", "intent", "toAddress"],
        @recipient
      )

    conn
    |> Plug.Conn.put_resp_header("date", Calendar.strftime(now, "%a, %d %b %Y %H:%M:%S GMT"))
    |> Req.Test.json(body)
  end

  test "interrupted route reconciles original reference without execution or approval" do
    {plan, c} = setup_plan("offramp")
    assert {:ok, _} = Composition.create("c", plan, c)

    assert {:ok, %{xochi: %{state: :in_doubt}}} =
             Composition.advance("c", :xochi, :approve, %{c | execute_api: InterruptedRoute})

    assert_received {:approval, "xochi"}
    assert {:error, :leg_not_ready} = Composition.advance("c", :xochi, :approve, c)

    assert {:ok, %{xochi: %{operation: "route_1", state: :completed}}} =
             Composition.advance("c", :xochi, :status, c)

    assert_received {:xochi_poll, "route_1"}
    refute_received {:approval, _}
    refute_received {:xochi_execute, _, _}
  end

  test "refunded route allows separate new approval, denial sends nothing" do
    {plan, c} = setup_plan("offramp")
    assert {:ok, _} = Composition.create("c", plan, c)
    assert {:ok, _} = Composition.advance("c", :xochi, :approve, c)

    assert {:ok, %{xochi: %{state: :failed}}} =
             Composition.advance("c", :xochi, :status, %{c | poll_api: RefundedPoll})

    assert_received {:xochi_execute, _, _}
    denied = put_in(c.xochi_context.on_confirm, fn _, _ -> :deny end)
    assert {:ok, %{xochi: %{state: :failed}}} = Composition.advance("c", :xochi, :approve, denied)
    refute_received {:xochi_execute, _, _}
    assert {:ok, %{xochi: %{attempt: 3}}} = Composition.advance("c", :xochi, :approve, c)
    assert_received {:xochi_execute, _, _}
  end

  test "reject wrong settlement, underfunding, mismatched wallet, and extra plan data" do
    {plan, c} = setup_plan("offramp")

    for invalid <- [
          put_in(plan.route.settlement, "stealth"),
          put_in(plan.route.min_to_amount, "499999"),
          %{plan | recipient: "other"},
          %{plan | atomic: "0.5"},
          Map.put(plan, :extra, "unsupported")
        ] do
      assert {:error, :invalid_plan_or_exists} = Composition.create("c", invalid, c)
    end

    assert {:ok, _} = Composition.create("c", plan, c)
    changed = put_in(c.peer_context.preview.pay["atomic"], "600000")
    assert {:error, :leg_not_ready} = Composition.advance("c", :xochi, :approve, changed)
  end

  test "clean Peer denial keeps the leg ready for explicit approval" do
    {plan, c} = setup_plan("onramp")
    assert {:ok, _} = Composition.create("c", plan, c)
    denied = put_in(c.peer_context[:result], :clean_denial)

    assert {:ok, %{peer: %{state: :ready}}} = Composition.advance("c", :peer, :approve, denied)
    refute_received {:peer, :approve, _}
    assert {:ok, %{peer: %{state: :completed}}} = Composition.advance("c", :peer, :approve, c)
    assert_received {:peer, :approve, "peer_1"}
  end

  test "mixed terminal Peer result is partial success and cannot be resubmitted" do
    {plan, c} = setup_plan("offramp")
    assert {:ok, _} = Composition.create("c", plan, c)
    assert {:ok, _} = Composition.advance("c", :xochi, :approve, c)
    assert {:ok, _} = Composition.advance("c", :xochi, :status, c)

    split = %{
      "settlement" => "base_usdc",
      "filled_atomic" => "300000",
      "returned_atomic" => "200000"
    }

    mixed =
      put_in(c.peer_context.snapshot, %Ramp.Snapshot{
        operation_id: "peer_1",
        terminal: true,
        peer: %{"state" => "completed", "partial_result" => split}
      })

    assert {:ok, %{state: :partial_success, peer: peer}} =
             Composition.advance("c", :peer, :approve, mixed)

    assert peer.state == :partial_success
    assert peer.receipt.peer["partial_result"] == split
    assert {:error, :leg_not_ready} = Composition.advance("c", :peer, :resume, mixed)
    assert {:error, :reconcile_required} = Composition.retry_peer("c", "peer_2", mixed)
    assert_received {:peer, :approve, "peer_1"}
    refute_received {:peer, _, _}
  end

  test "fully refunded Peer can use a fresh reference without repeating prerequisite" do
    {plan, c} = setup_plan("offramp")
    assert {:ok, _} = Composition.create("c", plan, c)
    assert {:ok, _} = Composition.advance("c", :xochi, :approve, c)
    assert {:ok, _} = Composition.advance("c", :xochi, :status, c)

    refunded =
      put_in(c.peer_context.snapshot, %Ramp.Snapshot{
        operation_id: "peer_1",
        terminal: true,
        peer: %{"state" => "refunded"}
      })

    assert {:ok, %{state: :partial_success}} = Composition.advance("c", :peer, :approve, refunded)
    fresh = put_in(c.peer_context.preview.operation_id, "peer_2")
    fresh = put_in(fresh.peer_context.snapshot.operation_id, "peer_2")

    assert {:ok, %{peer: %{state: :ready}, peer_history: [%{operation: "peer_1"}]}} =
             Composition.retry_peer("c", "peer_2", fresh)

    assert {:ok, %{state: :completed}} = Composition.advance("c", :peer, :approve, fresh)
    assert_received {:xochi_execute, _, _}
    refute_received {:xochi_execute, _, _}
    assert_received {:peer, :approve, "peer_2"}
  end
end
