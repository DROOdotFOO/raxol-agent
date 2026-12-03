defmodule Raxol.Broker.Actions.ProposeEquityTest do
  use Raxol.Broker.Test.ExecutorCase, async: true

  alias Raxol.Agent.Backend.Mock
  alias Raxol.Agent.{Stream, ToolPolicy}
  alias Raxol.Broker.Actions.ProposeEquity
  alias Raxol.Broker.{Executor, Intent, Journal, Mode}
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
    Fake.on_call(ctx.server, "review_equity_order", fn _args ->
      body = %{
        "customer_approval_required" => true,
        "data" => %{"customer_approval_required" => false, "order_checks" => %{}}
      }

      {:result, %{"content" => [%{"type" => "text", "text" => Jason.encode!(body)}]}}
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
    assert [%{group_id: group}] = Executor.parked(executor)
    assert Fake.calls(fake, "place_") == []
    assert Fake.orders(fake) == []

    assert {:ok, %{status: :pending_approval}} =
             Executor.approve(executor, group, "fixture operator")

    assert status(executor, "ask") == "duplicate"
    assert [_proposal] = Fake.approvals(fake)
    assert Fake.orders(fake) == []
  end

  test "a pending proposal creates zero orders and approval and decline reconcile", ctx do
    fake = Fake.start(trade_approvals: true)
    executor = start_executor!(%{ctx | server: fake}, policy: allowing_policy())

    assert status(executor, "approve") == "robinhood_approval_pending"
    assert status(executor, "approve", %{@order | "quantity" => "3"}) == "duplicate"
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
