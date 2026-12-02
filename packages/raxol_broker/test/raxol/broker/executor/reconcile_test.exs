defmodule Raxol.Broker.Executor.ReconcileTest do
  @moduledoc """
  Reconciliation of unknown orders and pending proposals against the Fake.
  """
  use ExUnit.Case, async: true

  import Raxol.Broker.Test.Broker, only: [d: 1]

  alias Raxol.Broker.{Executor, Intent, Journal}
  alias Raxol.Broker.MCP.Fake
  alias Raxol.Broker.Policy.Context
  alias Raxol.Broker.Test.Broker

  @moduletag :capture_log
  @day ~U[2026-10-02 04:00:00Z]

  defp broker!(fake_opts, executor_opts \\ []) do
    ctx = Broker.journal!()
    :ok = Broker.arm!(ctx.journal)
    fake = Fake.start(fake_opts)
    executor = Broker.executor!(ctx.journal, fake, executor_opts)
    Map.merge(ctx, %{fake: fake, executor: executor})
  end

  defp limit(id) do
    {:ok, intent} = Intent.limit(:buy, "AAPL", d("2"), d("125"), provenance: :strategy, id: id)
    intent
  end

  defp run(ctx, id), do: Executor.run(ctx.executor, limit(id), %Context{})
  defp notional(ctx), do: elem(Journal.today_notional(@day, ctx.journal), 1)

  test "current bound arms survive restart but cannot follow a different account" do
    ctx = broker!([])
    GenServer.stop(ctx.executor)
    GenServer.stop(ctx.journal)
    Broker.start_journal!(ctx.journal_opts)

    same = Broker.executor!(ctx.journal, ctx.fake)
    assert {:ok, %{status: :placed}} = Executor.run(same, limit("same-account"), %Context{})
    GenServer.stop(same)

    other_fake = Fake.start(account: "FAKE-0002")
    other = Broker.executor!(ctx.journal, other_fake, account_number: "FAKE-0002")
    assert {:error, :not_armed} = Executor.run(other, limit("other-account"), %Context{})
    assert Fake.calls(other_fake, "place_") == []
  end

  test "moving a journal preserves its history and requires a fresh arm" do
    ctx = broker!([])
    GenServer.stop(ctx.executor)
    GenServer.stop(ctx.journal)

    moved = Path.join(ctx.base, "restored-journal")
    File.rename!(ctx.path, moved)
    Broker.start_journal!(Keyword.put(ctx.journal_opts, :path, moved))
    executor = Broker.executor!(ctx.journal, ctx.fake)

    assert {:ok, :armed, _historical} = Journal.mode(ctx.journal)
    assert {:error, :not_armed} = Executor.run(executor, limit("moved"), %Context{})
    assert Fake.calls(ctx.fake, "place_") == []
    :ok = Broker.arm!(ctx.journal)

    assert {:ok, %{status: :placed}} =
             Executor.run(executor, limit("moved-after-arm"), %Context{})
  end

  test "historical arms require explicit rearming" do
    ctx = Broker.journal!()

    :ok =
      Journal.record_armed(%{"account_number" => "FAKE-0001", "by" => "historical"}, ctx.journal)

    fake = Fake.start()
    executor = Broker.executor!(ctx.journal, fake)

    assert {:error, :not_armed} = Executor.run(executor, limit("legacy"), %Context{})
    assert Fake.calls(fake, "place_") == []
    :ok = Broker.arm!(ctx.journal)

    assert {:ok, %{status: :placed}} =
             Executor.run(executor, limit("after-fresh-arm"), %Context{})
  end

  test "an unknown order the broker has is resolved placed and keeps counting" do
    ctx = broker!([], place_timeout: 100)
    test = self()

    Fake.on_call(ctx.fake, "place_equity_order", fn _args ->
      send(test, {:placing, self()})
      receive do: (:go -> :answer)
    end)

    assert {:ok, %{status: :unknown}} = run(ctx, "late")
    assert_receive {:placing, place}
    ref = Process.monitor(place)
    send(place, :go)
    assert_receive {:DOWN, ^ref, :process, _, _}

    assert {:ok, [%{intent_id: "late", resolution: "placed"}]} = Executor.reconcile(ctx.executor)
    assert Decimal.equal?(notional(ctx), d("250"))
    assert Journal.unresolved(ctx.journal) == {:ok, []}
    assert run(ctx, "late") == {:ok, :duplicate}
  end

  test "an unknown order the broker never got is resolved absent once old enough" do
    {:ok, clock} = Agent.start_link(fn -> Broker.t0() end)

    ctx =
      broker!([faults: [{"place_equity_order", {:http, 503}}]],
        clock: fn -> Agent.get(clock, & &1) end
      )

    assert {:ok, %{status: :unknown}} = run(ctx, "lost")
    assert Decimal.equal?(notional(ctx), d("250"))

    # Still young: it may be on its way.
    assert {:ok, []} = Executor.reconcile(ctx.executor)
    assert Decimal.equal?(notional(ctx), d("250"))

    Agent.update(clock, &DateTime.add(&1, 120, :second))
    assert {:ok, [%{resolution: "absent"}]} = Executor.reconcile(ctx.executor)
    assert Decimal.equal?(notional(ctx), d("0"))
    assert {:ok, %{status: :placed}} = run(ctx, "lost")
  end

  test "an unknown order whose review asked for approval is never taken for absent" do
    ctx =
      broker!([trade_approvals: true, faults: [{"place_equity_order", {:http, 503}}]],
        reconcile_min_age_ms: 0
      )

    assert {:ok, %{status: :unknown}} = run(ctx, "proposal-lost")
    assert {:ok, []} = Executor.reconcile(ctx.executor)
    assert Decimal.equal?(notional(ctx), d("250"))

    assert {:ok, [%{"approval_required" => true, "status" => "unknown"}]} =
             Journal.unresolved(ctx.journal)
  end

  test "unmatchable rows cannot release a reservation or its duplicate fence" do
    ctx = broker!([faults: [{"place_equity_order", {:http, 503}}]], reconcile_min_age_ms: 0)
    assert {:ok, %{status: :unknown}} = run(ctx, "unmatchable")

    Fake.on_call(ctx.fake, "get_equity_orders", fn _args ->
      listed_orders([%{"order_id" => "ord-without-reference"}])
    end)

    assert {:error, %{resolved: [], failures: [%{reason: :incomplete_order_identity}]}} =
             Executor.reconcile(ctx.executor)

    assert Decimal.equal?(notional(ctx), d("250"))
    assert run(ctx, "unmatchable") == {:ok, :duplicate}
  end

  test "unreadable continuation cannot prove absence from otherwise usable rows" do
    ctx = broker!([faults: [{"place_equity_order", {:http, 503}}]], reconcile_min_age_ms: 0)
    assert {:ok, %{status: :unknown}} = run(ctx, "pending-next-page")
    ref = Raxol.Broker.Executor.Place.ref_id("another-order")

    Fake.on_call(ctx.fake, "get_equity_orders", fn _ ->
      listed_orders([%{"order_id" => "ord-known", "ref_id" => ref}], false)
    end)

    assert {:error, %{resolved: [], failures: [%{reason: {:orders, :unreadable_cursor}}]}} =
             Executor.reconcile(ctx.executor)

    assert Decimal.equal?(notional(ctx), d("250"))
    assert {:ok, :duplicate} = run(ctx, "pending-next-page")
  end

  test "a resolution write refusal leaves the reservation across restart" do
    ctx = broker!([faults: [{"place_equity_order", {:http, 503}}]], reconcile_min_age_ms: 0)
    assert {:ok, %{status: :unknown}} = run(ctx, "journal-refusal")
    parent = self()

    Fake.on_call(ctx.fake, "get_equity_orders", fn _args ->
      send(parent, {:listing, self()})
      receive do: (:finish_listing -> listed_orders([]))
    end)

    task = Task.async(fn -> Executor.reconcile(ctx.executor) end)
    assert_receive {:listing, hook}, 2_000
    :sys.replace_state(ctx.journal, &%{&1 | status: {:error, :simulated_write_refusal}})
    send(hook, :finish_listing)

    assert {:error,
            %{
              resolved: [],
              failures: [%{reason: {:journal, {:journal_unavailable, :simulated_write_refusal}}}]
            }} =
             Task.await(task)

    GenServer.stop(ctx.executor)
    GenServer.stop(ctx.journal)
    Broker.start_journal!(ctx.journal_opts)
    assert Decimal.equal?(notional(ctx), d("250"))
    assert {:ok, [%{"intent_id" => "journal-refusal"}]} = Journal.unresolved(ctx.journal)
  end

  defp listed_orders(orders, cursor \\ nil) do
    {:result,
     %{
       "isError" => false,
       "content" => [
         %{"type" => "text", "text" => Jason.encode!(%{"orders" => orders, "next" => cursor})}
       ]
     }}
  end

  test "only the executor may resolve a group" do
    ctx = broker!([faults: [{"place_equity_order", {:http, 503}}]], reconcile_min_age_ms: 0)
    assert {:ok, %{status: :unknown}} = run(ctx, "forged")
    {:ok, [%{"group_id" => gid}]} = Journal.unresolved(ctx.journal)

    assert Journal.resolve(gid, "absent", %{}, ctx.journal) == {:error, {:not_claimant, gid}}
    assert Decimal.equal?(notional(ctx), d("250"))
  end

  test "a declined or expired proposal releases the cap; an approved one keeps counting" do
    ctx = broker!(trade_approvals: true)

    for id <- ~w(declined expired approved pending),
        do: assert({:ok, %{status: :pending_approval}} = run(ctx, id))

    assert Decimal.equal?(notional(ctx), d("1000"))

    [declined, expired, approved, _pending] =
      Enum.map(Fake.approvals(ctx.fake), & &1["approval_id"])

    Fake.resolve_approval(ctx.fake, declined, "declined")
    Fake.resolve_approval(ctx.fake, expired, "expired")
    Fake.resolve_approval(ctx.fake, approved, "approved")

    assert {:ok, resolved} = Executor.reconcile(ctx.executor)

    assert Enum.sort(Enum.map(resolved, &{&1.intent_id, &1.resolution})) ==
             [{"approved", "approved"}, {"declined", "declined"}, {"expired", "expired"}]

    assert Decimal.equal?(notional(ctx), d("500"))

    assert {:ok, [%{"intent_id" => "pending", "status" => "pending_approval"}]} =
             Journal.unresolved(ctx.journal)

    approval =
      Enum.find(
        Broker.records(ctx.path),
        &(&1["type"] == "resolve" and &1["resolution"] == "approved")
      )

    assert approval["detail"]["order_id"] =~ "ord-"
  end

  test "conflicting approval aliases stay durably unresolved and reserved after restart" do
    ctx = broker!(trade_approvals: true)
    assert {:ok, %{status: :pending_approval}} = run(ctx, "pending-correlation")
    [%{"approval_id" => id}] = Fake.approvals(ctx.fake)

    Fake.on_call(ctx.fake, "get_trade_approvals", fn _ ->
      decoded = %{
        "approvals" => [
          %{"approval_id" => "different-proposal", "id" => id, "state" => "declined"}
        ]
      }

      {:result,
       %{
         "isError" => false,
         "content" => [
           %{"type" => "text", "text" => Jason.encode!(decoded)}
         ]
       }}
    end)

    assert {:error, %{resolved: [], failures: [%{reason: :ambiguous_approval_identity}]}} =
             Executor.reconcile(ctx.executor)

    assert {:ok, [%{"reconcile_issue" => "ambiguous_approval_identity"}]} =
             Journal.unresolved(ctx.journal)

    assert Decimal.equal?(notional(ctx), d("250"))

    assert {:ok, [%{"outcome" => "pending_approval"}] = recent} = Journal.recent(ctx.journal)

    GenServer.stop(ctx.executor)
    GenServer.stop(ctx.journal)
    Broker.start_journal!(ctx.journal_opts)
    assert Journal.recent(ctx.journal) == {:ok, recent}

    assert {:ok, [%{"reconcile_issue" => "ambiguous_approval_identity"}]} =
             Journal.unresolved(ctx.journal)

    assert Decimal.equal?(notional(ctx), d("250"))
    executor = Broker.executor!(ctx.journal, ctx.fake)
    assert {:ok, :duplicate} = run(%{ctx | executor: executor}, "pending-correlation")
    assert Enum.count(Broker.records(ctx.path), &(&1["type"] == "reconcile_issue")) == 1
  end

  test "resolutions survive a journal restart" do
    ctx = broker!([faults: [{"place_equity_order", {:http, 503}}]], reconcile_min_age_ms: 0)
    assert {:ok, %{status: :unknown}} = run(ctx, "lost")
    assert {:ok, [_]} = Executor.reconcile(ctx.executor)

    pid = GenServer.whereis(ctx.journal)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}
    Broker.start_journal!(ctx.journal_opts)

    assert Decimal.equal?(notional(ctx), d("0"))
    assert Journal.unresolved(ctx.journal) == {:ok, []}
  end
end
