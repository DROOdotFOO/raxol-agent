defmodule Raxol.Payments.Actions.Payments.PollXochiStatusTest do
  use ExUnit.Case, async: true

  alias Raxol.Payments.Actions.Payments.PollXochiStatus
  alias Raxol.Payments.{Checkpoint, Failure, Ledger, SpendingPolicy}
  alias Raxol.Payments.Test.VirtualClock
  alias Raxol.Payments.Xochi.{ReadTokenStore, SettlementState}

  # A checkpoint store that dies on delete, modelling a crash between the
  # recorded terminal summary and the token cleanup.
  defmodule CrashOnDelete do
    @behaviour Checkpoint

    @impl true
    def fetch(table, key), do: Checkpoint.ETS.fetch(table, key)

    @impl true
    def put(table, key, record), do: Checkpoint.ETS.put(table, key, record)

    @impl true
    def put_new(table, key, record), do: Checkpoint.ETS.put_new(table, key, record)

    @impl true
    def delete(_table, _key), do: raise("crash before token cleanup")

    @impl true
    def sweep_expired(table, now), do: Checkpoint.ETS.sweep_expired(table, now)
  end

  defp config do
    %{
      base_url: "https://xochi.test",
      auth_token: "t",
      req_options: [plug: {Req.Test, __MODULE__}]
    }
  end

  @principal "agent:agent_1"
  @now 1_900_000_000

  defp owner_context(store, overrides \\ %{}) do
    Map.merge(
      %{
        xochi_config: config(),
        checkpoint: store,
        agent_id: "agent_1",
        clock: fn -> @now end
      },
      overrides
    )
  end

  defp seed_token(store, origin, id, token) do
    :ok = SettlementState.bind(store, origin, @principal, id, @now + 300, @now)
    :ok = ReadTokenStore.put(store, origin, @principal, id, token, @now)
  end

  defp policy do
    %SpendingPolicy{
      per_request_max: Decimal.new("10.00"),
      session_max: Decimal.new("100.00"),
      lifetime_max: Decimal.new("1000.00"),
      session_window_ms: 3_600_000
    }
  end

  defp stub_status(body), do: Req.Test.stub(__MODULE__, &Req.Test.json(&1, body))

  test "refused polling leaves terminal and token state available to legacy reconciliation" do
    store = Checkpoint.ETS.new()
    base = config()
    id = "refused-poll"
    token = String.duplicate("a", 43)
    terminal = %{status: :completed}
    :ok = SettlementState.commit_terminal(store, base.base_url, @principal, id, terminal, @now)
    seed_token(store, base.base_url, id, token)
    key = SettlementState.terminal_key(base.base_url, @principal, id)
    snapshot = Checkpoint.fetch(store, key)

    Req.Test.stub(__MODULE__, fn _conn ->
      flunk("terminal checkpoint should serve legacy polling")
    end)

    invalid =
      Map.update!(base, :req_options, &Keyword.put(&1, :headers, [{"x-xochi-delegation", "!"}]))

    v2 =
      Map.put(
        base,
        :auth,
        {:route_mandate, %{"dest_network" => "eip155:8453", "recipient_mode" => 0}}
      )

    for {config, reason} <- [
          {invalid, :invalid_explicit_delegation},
          {v2, :route_mandate_transport_unavailable}
        ] do
      assert {:error, %Failure{reason: ^reason}} =
               PollXochiStatus.call(
                 %{intent_id: id},
                 owner_context(store, %{xochi_config: config})
               )

      assert Checkpoint.fetch(store, key) == snapshot
      assert ReadTokenStore.fetch(store, base.base_url, @principal, id, @now) == token
    end

    assert {:ok, %{status: "completed"}} =
             PollXochiStatus.call(%{intent_id: id}, owner_context(store))
  end

  describe "terminal statuses" do
    test "a completed status passes the output schema with its settlement fields" do
      stub_status(%{
        "intentId" => "int_1",
        "status" => "completed",
        "settlementType" => "stealth",
        "txHash" => "0xabc",
        "substatus" => "settled",
        "substatus_message" => "filled from solver inventory",
        "terminal" => true
      })

      assert {:ok, result} =
               PollXochiStatus.call(%{intent_id: "int_1"}, %{xochi_config: config()})

      assert result.status == "completed"
      assert result.terminal == true
      assert result.settlement_type == "stealth"
      assert result.tx_hash == "0xabc"
      assert result.settlement_speed == "within_budget"
      assert result.substatus == "settled"
      assert result.substatus_message == "filled from solver inventory"
    end

    test "a completed status without tx hash, settlement type or note fields passes the output schema" do
      stub_status(%{"intentId" => "int_1", "status" => "completed", "terminal" => true})

      assert {:ok, result} =
               PollXochiStatus.call(%{intent_id: "int_1"}, %{xochi_config: config()})

      assert result.status == "completed"
      assert result.terminal == true

      for field <- [:tx_hash, :settlement_type, :note_commitment, :nullifier_hash, :l2_tx_hash],
          do: assert(is_nil(Map.fetch!(result, field)))
    end

    # A shielded (Aztec) settlement is note-based: at terminal status it carries
    # a note commitment, nullifier and L2 tx in place of a stealth address.
    test "a shielded status surfaces its note fields" do
      note = "0x" <> String.duplicate("ab", 32)
      nullifier = "0x" <> String.duplicate("cd", 32)
      l2_tx = "0x" <> String.duplicate("ef", 32)

      stub_status(%{
        "intentId" => "int_sh",
        "status" => "completed",
        "settlementType" => "shielded",
        "noteCommitment" => note,
        "nullifierHash" => nullifier,
        "l2TxHash" => l2_tx,
        "terminal" => true
      })

      assert {:ok, result} =
               PollXochiStatus.call(%{intent_id: "int_sh"}, %{xochi_config: config()})

      assert result.settlement_type == "shielded"
      assert result.note_commitment == note
      assert result.nullifier_hash == nullifier
      assert result.l2_tx_hash == l2_tx
    end

    test "a failed status is an error, not {:ok}" do
      stub_status(%{
        "intentId" => "int_2",
        "status" => "failed",
        "error" => "no liquidity for route",
        "terminal" => true
      })

      assert {:error, %Failure{reason: :no_liquidity, retryable?: false} = failure} =
               PollXochiStatus.run(%{intent_id: "int_2"}, %{xochi_config: config()})

      assert failure.message =~ "fill"
    end

    test "a failed status without an error carries its substatus_message" do
      stub_status(%{
        "intentId" => "int_4",
        "status" => "failed",
        "substatus_message" => "reconcile: solver did not confirm execution",
        "terminal" => true
      })

      assert {:error, %Failure{reason: :not_filled} = failure} =
               PollXochiStatus.run(%{intent_id: "int_4"}, %{xochi_config: config()})

      assert failure.message =~ "reconcile: solver did not confirm execution"
    end

    test "an expired status is a retryable error" do
      stub_status(%{"intentId" => "int_3", "status" => "expired", "terminal" => true})

      assert {:error, %Failure{reason: :expired, retryable?: true}} =
               PollXochiStatus.run(%{intent_id: "int_3"}, %{xochi_config: config()})
    end
  end

  test "Failure.from classifies a stranded intent as retryable with the id in detail" do
    assert %Failure{reason: :stranded, retryable?: true, detail: {:stranded, "int_9"}} =
             Failure.from({:stranded, "int_9"})
  end

  test "a poll that never reaches terminal returns :stranded and signals for reconcile" do
    # The intent stays non-terminal, so the poll gives up at the deadline. The
    # origin funds may already have moved, so this is a stranded intent, not a
    # clean failure.
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"intentId" => "int_x", "status" => "executing", "terminal" => false})
    end)

    handler_id = "stranded-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler_id,
      [:raxol, :payments, :xochi, :intent_stranded],
      fn _e, _m, meta, _ -> send(test_pid, {:stranded, meta}) end,
      nil
    )

    try do
      params = %{intent_id: "int_x", timeout_ms: 40, interval_ms: 10}

      assert {:error, %Failure{reason: :stranded, retryable?: true}} =
               PollXochiStatus.run(params, %{xochi_config: config()})

      # The id rides the telemetry so operator tooling can reconcile THIS intent.
      assert_received {:stranded, %{intent_id: "int_x"}}
    after
      :telemetry.detach(handler_id)
    end
  end

  test "a refunded terminal status surfaces as a :refunded failure carrying the reason" do
    # The worker reports the intent refunded and terminal, with a refundReason.
    # The poll must stop (refunded is terminal), fail (not {:ok, ...}), and carry
    # the reason so the agent sees why the funds came back.
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "intent_id" => "int_r",
        "status" => "refunded",
        "terminal" => true,
        "refundReason" => "solver timeout"
      })
    end)

    params = %{intent_id: "int_r", timeout_ms: 40, interval_ms: 10}

    assert {:error, %Failure{reason: :refunded, retryable?: false, detail: "solver timeout"}} =
             PollXochiStatus.run(params, %{xochi_config: config()})
  end

  test "a refunded status without a refundReason still surfaces as :refunded" do
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"intent_id" => "int_r2", "status" => "refunded", "terminal" => true})
    end)

    params = %{intent_id: "int_r2", timeout_ms: 40, interval_ms: 10}

    assert {:error, %Failure{reason: :refunded} = failure} =
             PollXochiStatus.run(params, %{xochi_config: config()})

    assert to_string(failure) == "The transfer failed and the funds were refunded."
  end

  test "a refunded poll releases the execute-time reservation, idempotently" do
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"intent_id" => "int_r3", "status" => "refunded", "terminal" => true})
    end)

    {:ok, ledger} = Ledger.start_link(table_name: :"poll_refund_#{:erlang.unique_integer()}")
    ctx = %{xochi_config: config(), ledger: ledger, agent_id: "agent_1"}

    # Mirror the execute path: reserve budget and tag it with the intent id.
    :ok = Ledger.try_spend(ledger, "agent_1", Decimal.new("1.00"), policy(), %{})
    :ok = Ledger.tag_reservation(ledger, "agent_1", "int_r3", Decimal.new("1.00"))
    assert Decimal.equal?(Ledger.get_totals(ledger, "agent_1", policy()).lifetime, "1.00")

    params = %{intent_id: "int_r3", timeout_ms: 40, interval_ms: 10}

    assert {:error, %Failure{reason: :refunded}} = PollXochiStatus.run(params, ctx)
    assert Decimal.equal?(Ledger.get_totals(ledger, "agent_1", policy()).lifetime, "0")

    # Re-polling the same refunded intent must not release a second time.
    assert {:error, %Failure{reason: :refunded}} = PollXochiStatus.run(params, ctx)
    assert Decimal.equal?(Ledger.get_totals(ledger, "agent_1", policy()).lifetime, "0")
  end

  test "a completed poll keeps the spend and forgets the tag" do
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"intent_id" => "int_c", "status" => "completed", "terminal" => true})
    end)

    {:ok, ledger} = Ledger.start_link(table_name: :"poll_done_#{:erlang.unique_integer()}")
    ctx = %{xochi_config: config(), ledger: ledger, agent_id: "agent_1"}

    :ok = Ledger.try_spend(ledger, "agent_1", Decimal.new("1.00"), policy(), %{})
    :ok = Ledger.tag_reservation(ledger, "agent_1", "int_c", Decimal.new("1.00"))

    params = %{intent_id: "int_c", timeout_ms: 40, interval_ms: 10}

    assert {:ok, %{status: "completed"}} = PollXochiStatus.run(params, ctx)
    # The spend stands; the tag is forgotten so a later stray release is a no-op.
    assert Decimal.equal?(Ledger.get_totals(ledger, "agent_1", policy()).lifetime, "1.00")
    assert :noop = Ledger.release_by_intent(ledger, "agent_1", "int_c")
  end

  test "refund_pending keeps polling and the reservation until refunded releases it" do
    polls = :counters.new(1, [])

    Req.Test.stub(__MODULE__, fn conn ->
      :counters.add(polls, 1, 1)

      status =
        if :counters.get(polls, 1) < 3,
          do: %{"intent_id" => "int_rp", "status" => "refund_pending", "terminal" => true},
          else: %{"intent_id" => "int_rp", "status" => "refunded", "terminal" => true}

      Req.Test.json(conn, status)
    end)

    {:ok, ledger} = Ledger.start_link(table_name: :"poll_rp_#{:erlang.unique_integer()}")
    # On a virtual clock the three polls take 20ms of its time, inside the
    # 25ms window however slowly the host runs them.
    ctx = %{
      xochi_config: config(),
      ledger: ledger,
      agent_id: "agent_1",
      poll_clock: VirtualClock.new()
    }

    :ok = Ledger.try_spend(ledger, "agent_1", Decimal.new("1.00"), policy(), %{})
    :ok = Ledger.tag_reservation(ledger, "agent_1", "int_rp", Decimal.new("1.00"))

    params = %{intent_id: "int_rp", timeout_ms: 25, interval_ms: 10, budget_ms: 0}

    assert {:error, %Failure{reason: :refunded}} = PollXochiStatus.run(params, ctx)
    assert :counters.get(polls, 1) == 3
    assert Decimal.equal?(Ledger.get_totals(ledger, "agent_1", policy()).lifetime, "0")
  end

  test "a poll that ends on refund_pending is stranded and keeps the reservation" do
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"intent_id" => "int_rq", "status" => "refund_pending"})
    end)

    {:ok, ledger} = Ledger.start_link(table_name: :"poll_rq_#{:erlang.unique_integer()}")
    ctx = %{xochi_config: config(), ledger: ledger, agent_id: "agent_1"}
    :ok = Ledger.try_spend(ledger, "agent_1", Decimal.new("1.00"), policy(), %{})
    :ok = Ledger.tag_reservation(ledger, "agent_1", "int_rq", Decimal.new("1.00"))

    params = %{intent_id: "int_rq", timeout_ms: 40, interval_ms: 10}

    assert {:error, %Failure{reason: :stranded, detail: {:stranded, "int_rq"}}} =
             PollXochiStatus.run(params, ctx)

    assert Decimal.equal?(Ledger.get_totals(ledger, "agent_1", policy()).lifetime, "1.00")
    assert :released = Ledger.release_by_intent(ledger, "agent_1", "int_rq")
  end

  # The worker withholds a stealth intent's legs unless the caller
  # presents the read token execute returned. The sim reveals `tx_hash` only
  # for the right token, as the worker does.
  describe "read_token" do
    @token "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC"
    @other "DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD"

    # Owner view for the right token; otherwise the worker's anonymous view of
    # a private settlement: status-only, `legs_withheld`, `settlement_confirmed`.
    defp stub_private(test_pid, status) do
      Req.Test.stub(__MODULE__, fn conn ->
        presented = Plug.Conn.get_req_header(conn, "x-xochi-read-token")
        send(test_pid, {:presented, presented})
        base = %{"intent_id" => "int_s", "status" => status, "settlement_type" => "stealth"}

        body =
          if presented == [@token],
            do:
              Map.merge(base, %{
                "tx_hash" => "0x" <> String.duplicate("c", 64),
                "receiving_tx_hash" => "0x" <> String.duplicate("d", 64),
                "settlement_tx_hash" => "0x" <> String.duplicate("d", 64),
                "settlement_chain_id" => 10
              }),
            else: Map.merge(base, %{"settlement_confirmed" => true, "legs_withheld" => true})

        Req.Test.json(conn, body)
      end)
    end

    setup do
      stub_private(self(), "completed")
      :ok
    end

    test "the token is loaded from private checkpoint state and reveals the settlement tx" do
      store = Checkpoint.ETS.new()
      seed_token(store, config().base_url, "int_s", @token)
      params = %{intent_id: "int_s", timeout_ms: 40, interval_ms: 10}

      assert {:ok, summary} =
               PollXochiStatus.run(params, owner_context(store))

      # Every owner-view leg is in the result before the token is dropped.
      assert %{
               status: "completed",
               tx_hash: "0x" <> _,
               receiving_tx_hash: "0x" <> _,
               settlement_tx_hash: "0x" <> _,
               settlement_chain_id: 10,
               settlement_confirmed: true,
               legs_withheld: false
             } = summary

      assert_received {:presented, [@token]}
      assert ReadTokenStore.fetch(store, config().base_url, @principal, "int_s", @now) == nil
    end

    test "an atom agent id resolves the same private owner principal" do
      store = Checkpoint.ETS.new()
      principal = SettlementState.principal(%{agent_id: :agent_1})

      :ok =
        SettlementState.bind(
          store,
          config().base_url,
          principal,
          "int_atom",
          @now + 300,
          @now
        )

      :ok =
        ReadTokenStore.put(
          store,
          config().base_url,
          principal,
          "int_atom",
          @token,
          @now
        )

      assert {:ok, %{tx_hash: "0x" <> _}} =
               PollXochiStatus.run(
                 %{intent_id: "int_atom", timeout_ms: 40, interval_ms: 10},
                 owner_context(store, %{agent_id: :agent_1})
               )

      assert_received {:presented, [@token]}
    end

    test "without a token no header is sent and the status still resolves" do
      params = %{intent_id: "int_s", timeout_ms: 40, interval_ms: 10}

      assert {:ok,
              %{
                status: "completed",
                settlement_type: "stealth",
                tx_hash: nil,
                legs_withheld: true,
                settlement_confirmed: true
              }} = PollXochiStatus.run(params, %{xochi_config: config()})

      assert_received {:presented, []}
    end

    test "an anonymous terminal answer uses the shared terminal cleanup policy" do
      store = Checkpoint.ETS.new()
      seed_token(store, config().base_url, "int_s", @other)
      params = %{intent_id: "int_s", timeout_ms: 40, interval_ms: 10}

      assert {:ok, %{legs_withheld: true, tx_hash: nil}} =
               PollXochiStatus.run(params, owner_context(store))

      assert ReadTokenStore.fetch(store, config().base_url, @principal, "int_s", @now) == nil
    end

    test "a failed terminal status drops the token" do
      stub_private(self(), "failed")
      store = Checkpoint.ETS.new()
      seed_token(store, config().base_url, "int_s", @token)
      params = %{intent_id: "int_s", timeout_ms: 40, interval_ms: 10}

      assert {:error, %Failure{}} =
               PollXochiStatus.run(params, owner_context(store))

      assert ReadTokenStore.fetch(store, config().base_url, @principal, "int_s", @now) == nil
    end

    test "a token stored for another API origin is never presented" do
      store = Checkpoint.ETS.new()
      seed_token(store, "https://other.test", "int_s", @token)

      :ok =
        SettlementState.bind(
          store,
          config().base_url,
          @principal,
          "int_s",
          @now + 300,
          @now
        )

      params = %{intent_id: "int_s", timeout_ms: 40, interval_ms: 10}

      assert {:ok, %{tx_hash: nil}} =
               PollXochiStatus.run(params, owner_context(store))

      assert_received {:presented, []}

      assert ReadTokenStore.fetch(store, "https://other.test", @principal, "int_s", @now) ==
               @token
    end

    test "a crash after the completed summary is recorded replays it without polling" do
      table = :ets.new(:poll_crash, [:set, :public])
      crashing = {CrashOnDelete, table}
      store = {Checkpoint.ETS, table}
      seed_token(store, config().base_url, "int_s", @token)
      params = %{intent_id: "int_s", timeout_ms: 40, interval_ms: 10}

      # The summary is recorded, then the process dies deleting the token.
      assert_raise RuntimeError, fn ->
        PollXochiStatus.run(params, owner_context(crashing))
      end

      assert_received {:presented, [@token]}
      assert ReadTokenStore.fetch(store, config().base_url, @principal, "int_s", @now) == @token

      # The retry returns the owner-view evidence without an anonymous poll,
      # and finishes the token cleanup.
      assert {:ok, %{tx_hash: "0x" <> _, receiving_tx_hash: "0x" <> _, legs_withheld: false}} =
               PollXochiStatus.run(params, owner_context(store))

      refute_received {:presented, _}
      assert ReadTokenStore.fetch(store, config().base_url, @principal, "int_s", @now) == nil
    end

    test "a terminal summary cannot be replayed under another API origin" do
      store = Checkpoint.ETS.new()
      seed_token(store, config().base_url, "int_s", @token)
      params = %{intent_id: "int_s", timeout_ms: 40, interval_ms: 10}

      assert {:ok, %{tx_hash: "0x" <> _}} =
               PollXochiStatus.run(params, owner_context(store))

      other = %{config() | base_url: "https://other.test"}

      assert {:error, %Failure{reason: :rejected}} =
               PollXochiStatus.run(params, owner_context(store, %{xochi_config: other}))
    end

    test "model-triggered poll cannot use another principal's stored token" do
      store = Checkpoint.ETS.new()
      victim = "agent:victim"

      :ok =
        SettlementState.bind(
          store,
          config().base_url,
          victim,
          "victim1",
          @now + 300,
          @now
        )

      :ok =
        ReadTokenStore.put(
          store,
          config().base_url,
          victim,
          "victim1",
          @token,
          @now
        )

      assert {:error, %Failure{reason: :rejected}} =
               PollXochiStatus.run(%{intent_id: "victim1"}, owner_context(store))

      refute_received {:presented, _}

      assert ReadTokenStore.fetch(store, config().base_url, victim, "victim1", @now) ==
               @token
    end

    test "404 after signed deadline releases ownership and reservation" do
      Req.Test.stub(__MODULE__, fn conn ->
        conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "not_found"})
      end)

      store = Checkpoint.ETS.new()
      dispatch_key = "payment-int-missing"
      :ok = Checkpoint.put(store, dispatch_key, %{intent_id: "int_missing", status: :in_flight})

      :ok =
        SettlementState.bind(
          store,
          config().base_url,
          @principal,
          "int_missing",
          @now - 1,
          @now - 10,
          dispatch_key: dispatch_key
        )

      {:ok, ledger} =
        Ledger.start_link(table_name: :"poll_missing_#{System.unique_integer([:positive])}")

      :ok = Ledger.try_spend(ledger, "agent_1", Decimal.new("1.00"), policy(), %{})
      :ok = Ledger.tag_reservation(ledger, "agent_1", "int_missing", Decimal.new("1.00"))

      ctx = owner_context(store, %{ledger: ledger})

      assert {:error, %Failure{reason: :network, retryable?: true}} =
               PollXochiStatus.run(
                 %{intent_id: "int_missing", timeout_ms: 40, interval_ms: 10},
                 ctx
               )

      assert Decimal.equal?(Ledger.get_totals(ledger, "agent_1", policy()).lifetime, "0")

      assert :error =
               SettlementState.owner(
                 store,
                 config().base_url,
                 @principal,
                 "int_missing",
                 @now
               )

      assert :error = Checkpoint.fetch(store, dispatch_key)
    end
  end

  describe "a confirmed private fill that is not yet terminal" do
    setup do
      handler_id = "confirmed-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        handler_id,
        [:raxol, :payments, :xochi, :intent_stranded],
        fn _e, _m, meta, _ -> send(test_pid, {:stranded, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)
    end

    test "is reported as confirmed and non-terminal, not stranded, and releases nothing" do
      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, %{
          "intent_id" => "int_p",
          "status" => "settling",
          "terminal" => false,
          "settlement_type" => "shielded",
          "settlement_confirmed" => true,
          "legs_withheld" => true
        })
      end)

      {:ok, ledger} = Ledger.start_link(table_name: :"poll_confirmed_#{:erlang.unique_integer()}")
      ctx = %{xochi_config: config(), ledger: ledger, agent_id: "agent_1"}
      :ok = Ledger.try_spend(ledger, "agent_1", Decimal.new("1.00"), policy(), %{})
      :ok = Ledger.tag_reservation(ledger, "agent_1", "int_p", Decimal.new("1.00"))

      params = %{intent_id: "int_p", timeout_ms: 40, interval_ms: 10}

      assert {:ok,
              %{
                status: "settling",
                terminal: false,
                settlement_confirmed: true,
                legs_withheld: true
              }} = PollXochiStatus.run(params, ctx)

      refute_received {:stranded, _}
      # The reservation is neither released nor forgotten.
      assert Decimal.equal?(Ledger.get_totals(ledger, "agent_1", policy()).lifetime, "1.00")
      assert :released = Ledger.release_by_intent(ledger, "agent_1", "int_p")
    end

    test "an unconfirmed private fill is stranded, and the report says the legs were withheld" do
      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, %{
          "intent_id" => "int_u",
          "status" => "settling",
          "terminal" => false,
          "settlement_confirmed" => false,
          "legs_withheld" => true
        })
      end)

      params = %{intent_id: "int_u", timeout_ms: 40, interval_ms: 10}

      assert {:error, %Failure{reason: :stranded}} =
               PollXochiStatus.run(params, %{xochi_config: config()})

      assert_received {:stranded,
                       %{
                         intent_id: "int_u",
                         status: "settling",
                         settlement_confirmed: false,
                         legs_withheld: true
                       }}
    end
  end
end
