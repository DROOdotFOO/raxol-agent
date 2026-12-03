defmodule Raxol.Broker.Actions.ProposeEquityTest do
  use Raxol.Broker.Test.ExecutorCase, async: true

  alias Raxol.Agent.Backend.Mock
  alias Raxol.Agent.Journal.FileStore
  alias Raxol.Agent.{Stream, ToolPolicy}
  alias Raxol.Broker.Actions.ProposeEquity
  alias Raxol.Broker.{Executor, Intent, Journal, Mode}
  alias Raxol.Broker.Journal.{Evidence, Replay}
  alias Raxol.Broker.MCP.Fake
  alias Raxol.Broker.Test.Broker

  @account Raxol.Broker.Test.ExecutorCase.account()
  @tool "broker_propose_equity"
  @order %{
    "symbol" => "AAPL",
    "side" => "buy",
    "type" => "limit",
    "quantity" => "2",
    "limit_price" => "125"
  }

  test "a normal turn requires host opt-in and rejects model attempts to set authority", ctx do
    executor = start_executor!(ctx)
    assert %{result: {:error, _}} = turn(executor, "blocked", @order, nil)

    assert %{result: {:error, :invalid_equity_terms}} =
             turn(
               executor,
               "injection",
               Map.merge(@order, %{
                 "intent_id" => "replacement",
                 "account_number" => "different",
                 "provenance" => "human",
                 "require_customer_approval" => false
               })
             )

    assert %{result: %{status: "refused"}} =
             turn(executor, "wrong account", @order, allow(), "wrong")

    assert sent(ctx.server) == []
  end

  test "disarmed and policy-refused turns send no review or proposal", ctx do
    executor = start_executor!(ctx)
    assert :ok = Mode.disarm("test", journal: ctx.journal)
    assert status(executor, "disarmed") == "not_armed"
    assert sent(ctx.server) == []

    :ok = Broker.arm!(ctx.journal)
    assert status(executor, "over cap", %{@order | "quantity" => "100"}) == "refused"
    assert sent(ctx.server) == []
  end

  test "an ordinary executor refuses a proposal without a positive Robinhood review", ctx do
    executor = start_executor!(ctx, policy: allowing_policy())
    assert status(executor, "unconfirmed") == "customer_approval_unconfirmed"
    assert Fake.calls(ctx.server, "place_") == []
    assert Fake.orders(ctx.server) == []

    # Ordinary callers retain their configured behavior.
    assert {:ok, %{status: :placed}} = Executor.run(executor, limit("ordinary"), context())
    assert length(Fake.orders(ctx.server)) == 1
  end

  test "a positive review with order checks cannot bypass proposal mode", ctx do
    fake = Fake.start(trade_approvals: true, warnings: ["check this order"])
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())
    assert status(executor, "warning") == "customer_approval_unconfirmed"
    assert Executor.parked(executor) == []
    assert place_requests(fake) == []
  end

  test "contradictory approval flags block the actual placement path", ctx do
    Fake.on_call(ctx.server, "review_equity_order", fn args ->
      data = Map.merge(args, %{"customer_approval_required" => true, "order_checks" => %{}})
      reply([%{"customer_approval_required" => false, "data" => data}])
    end)

    executor = start_executor!(ctx, policy: allowing_policy())
    assert status(executor, "conflict") == "customer_approval_unconfirmed"
    assert place_requests(ctx.server) == []
  end

  test "an unanswered Broker ASK is separate from pending approval in Robinhood", ctx do
    fake = Fake.start(trade_approvals: true)
    executor = start_executor!(%{ctx | server: fake})

    assert status(executor, "ask") == "broker_review_required"
    assert status(executor, "ask") == "broker_review_required"
    assert status(executor, "ask", %{@order | "quantity" => "3"}) == "proposal_terms_conflict"
    assert [%{group_id: group, intent: %{qty: qty}}] = Executor.parked(executor)
    assert Decimal.eq?(qty, d("2"))
    assert Fake.calls(fake, "place_") == []
    assert Fake.orders(fake) == []

    assert {:ok, %{status: :pending_approval}} =
             Executor.approve(executor, group, "fixture operator")

    assert [
             {"review_equity_order", terms},
             {"review_equity_order", terms},
             {"place_equity_order", placed}
           ] = sent(fake)

    assert Map.delete(placed, "ref_id") == terms
    assert status(executor, "ask") == "duplicate"
    assert [_proposal] = Fake.approvals(fake)
    assert Fake.orders(fake) == []
  end

  test "a pending proposal creates zero orders and approval and decline reconcile", ctx do
    fake = Fake.start(trade_approvals: true)
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())

    assert status(executor, "approve") == "robinhood_approval_pending"
    assert status(executor, "approve", %{@order | "quantity" => "3"}) == "proposal_terms_conflict"
    assert status(executor, "decline") == "robinhood_approval_pending"

    assert [{"place_equity_order", first}, {"place_equity_order", second}] =
             sent(fake) |> Enum.filter(&match?({"place_" <> _, _}, &1))

    assert first["ref_id"] != second["ref_id"]
    assert Fake.orders(fake) == []

    assert [%{"approval_id" => approved}, %{"approval_id" => declined}] = Fake.approvals(fake)
    :ok = Fake.resolve_approval(fake, approved, "approved")
    :ok = Fake.resolve_approval(fake, declined, "declined")
    assert {:ok, results} = Executor.reconcile(executor)

    assert Enum.sort(Enum.map(results, &{&1.intent_id, &1.resolution})) ==
             Enum.sort([
               {Intent.agent_proposal_id(@account, "approve"), "approved"},
               {Intent.agent_proposal_id(@account, "decline"), "declined"}
             ])

    assert Journal.unresolved(ctx.journal) == {:ok, []}
    assert status(executor, "approve") == "existing_order"
    assert status(executor, "decline") == "robinhood_declined"
    assert length(Fake.calls(fake, "place_")) == 2
    assert [_approved_order] = Fake.orders(fake)

    GenServer.stop(executor)
    restart_journal!(ctx)
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())
    assert status(executor, "approve") == "existing_order"
    assert status(executor, "decline") == "robinhood_declined"
    assert length(Fake.calls(fake, "place_")) == 2
  end

  test "an unknown proposal outcome keeps the retry fence", ctx do
    fake = Fake.start(trade_approvals: true, faults: [{"place_equity_order", {:http, 503}}])
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())
    assert status(executor, "unknown") == "outcome_unknown"
    assert status(executor, "unknown") == "duplicate"
    assert Fake.orders(fake) == []
    assert [{"tools/call", "place_equity_order", 503}] = place_requests(fake)
  end

  test "an ASK cannot reuse review after the customer setting changes", ctx do
    fake = Fake.start(trade_approvals: true)
    executor = start_executor!(%{ctx | server: fake})
    assert status(executor, "toggle") == "broker_review_required"
    assert [%{group_id: group}] = Executor.parked(executor)
    :ok = Fake.trade_approvals(fake, false)

    assert Executor.approve(executor, group, "operator") ==
             {:error, :customer_approval_unconfirmed}

    assert [_, _] = Fake.calls(fake, "review_")
    assert place_requests(fake) == []
    assert Fake.orders(fake) == []
    assert Executor.parked(executor) == []
  end

  test "expired ASK fails after an in-flight fresh review", ctx do
    fake = Fake.start(trade_approvals: true)

    executor =
      start_executor!(%{ctx | server: fake}, policy: Keyword.put(policy(), :ask_timeout, 600))

    assert status(executor, "timeout") == "broker_review_required"
    assert [%{group_id: group}] = Executor.parked(executor)
    deadline = :sys.get_state(executor).parked[group].deadline
    test = self()

    Fake.on_call(fake, "review_equity_order", fn _ ->
      send(test, {:review_started, self()})
      receive do: (:proceed -> :answer)
    end)

    approval = Task.async(fn -> Executor.approve(executor, group, "operator") end)
    assert_receive {:review_started, reviewer}, 1_000
    :erlang.suspend_process(executor)

    try do
      send(reviewer, :proceed)

      wait_for(fn ->
        {:messages, messages} = Process.info(executor, :messages)
        Enum.any?(messages, &match?({ref, {:ok, _, _}} when is_reference(ref), &1))
      end)

      remaining = deadline - System.monotonic_time(:millisecond)
      assert remaining > 0
      Process.sleep(remaining + 10)
    after
      :erlang.resume_process(executor)
    end

    assert Task.await(approval) == {:error, :ask_timeout}
    assert Executor.parked(executor) == []
    assert List.last(group(ctx.path, group))["result"]["action"] == "deny"
    assert place_requests(fake) == []
  end

  test "mismatched and missing review echoes cannot authorize placement", ctx do
    executor = start_executor!(ctx, policy: allowing_policy())

    for {id, change} <- [
          {"quantity", &Map.put(&1, "quantity", "1")},
          {"missing", &Map.delete(&1, "limit_price")},
          {"account", &Map.put(&1, "account_number", "wrong")}
        ] do
      Fake.on_call(ctx.server, "review_equity_order", fn args ->
        args
        |> change.()
        |> Map.merge(%{"alerts" => [], "customer_approval_required" => true})
        |> then(&reply([&1]))
      end)

      assert status(executor, id) == "customer_approval_unconfirmed"
    end

    assert place_requests(ctx.server) == []
  end

  test "ordinary placement cannot downgrade a bound proposal, including after restart", ctx do
    executor = start_executor!(ctx, policy: allowing_policy())
    id = Intent.agent_proposal_id(@account, "bound")
    assert status(executor, "bound") == "customer_approval_unconfirmed"
    assert Executor.run(executor, limit(id), context()) == {:error, :proposal_entry_required}

    GenServer.stop(executor)
    restart_journal!(ctx)
    executor = start_executor!(ctx, policy: allowing_policy())
    assert Executor.run(executor, limit(id), context()) == {:error, :proposal_entry_required}
    assert place_requests(ctx.server) == []
    assert {:ok, %{status: :placed}} = Executor.run(executor, limit("ordinary"), context())
  end

  test "ordinary prefix-shaped IDs release their cap and fence after historical recovery", ctx do
    fake = Fake.start(trade_approvals: true)
    executor = start_executor!(%{ctx | server: fake})
    intent = limit(Intent.agent_proposal_id(@account, "ordinary"))
    assert {:ok, %{status: :pending_approval}} = Executor.run(executor, intent, context())
    assert [%{"approval_id" => id}] = Fake.approvals(fake)
    :ok = Fake.resolve_approval(fake, id, "declined")
    assert {:ok, [%{resolution: "declined"}]} = Executor.reconcile(executor)
    assert {:ok, nil} = Journal.placing_for_intent(intent.id, ctx.journal)

    assert status(executor, "ordinary", %{@order | "quantity" => "3"}) ==
             "proposal_identity_conflict"

    assert [_] = place_args(fake)

    GenServer.stop(executor)
    restart_journal!(ctx)
    assert {:ok, nil} = Journal.placing_for_intent(intent.id, ctx.journal)
    assert {:ok, notional} = Journal.today_notional(~U[2026-10-02 04:00:00Z], ctx.journal)
    assert Decimal.eq?(notional, d("0"))
    executor = start_executor!(%{ctx | server: fake})

    assert status(executor, "ordinary", %{@order | "quantity" => "3"}) ==
             "proposal_identity_conflict"

    assert [_] = place_args(fake)
    :ok = Fake.trade_approvals(fake, false)
    assert {:ok, %{status: :placed}} = Executor.run(executor, intent, context())
  end

  test "failed placement keeps terms bound and allows same terms with the same ref after restart",
       ctx do
    fake = Fake.start(trade_approvals: true)
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())
    Fake.on_call(fake, "place_equity_order", fn _ -> {:rpc_error, -32_602} end)
    assert status(executor, "retry") == "refused"
    GenServer.stop(executor)
    restart_journal!(ctx)
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())
    Fake.on_call(fake, "place_equity_order", fn _ -> :answer end)

    assert status(executor, "retry", %{@order | "quantity" => "3"}) == "proposal_terms_conflict"

    assert status(executor, "retry", %{@order | "quantity" => "2.0"}) ==
             "robinhood_approval_pending"

    assert [first, second] = place_args(fake)
    assert first["ref_id"] == second["ref_id"]
    assert first == second
  end

  test "concurrent calls fence the same terms and refuse changed terms", ctx do
    fake = Fake.start(trade_approvals: true)
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())
    test = self()

    Fake.on_call(fake, "place_equity_order", fn _ ->
      send(test, {:placing, self()})
      receive do: (:proceed -> :answer)
    end)

    first = Task.async(fn -> status(executor, "concurrent") end)
    assert_receive {:placing, placement}, 1_000
    same = Task.async(fn -> status(executor, "concurrent") end)
    changed = Task.async(fn -> status(executor, "concurrent", %{@order | "quantity" => "3"}) end)
    send(placement, :proceed)
    assert Task.await(first) == "robinhood_approval_pending"
    assert Task.await(same) == "duplicate"
    assert Task.await(changed) == "proposal_terms_conflict"
    assert [_] = place_args(fake)
  end

  test "conflicting placement evidence and approval without an order stay fenced", ctx do
    fake = Fake.start(trade_approvals: true)
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())

    for {id, blocks, approval_id} <- [
          {"conflict",
           [
             %{
               "approval_id" => "outer",
               "data" => %{"approval_id" => "inner", "state" => "pending"}
             }
           ], nil},
          {"blocks", [%{"approval_id" => "one", "state" => "pending"}, %{"approval_id" => "two"}],
           nil},
          {"empty-approved", [%{"approval_id" => "approved", "state" => "approved"}], "approved"}
        ] do
      Fake.on_call(fake, "place_equity_order", fn _ -> reply(blocks) end)
      assert status(executor, id) == "outcome_unknown"
      intent_id = Intent.agent_proposal_id(@account, id)
      assert {:ok, entries} = Journal.unresolved(ctx.journal)

      assert %{"approval_id" => ^approval_id, "status" => "unknown"} =
               Enum.find(entries, &(&1["intent_id"] == intent_id))

      assert status(executor, id) == "duplicate"
    end

    Fake.on_call(fake, "get_trade_approvals", fn _ ->
      reply([%{"approvals" => [%{"approval_id" => "approved", "state" => "approved"}]}])
    end)

    assert {:error, %{resolved: [], failures: failures}} = Executor.reconcile(executor)

    assert Enum.sort(Enum.map(failures, & &1.reason)) ==
             [:missing_approval_id, :missing_approval_id, :unreadable_approval_state]

    assert length(place_args(fake)) == 3

    GenServer.stop(executor)
    restart_journal!(ctx)
    assert {:ok, entries} = Journal.unresolved(ctx.journal)
    assert length(entries) == 3
    assert Enum.all?(entries, &(&1["status"] == "unknown"))
  end

  test "placement evidence cannot assemble a pending result from separate records", ctx do
    fake = Fake.start(trade_approvals: true)

    Fake.on_call(fake, "place_equity_order", fn _ ->
      reply([%{"approval_id" => "id-only"}, %{"state" => "pending"}])
    end)

    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())
    assert status(executor, "fragmented") == "outcome_unknown"
    assert status(executor, "fragmented") == "duplicate"
    assert {:ok, [%{"status" => "unknown"}]} = Journal.unresolved(ctx.journal)
  end

  test "an unexpected confirmed direct order is placed in the journal and flagged", ctx do
    fake = Fake.start(trade_approvals: true)

    Fake.on_call(fake, "place_equity_order", fn _ ->
      reply([%{"order_id" => "already-present", "state" => "queued"}])
    end)

    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())
    assert status(executor, "direct") == "existing_order"
    assert status(executor, "direct") == "existing_order"
    assert {:ok, []} = Journal.unresolved(ctx.journal)

    assert Enum.any?(
             records(ctx.path),
             &match?(
               %{
                 "type" => "order",
                 "status" => "placed",
                 "response" => %{"proposal_issue" => "unexpected_direct_order"}
               },
               &1
             )
           )

    GenServer.stop(executor)
    restart_journal!(ctx)
    assert {:ok, []} = Journal.unresolved(ctx.journal)
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())
    assert status(executor, "direct") == "existing_order"
    assert [_] = place_args(fake)
  end

  test "Robinhood expiry releases the reservation and retains the proposal fence", ctx do
    fake = Fake.start(trade_approvals: true)
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())
    assert status(executor, "expire") == "robinhood_approval_pending"
    assert [%{"approval_id" => id}] = Fake.approvals(fake)
    :ok = Fake.resolve_approval(fake, id, "expired")
    assert {:ok, [%{resolution: "expired"}]} = Executor.reconcile(executor)
    assert {:ok, notional} = Journal.today_notional(~U[2026-10-02 04:00:00Z], ctx.journal)
    assert Decimal.eq?(notional, d("0"))
    assert status(executor, "expire") == "robinhood_approval_expired"
    assert [_] = place_args(fake)
  end

  test "all advertised equity forms use the same normalized review and write terms", ctx do
    fake = Fake.start(trade_approvals: true, quotes: %{"AAPL" => d("125")})

    executor =
      start_executor!(%{ctx | server: fake},
        policy:
          Keyword.merge(policy("10000", "50000"),
            llm_ask_above: d("10000"),
            order_types: [:market, :limit, :stop_market, :stop_limit]
          )
      )

    forms = [
      %{"type" => "market", "side" => "buy", "quantity" => "1.25"},
      %{"type" => "market", "side" => "buy", "dollar_amount" => "25"},
      %{"type" => "market", "side" => "sell", "quantity" => "1"},
      %{"type" => "limit", "side" => "buy", "quantity" => "1", "limit_price" => "125"},
      %{"type" => "stop_market", "side" => "buy", "quantity" => "1", "stop_price" => "125"},
      %{
        "type" => "stop_limit",
        "side" => "buy",
        "quantity" => "1",
        "stop_price" => "124",
        "limit_price" => "125"
      }
    ]

    for {form, index} <- Enum.with_index(forms) do
      order = Map.put(form, "symbol", "AAPL")

      expected =
        Map.merge(order, %{
          "account_number" => @account,
          "time_in_force" => "gfd",
          "market_hours" => "regular_hours"
        })

      assert status(executor, "form-#{index}", order) == "robinhood_approval_pending",
             inspect(order)

      reqs =
        for {tool, args} <- sent(fake),
            tool in ["review_equity_order", "place_equity_order"],
            do: {tool, args}

      assert [{"review_equity_order", ^expected}, {"place_equity_order", placed}] =
               Enum.take(reqs, -2)

      assert Map.delete(placed, "ref_id") == expected
    end

    assert Fake.orders(fake) == []
  end

  test "invalid economic combinations never reach upstream review", ctx do
    executor = start_executor!(ctx)

    invalid = [
      Map.put(@order, "dollar_amount", "25"),
      %{@order | "quantity" => "0.5"},
      %{@order | "quantity" => "1.0000001"},
      %{@order | "limit_price" => "1e2"},
      %{@order | "limit_price" => String.duplicate("1", 25)},
      %{@order | "type" => "market"},
      %{@order | "type" => "stop_limit", "quantity" => "0.5"} |> Map.put("stop_price", "124"),
      Map.merge(Map.drop(@order, ["limit_price"]), %{
        "type" => "stop_market",
        "quantity" => "0.5",
        "stop_price" => "124"
      }),
      Map.merge(Map.drop(@order, ["quantity", "limit_price"]), %{
        "type" => "market",
        "side" => "sell",
        "dollar_amount" => "10"
      })
    ]

    for {order, index} <- Enum.with_index(invalid) do
      assert %{result: {:error, :invalid_equity_terms}} =
               turn(executor, "invalid-#{index}", order)
    end

    assert sent(ctx.server) == []
  end

  test "a crash before placing keeps the original terms and permits a matching retry", ctx do
    fake = Fake.start(trade_approvals: true)
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())
    test = self()

    Fake.on_call(fake, "review_equity_order", fn _ ->
      send(test, {:review_started, self()})
      receive do: (:proceed -> :answer)
    end)

    turn = Task.async(fn -> status(executor, "pre-place") end)
    assert_receive {:review_started, reviewer}, 1_000
    stop_and_wait(executor)
    send(reviewer, :proceed)
    assert Task.await(turn) == "outcome_unknown"
    assert place_requests(fake) == []

    restart_journal!(ctx)
    Fake.on_call(fake, "review_equity_order", fn _ -> :answer end)
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())

    assert status(executor, "pre-place", %{@order | "quantity" => "3"}) ==
             "proposal_terms_conflict"

    assert status(executor, "pre-place") == "robinhood_approval_pending"
    assert [_] = place_args(fake)
  end

  test "provider acceptance before acknowledgement stays fenced on recovery", ctx do
    fake = Fake.start(trade_approvals: true)
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())
    test = self()

    Fake.on_call(fake, "place_equity_order", fn _ ->
      send(test, {:placing, self()})
      receive do: (:proceed -> :answer)
    end)

    turn = Task.async(fn -> status(executor, "post-place") end)
    assert_receive {:placing, placement}, 1_000
    journal = GenServer.whereis(ctx.journal)
    :ok = :sys.suspend(journal)
    send(placement, :proceed)
    wait_for(fn -> length(Fake.approvals(fake)) == 1 end)
    stop_and_wait(executor)
    stop_and_wait(journal)
    assert Task.await(turn) == "outcome_unknown"

    start_journal!(ctx.journal_opts)
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())

    assert {:ok, [%{"status" => "unknown", "approval_id" => nil, "proposal_only" => true}]} =
             Journal.unresolved(ctx.journal)

    assert status(executor, "post-place") == "duplicate"

    assert status(executor, "post-place", %{@order | "quantity" => "3"}) ==
             "proposal_terms_conflict"

    assert [_] = place_args(fake)
    assert Fake.orders(fake) == []
  end

  test "same-account reconnect cannot use an immediate proposal review", ctx do
    assert_reconnect_refuses(ctx, :immediate)
  end

  test "same-account reconnect cannot use a fresh post-ASK review", ctx do
    assert_reconnect_refuses(ctx, :ask)
  end

  test "the HTTP handoff refuses a replaced session ID inside the same MCP client", ctx do
    assert_reconnect_refuses(ctx, :same_client)
  end

  test "strict reply contradictions keep the outcome unknown without indexing an approval", ctx do
    fake = Fake.start(trade_approvals: true)
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())

    for {id, change} <- [
          {"account",
           &[
             %{
               "account_number" => @account,
               "data" => %{"args" => %{&1 | "account_number" => "wrong"}}
             }
           ]},
          {"ref", &[%{"args" => %{&1 | "ref_id" => "wrong"}}]},
          {"quantity", &[%{"args" => %{&1 | "quantity" => "3"}}]},
          {"other-block", &[%{}, %{"args" => %{&1 | "ref_id" => "wrong"}}]}
        ] do
      Fake.on_call(fake, "place_equity_order", fn args ->
        [first | rest] = change.(args)
        reply([Map.merge(first, %{"approval_id" => id, "state" => "pending"}) | rest])
      end)

      assert status(executor, id) == "outcome_unknown"
      assert status(executor, id) == "duplicate"
    end

    Fake.on_call(fake, "place_equity_order", fn _ -> :answer end)
    assert status(executor, "matching") == "robinhood_approval_pending"
    {:ok, entries} = Journal.unresolved(ctx.journal)
    assert length(entries) == 5
    assert 4 == Enum.count(entries, &match?(%{"status" => "unknown", "approval_id" => nil}, &1))

    [matching] = Enum.filter(entries, &(&1["status"] == "pending_approval"))

    Fake.on_call(fake, "get_trade_approvals", fn _ ->
      reply([
        %{
          "approvals" => [
            %{
              "approval_id" => matching["approval_id"],
              "state" => "approved",
              "order_id" => "different",
              "data" => %{"args" => %{"ref_id" => "wrong"}}
            }
          ]
        }
      ])
    end)

    assert {:error, %{resolved: [], failures: failures}} = Executor.reconcile(executor)
    assert Enum.any?(failures, &(&1.reason == :unverified_approval_evidence))

    GenServer.stop(executor)
    restart_journal!(ctx)
    assert {:ok, rebuilt} = Journal.unresolved(ctx.journal)
    assert Enum.sort(rebuilt) == Enum.sort(entries)
    assert length(place_args(fake)) == 5
    assert Fake.orders(fake) == []
  end

  test "a coherent approved placement replays as an existing order before and after restart",
       ctx do
    fake = Fake.start(trade_approvals: true)

    Fake.on_call(fake, "place_equity_order", fn args ->
      reply([
        %{
          "approval_id" => "confirmed-approval",
          "order_id" => "confirmed-order",
          "state" => "approved",
          "args" => %{args | "quantity" => "2.00"}
        }
      ])
    end)

    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())
    assert status(executor, "confirmed") == "existing_order"
    assert status(executor, "confirmed") == "existing_order"
    assert {:ok, []} = Journal.unresolved(ctx.journal)

    GenServer.stop(executor)
    restart_journal!(ctx)
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())
    assert status(executor, "confirmed") == "existing_order"
    assert [_] = place_args(fake)
  end

  test "definitive failure retains ordinary ID ownership across journal rebuild", ctx do
    fake = Fake.start(trade_approvals: true)
    Fake.on_call(fake, "place_equity_order", fn _ -> {:rpc_error, -32_602} end)
    intent = limit(Intent.agent_proposal_id(@account, "ordinary-failed"))
    executor = start_executor!(%{ctx | server: fake})
    assert {:ok, %{status: :failed}} = Executor.run(executor, intent, context())
    assert status(executor, "ordinary-failed") == "proposal_identity_conflict"
    assert [_] = place_args(fake)

    GenServer.stop(executor)
    restart_journal!(ctx)
    executor = start_executor!(%{ctx | server: fake})
    assert status(executor, "ordinary-failed") == "proposal_identity_conflict"
    assert [_] = place_args(fake)
    Fake.on_call(fake, "place_equity_order", fn _ -> :answer end)
    assert {:ok, %{status: :pending_approval}} = Executor.run(executor, intent, context())
    assert [first, second] = place_args(fake)
    assert first == second
  end

  test "an ordinary intent recorded before placing retains its ID", ctx do
    executor = start_executor!(ctx)
    intent = limit(Intent.agent_proposal_id(@account, "ordinary-disarmed"))
    assert :ok = Mode.disarm("test", journal: ctx.journal)
    assert Executor.run(executor, intent, context()) == {:error, :not_armed}
    assert status(executor, "ordinary-disarmed") == "proposal_identity_conflict"
    assert place_requests(ctx.server) == []

    GenServer.stop(executor)
    restart_journal!(ctx)
    executor = start_executor!(ctx)
    assert status(executor, "ordinary-disarmed") == "proposal_identity_conflict"
    assert place_requests(ctx.server) == []
  end

  test "expiry releases an ordinary fence without transferring ID ownership", ctx do
    fake = Fake.start(trade_approvals: true)
    executor = start_executor!(%{ctx | server: fake})
    intent = limit(Intent.agent_proposal_id(@account, "ordinary-expired"))
    assert {:ok, %{status: :pending_approval}} = Executor.run(executor, intent, context())
    assert [%{"approval_id" => approval}] = Fake.approvals(fake)
    :ok = Fake.resolve_approval(fake, approval, "expired")
    assert {:ok, [%{resolution: "expired"}]} = Executor.reconcile(executor)
    assert {:ok, nil} = Journal.placing_for_intent(intent.id, ctx.journal)
    assert status(executor, "ordinary-expired") == "proposal_identity_conflict"
    assert [_] = place_args(fake)

    GenServer.stop(executor)
    restart_journal!(ctx)
    executor = start_executor!(%{ctx | server: fake})
    assert status(executor, "ordinary-expired") == "proposal_identity_conflict"
    assert [_] = place_args(fake)
    :ok = Fake.trade_approvals(fake, false)
    assert {:ok, %{status: :placed}} = Executor.run(executor, intent, context())
  end

  defp assert_reconnect_refuses(ctx, mode) do
    fake = Fake.start(trade_approvals: true)
    test = self()
    {:ok, gate} = Agent.start_link(fn -> false end)

    clock = fn ->
      if Agent.get_and_update(gate, &{&1, false}) do
        send(test, {:clock, self()})
        receive do: (:proceed -> :ok)
      end

      Broker.t0()
    end

    policy = if mode == :ask, do: policy(), else: allowing_policy()

    executor =
      start_executor!(%{ctx | server: fake}, clock: clock, policy: policy, reconnect_ms: 10)

    final_call =
      case mode do
        :ask ->
          assert status(executor, "session") == "broker_review_required"
          assert [%{group_id: group}] = Executor.parked(executor)
          fn -> Executor.approve(executor, group, "operator") end

        _ ->
          fn -> status(executor, "session") end
      end

    Fake.on_call(fake, "review_equity_order", fn _ ->
      Agent.update(gate, fn _ -> true end)
      :answer
    end)

    %{port: {_, %{pid: client}}} = :sys.get_state(executor)
    caller = Task.async(final_call)
    assert_receive {:clock, clock_task}, 1_000
    assert %{busy: %{stage: :place_clock}} = :sys.get_state(executor)

    :ok = Fake.trade_approvals(fake, false)
    replace_session(executor, client, mode)
    send(clock_task, :proceed)

    expected = if mode == :ask, do: {:error, :proposal_session_changed}, else: "refused"
    assert Task.await(caller) == expected
    assert place_requests(fake) == []
    assert Fake.orders(fake) == []
  end

  defp replace_session(executor, client, :same_client) do
    :sys.replace_state(client, fn state ->
      put_in(state.handle.session_id, "replacement-session")
    end)

    assert %{port: {_, %{pid: ^client}}} = :sys.get_state(executor)
  end

  defp replace_session(executor, client, _mode) do
    stop_and_wait(client)
    wait_for(fn -> :sys.get_state(executor).port_status == :ready end, 500)
    assert %{port: {_, %{pid: replacement}}} = :sys.get_state(executor)
    assert replacement != client
  end

  test "old resolution records cannot settle marked placements with invalid approval evidence",
       ctx do
    fake = Fake.start(trade_approvals: true)
    opts = [policy: allowing_policy()]
    executor = start_executor!(%{ctx | server: fake}, opts)

    cases = [
      {"bad-approved", "approved", :conflicting_ref},
      {"bad-declined", "declined", :conflicting_ref},
      {"bad-expired", "expired", :different_approval},
      {"no-order", "approved", :missing_order},
      {"wrong-state", "declined", :wrong_state},
      {"valid-approved", "approved", :valid},
      {"valid-declined", "declined", :valid},
      {"valid-expired", "expired", :valid}
    ]

    for {key, _, _} <- cases do
      assert status(executor, key) == "robinhood_approval_pending"
    end

    {:ok, entries} = Journal.unresolved(ctx.journal)
    by_intent = Map.new(entries, &{&1["intent_id"], &1})
    source = records(ctx.path)

    {rewritten, groups} =
      Enum.reduce(cases, {source, %{}}, fn {key, outcome, variant}, {source, groups} ->
        entry = Map.fetch!(by_intent, Intent.agent_proposal_id(@account, key))
        group = entry["group_id"]
        approval = entry["approval_id"]
        detail = resolution_detail(approval, outcome, variant)

        source =
          if variant == :conflicting_ref,
            do: contradict_placement(source, group),
            else: source

        resolution = %{
          "kind" => "broker",
          "type" => "resolve",
          "at" => DateTime.to_iso8601(Broker.t0()),
          "group_id" => group,
          "resolution" => outcome,
          "detail" => detail
        }

        {source ++ [resolution], Map.put(groups, key, group)}
      end)

    GenServer.stop(executor)
    GenServer.stop(GenServer.whereis(ctx.journal))
    replay_ctx = store_replay_fixture(ctx, rewritten)
    executor = start_executor!(%{replay_ctx | server: fake}, opts)

    {:ok, unresolved} = Journal.unresolved(ctx.journal)
    assert length(unresolved) == 5
    {:ok, decisions} = Journal.recent(ctx.journal, 20)
    {:ok, lines} = Replay.run(replay_ctx.path, DateTime.to_date(Broker.t0()))

    for {key, outcome, variant} <- cases do
      group = Map.fetch!(groups, key)
      decision = Enum.find(decisions, &(&1["group_id"] == group))
      rendered = replay_group_outcome(lines, group)

      if variant == :valid do
        assert {:ok, ^outcome} = Journal.proposal_resolution(group, ctx.journal)
        assert decision["outcome"] == outcome
        assert rendered == "  outcome  " <> String.upcase(outcome)
      else
        assert {:ok, nil} = Journal.proposal_resolution(group, ctx.journal)
        assert status(executor, key) == "duplicate"

        assert %{"status" => unresolved_status, "approval_id" => approval} =
                 Enum.find(unresolved, &(&1["group_id"] == group))

        assert decision["outcome"] == unresolved_status

        if variant == :conflicting_ref do
          assert unresolved_status == "unknown"
          assert approval == nil
          assert rendered == "  outcome  UNKNOWN (counted)"
        end
      end
    end

    assert {:ok, %{"groups" => evidence_groups}} =
             Evidence.run(replay_ctx.path, DateTime.to_date(Broker.t0()))

    outcomes = Enum.frequencies_by(evidence_groups, & &1["final_recorded_outcome"])

    assert outcomes == %{
             "unknown" => 2,
             "pending_approval" => 3,
             "approved" => 1,
             "declined" => 1,
             "expired" => 1
           }

    assert status(executor, "valid-approved") == "existing_order"
    assert status(executor, "valid-declined") == "robinhood_declined"
    assert status(executor, "valid-expired") == "robinhood_approval_expired"
    assert {:ok, count} = Journal.today_notional(~U[2026-10-02 04:00:00Z], ctx.journal)
    assert Decimal.eq?(count, d("1500"))
    assert length(place_args(fake)) == length(cases)
  end

  test "confirmed replay from a disconnected restart uses only the bound journal", ctx do
    fake = Fake.start(trade_approvals: true)

    Fake.on_call(fake, "place_equity_order", fn args ->
      reply([
        %{"state" => "approved", "approval_id" => "known", "order_id" => "order", "args" => args}
      ])
    end)

    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())
    assert status(executor, "offline-confirmed") == "existing_order"
    GenServer.stop(executor)
    restart_journal!(ctx)

    disconnected = Fake.start(faults: [{"initialize", :hold}])
    config = executor_opts(%{ctx | server: disconnected}, policy: allowing_policy())

    executor =
      start_supervised!({Executor, config}, id: :disconnected_executor, restart: :temporary)

    assert await_held_initialize(disconnected)

    assert status(executor, "offline-confirmed", %{@order | "quantity" => "2.0"}) ==
             "existing_order"

    assert status(executor, "offline-confirmed", %{@order | "quantity" => "3"}) ==
             "proposal_terms_conflict"

    assert %{result: %{status: "refused"}} =
             turn(executor, "offline-confirmed", @order, allow(), "wrong")

    assert status(executor, "fresh-while-offline") == "refused"
    assert Fake.calls(disconnected) == []
    assert place_requests(disconnected) == []
  end

  defp await_held_initialize(fake) do
    wait_for(fn -> {"initialize", nil, :pending} in Fake.requests(fake) end)
    true
  end

  defp resolution_detail(approval, outcome, variant) do
    %{
      "approval_id" => if(variant == :different_approval, do: "other-approval", else: approval),
      "state" => if(variant == :wrong_state, do: "pending", else: outcome),
      "order_id" => if(outcome == "approved" and variant != :missing_order, do: "known-order")
    }
  end

  defp contradict_placement(records, group) do
    Enum.map(records, fn
      %{"group_id" => ^group, "type" => "order", "response" => %{"content" => [block]}} = record ->
        body = block["text"] |> Jason.decode!() |> put_in(["args", "ref_id"], "wrong-ref")
        put_in(record, ["response", "content"], [%{block | "text" => Jason.encode!(body)}])

      record ->
        record
    end)
  end

  defp store_replay_fixture(ctx, records) do
    path = ctx.path <> "-historical"
    {base, session} = Journal.location(path)
    {:ok, handle} = FileStore.open(session, base_dir: base, chain: true)
    records = Enum.map(records, &Map.drop(&1, ~w(id hash prev_hash schema_version)))
    assert {:ok, _} = FileStore.append_many(handle, records)
    :ok = FileStore.close(handle)
    journal_opts = Keyword.put(ctx.journal_opts, :path, path)
    start_journal!(journal_opts)
    %{ctx | journal_opts: journal_opts, path: path}
  end

  defp replay_group_outcome(lines, group) do
    lines
    |> Enum.drop_while(&(not String.starts_with?(&1, "group " <> group <> " ")))
    |> Enum.find(&String.starts_with?(&1, "  outcome  "))
  end

  defp place_args(fake), do: for({"place_equity_order", args} <- Fake.calls(fake), do: args)

  defp reply(bodies) do
    blocks = Enum.map(bodies, &%{"type" => "text", "text" => Jason.encode!(&1)})
    {:result, %{"content" => blocks}}
  end

  defp wait_for(check, attempts \\ 100)
  defp wait_for(_check, 0), do: flunk("condition was never reached")

  defp wait_for(check, attempts) do
    unless check.() do
      Process.sleep(2)
      wait_for(check, attempts - 1)
    end
  end

  defp allowing_policy, do: Keyword.put(policy(), :llm_ask_above, d("900"))
  defp allow, do: ToolPolicy.allowlist([@tool])

  defp status(executor, id, order \\ @order) do
    assert %{result: %{status: status} = output} = turn(executor, id, order)
    assert map_size(output) == 1
    status
  end

  defp turn(executor, id, order, authorizer \\ allow(), account \\ @account) do
    key = make_ref()

    next_calls = fn ->
      unless Process.put(key, true) do
        [%{"id" => "model-call", "name" => @tool, "arguments" => order}]
      end
    end

    context = %{broker_proposal: %{executor: executor, account_number: account, intent_id: id}}
    context = if authorizer, do: Map.put(context, :tool_authorizer, authorizer), else: context

    assert [{:tool_result, result}] =
             "Propose the requested equity order."
             |> Stream.react(
               backend: Mock,
               backend_opts: [tool_calls_fn: next_calls, response: "done"],
               actions: [ProposeEquity],
               context: context
             )
             |> Stream.tool_results()
             |> Enum.to_list()

    result
  end
end
