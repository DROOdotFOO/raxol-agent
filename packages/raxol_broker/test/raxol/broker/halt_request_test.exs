defmodule Raxol.Broker.HaltRequestTest do
  use ExUnit.Case, async: true

  alias Raxol.Broker.{Executor, HaltRequest, Intent, Journal, Mode}
  alias Raxol.Broker.MCP.Fake
  alias Raxol.Broker.Policy.Context
  alias Raxol.Broker.Test.Broker

  @moduletag :capture_log

  test "a halt marker blocks sending before the worker polls" do
    ctx = Broker.journal!()
    :ok = Broker.arm!(ctx.journal)
    :ok = HaltRequest.request(ctx.path)
    assert Mode.current(ctx.journal) == :disarmed
    assert {:ok, :armed, _latest_record} = Journal.mode(ctx.journal)
    assert Bitwise.band(File.stat!(HaltRequest.path(ctx.path)).mode, 0o777) == 0o600
  end

  test "a not-ready executor retains the marker without repeated journal writes" do
    ctx = Broker.journal!()
    fake = Fake.start(faults: [{"initialize", :hold}])

    executor =
      start_supervised!(
        {Executor,
         journal: ctx.journal,
         session: Fake.session(fake),
         account_number: "FAKE-0001",
         policy: Broker.policy(),
         clock: &Broker.t0/0}
      )

    :ok = Broker.arm!(ctx.journal)
    :ok = HaltRequest.request(ctx.path)

    worker =
      start_supervised!(
        {HaltRequest,
         path: ctx.path, journal: ctx.journal, executor: executor, strategies: :no_strategies}
      )

    :erlang.trace(worker, true, [:receive])
    assert %{disarmed: true, task: %{ref: ref}} = :sys.get_state(worker)
    before = Broker.records(ctx.path)

    for _ <- 1..10 do
      send(worker, :poll)
      assert %{task: %{ref: ^ref}} = :sys.get_state(worker)
    end

    assert Broker.records(ctx.path) == before
    assert File.exists?(HaltRequest.path(ctx.path))
    assert Mode.current(ctx.journal) == :disarmed

    Fake.release(fake)
    assert_receive {:trace, ^worker, :receive, {:halt_result, _, {:ok, _summary}}}, 5_000
    :sys.get_state(worker)
    refute File.exists?(HaltRequest.path(ctx.path))
    assert Enum.count(Broker.records(ctx.path), &(&1["type"] == "halt")) == 1
  end

  test "a second OS process requests a kill despite the journal writer lock" do
    ctx = Broker.journal!()
    fake = Fake.start()
    executor = Broker.executor!(ctx.journal, fake)
    :ok = Broker.arm!(ctx.journal)

    {:ok, intent} = Intent.limit(:buy, "AAPL", Broker.d("1"), Broker.d("125"), provenance: :human)
    assert {:ok, %{status: :placed}} = Executor.run(executor, intent, %Context{})

    worker =
      start_supervised!(
        {HaltRequest,
         path: ctx.path, journal: ctx.journal, executor: executor, strategies: :no_strategies}
      )

    :erlang.trace(worker, true, [:receive])

    {output, status} =
      System.cmd("mix", ["raxol.broker.kill", "--journal", ctx.path],
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "halt requested"
    assert Mode.current(ctx.journal) == :disarmed

    assert_receive {:trace, ^worker, :receive, {:halt_result, _, {:ok, summary}}}, 5_000
    assert [%{outcome: "placed"}] = summary.results
    :sys.get_state(worker)
    assert [%{"state" => "cancelled"}] = Fake.orders(fake)
  end

  test "incomplete listings are durable and leave the halt marker pending" do
    ctx = Broker.journal!()
    fake = Fake.start(faults: [{"get_trade_approvals", {:http, 503}, 3}])
    executor = Broker.executor!(ctx.journal, fake)
    :ok = Broker.arm!(ctx.journal)

    worker =
      start_supervised!(
        {HaltRequest,
         path: ctx.path, journal: ctx.journal, executor: executor, strategies: :no_strategies}
      )

    :erlang.trace(worker, true, [:receive])
    :ok = HaltRequest.request(ctx.path)
    send(worker, :poll)

    assert_receive {:trace, ^worker, :receive, {:halt_result, _, {:ok, %{complete: false}}}},
                   5_000

    assert %{task: nil} = :sys.get_state(worker)
    assert File.exists?(HaltRequest.path(ctx.path))

    assert [%{"complete" => false, "approvals" => %{"status" => "incomplete"}}] =
             Enum.filter(Broker.records(ctx.path), &(&1["type"] == "halt"))

    GenServer.stop(worker)
    GenServer.stop(executor)
    GenServer.stop(ctx.journal)
    Broker.start_journal!(ctx.journal_opts)
    assert Journal.halt_pending?(ctx.journal)
    assert is_binary(Journal.halt_incomplete(ctx.journal))
    File.rm!(HaltRequest.path(ctx.path))
    assert Journal.halt_pending?(ctx.journal)
  end

  test "a still-open acknowledged order keeps the marker until a clean sweep" do
    ctx = Broker.journal!()
    fake = Fake.start(trade_approvals: true)
    executor = Broker.executor!(ctx.journal, fake)
    :ok = Broker.arm!(ctx.journal)

    for _ <- 1..2 do
      {:ok, intent} =
        Intent.limit(:buy, "AAPL", Broker.d("1"), Broker.d("125"), provenance: :human)

      assert {:ok, %{status: :pending_approval}} = Executor.run(executor, intent, %Context{})
    end

    [first, _pending] = Fake.approvals(fake)
    :ok = Fake.resolve_approval(fake, first["approval_id"], "approved")
    [%{"order_id" => id} = open_order] = Fake.orders(fake)

    Fake.on_call(fake, "get_equity_orders", fn
      %{"state" => "queued"} ->
        {:result,
         %{
           "isError" => false,
           "content" => [
             %{"type" => "text", "text" => Jason.encode!(%{"orders" => [open_order]})}
           ]
         }}

      _ ->
        :answer
    end)

    options = [
      path: ctx.path,
      journal: ctx.journal,
      executor: executor,
      strategies: :no_strategies
    ]

    worker = start_supervised!({HaltRequest, options})
    :erlang.trace(worker, true, [:receive])
    :ok = HaltRequest.request(ctx.path)
    send(worker, :poll)

    assert_receive {:trace, ^worker, :receive,
                    {:halt_result, _, {:ok, %{complete: false} = summary}}},
                   5_000

    assert {:error, {:incomplete, [^id], [{:orders_still_open_after_cleanup, [^id]}]}} =
             summary.orders

    assert Enum.map(summary.results, & &1.outcome) == ["placed", "placed"]
    assert %{task: nil} = :sys.get_state(worker)
    assert File.exists?(HaltRequest.path(ctx.path))
    assert Journal.halt_pending?(ctx.journal)
    assert Fake.calls(fake, "cancel_") == ["cancel_equity_order"]

    stop_supervised!(HaltRequest)
    Fake.on_call(fake, "get_equity_orders", fn _ -> :answer end)
    worker = start_supervised!({HaltRequest, options})
    :erlang.trace(worker, true, [:receive])
    assert_receive {:trace, ^worker, :receive, {:halt_result, _, {:ok, %{complete: true}}}}, 5_000
    :sys.get_state(worker)
    refute File.exists?(HaltRequest.path(ctx.path))
    refute Journal.halt_pending?(ctx.journal)
    assert Fake.calls(fake, "cancel_") == ["cancel_equity_order"]
  end

  test "a refused final journal write cannot acknowledge or remove the marker" do
    ctx = Broker.journal!()
    fake = Fake.start()
    executor = Broker.executor!(ctx.journal, fake)

    Fake.on_call(fake, "get_equity_orders", fn
      %{"state" => "partially_filled"} ->
        :sys.replace_state(ctx.journal, &%{&1 | status: {:error, :simulated_write_refusal}})
        :answer

      _ ->
        :answer
    end)

    worker =
      start_supervised!(
        {HaltRequest,
         path: ctx.path, journal: ctx.journal, executor: executor, strategies: :no_strategies}
      )

    :erlang.trace(worker, true, [:receive])
    :ok = HaltRequest.request(ctx.path)
    send(worker, :poll)

    assert_receive {:trace, ^worker, :receive, {:halt_result, _, {:error, summary}}}, 5_000

    assert %{complete: false, journal_error: {:journal_unavailable, :simulated_write_refusal}} =
             summary

    assert %{task: nil} = :sys.get_state(worker)
    assert File.exists?(HaltRequest.path(ctx.path))
    assert is_binary(Journal.halt_incomplete(ctx.journal))
  end

  test "symlinks, shared directories and nonprivate markers are refused" do
    ctx = Broker.journal!()
    marker = HaltRequest.path(ctx.path)
    target = Path.join(ctx.base, "unrelated")
    File.write!(target, "not a halt")
    File.ln_s!(target, marker)
    assert {:error, :untrusted_halt_request} = HaltRequest.request(ctx.path)
    assert File.read!(target) == "not a halt"
    File.rm!(marker)

    File.write!(marker, "")
    File.chmod!(marker, 0o644)
    assert {:error, :untrusted_halt_request} = HaltRequest.request(ctx.path)
    File.rm!(marker)

    File.chmod!(ctx.path, 0o770)
    assert {:error, :untrusted_halt_directory} = HaltRequest.request(ctx.path)
    refute File.exists?(marker)
  end
end
