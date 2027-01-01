defmodule Raxol.Broker.AgentTurnDeadlineTest do
  use Raxol.Broker.Test.ExecutorCase, async: true

  alias Raxol.Agent.{AIBackend, BenchmarkProfile}
  alias Raxol.Agent.Backend.Mock
  alias Raxol.Broker.{AgentTurn, Executor}
  alias Raxol.Broker.AgentTurn.Meter
  alias Raxol.Broker.MCP.{Client, Fake}
  alias Raxol.Broker.Test.ExecutorCase

  @account ExecutorCase.account()
  @order %{
    "symbol" => "AAPL",
    "side" => "buy",
    "type" => "limit",
    "quantity" => "1",
    "limit_price" => "125"
  }
  @turn_timeout 450

  defmodule GateBackend do
    @moduledoc false
    @behaviour AIBackend

    @impl true
    def complete(_messages, opts) do
      if opts[:trap_exit], do: Process.flag(:trap_exit, true)
      send(opts[:test], {:backend_started, self()})
      receive do: (:proceed -> {:ok, %{content: "done"}})
    end

    @impl true
    defdelegate stream(messages, opts), to: Mock
    @impl true
    defdelegate available?(), to: Mock
    @impl true
    defdelegate name(), to: Mock
    @impl true
    defdelegate capabilities(), to: Mock
  end

  setup ctx do
    fake = Fake.start(trade_approvals: true)
    client = start_supervised!({Client, Fake.client_opts(fake)})
    %{ctx | server: fake} |> Map.put(:client, client)
  end

  test "a queued proposal expires while a different live request owns the executor", ctx do
    gate_tool(ctx.server, "review_equity_order", :review_held)
    executor = start_executor!(ctx, policy: allowing_policy())
    first = Task.async(fn -> Executor.run(executor, limit("existing"), context()) end)
    assert_receive {:review_held, reviewer}, 1_000

    pending = Task.async(fn -> hosted(ctx, executor, "queued") end)
    wait_for(fn -> :queue.len(:sys.get_state(executor).queue) == 1 end)
    assert {:error, :timeout} = pending |> Task.await() |> List.last()

    send(reviewer, :proceed)
    assert {:ok, %{status: :pending_approval}} = Task.await(first)
    assert [] == Executor.parked(executor)
    assert [_] = Fake.calls(ctx.server, "place_")
    assert Fake.orders(ctx.server) == []
  end

  test "deadline expiry at the last staged clock blocks the first handoff and adds no model call",
       ctx do
    test = self()
    {:ok, gate} = Agent.start_link(fn -> false end)

    clock = fn ->
      if Agent.get_and_update(gate, &{&1, false}), do: stop_at(test, :clock_held)
      ExecutorCase.t0()
    end

    Fake.on_call(ctx.server, "review_equity_order", fn _ ->
      Agent.update(gate, fn _ -> true end)
      :answer
    end)

    executor = start_executor!(ctx, policy: allowing_policy(), clock: clock)
    meter = meter!()
    pending = Task.async(fn -> hosted(ctx, executor, "staged", meter: meter) end)
    assert_receive {:clock_held, clock_process}, 1_000

    assert {:error, :timeout} = pending |> Task.await() |> List.last()

    assert %{calls: 1, input_tokens: input, output_tokens: 0, cost_usd: cost} =
             Meter.snapshot(meter)

    assert input > 0 and cost > 0

    send(clock_process, :proceed)
    wait_for(fn -> :sys.get_state(executor).busy == nil end)
    assert Fake.calls(ctx.server, "place_") == []
    assert Fake.orders(ctx.server) == []
  end

  test "a timeout after handoff leaves the executor to record the provider outcome", ctx do
    gate_tool(ctx.server, "place_equity_order", :place_held)
    executor = start_executor!(ctx, policy: allowing_policy())
    pending = Task.async(fn -> hosted(ctx, executor, "after-handoff") end)
    assert_receive {:place_held, provider}, 1_000
    assert {:error, :timeout} = pending |> Task.await() |> List.last()

    send(provider, :proceed)
    wait_for(fn -> length(Fake.approvals(ctx.server)) == 1 end)
    assert [_] = Fake.calls(ctx.server, "place_")
    assert Fake.orders(ctx.server) == []
  end

  test "a blocked model completion leaves exactly one unresolved usage attempt", ctx do
    executor = start_executor!(ctx, policy: allowing_policy())
    meter = meter!()
    test = self()

    pending =
      Task.async(fn ->
        AgentTurn.run("Recorded wait.", binding(ctx, executor, "model-wait"),
          backend: GateBackend,
          backend_opts: [test: test],
          meter: meter,
          timeout: @turn_timeout
        )
      end)

    assert_receive {:backend_started, worker}, 1_000
    monitor = Process.monitor(worker)
    assert [{:error, :timeout}] = Task.await(pending)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}

    assert %{calls: 1, input_tokens: nil, output_tokens: nil, cost_usd: nil} =
             Meter.snapshot(meter)

    assert Fake.calls(ctx.server, "place_") == []
  end

  test "killing a host during backend work settles and removes exactly one pending receipt",
       ctx do
    executor = start_executor!(ctx, policy: allowing_policy())
    meter = meter!()
    test = self()

    {host, monitor} =
      spawn_monitor(fn ->
        AgentTurn.run("Cancellation fixture.", binding(ctx, executor, "dead-backend"),
          backend: GateBackend,
          backend_opts: [test: test, trap_exit: true],
          meter: meter
        )
      end)

    assert_receive {:backend_started, worker}, 1_000
    worker_monitor = Process.monitor(worker)
    Process.exit(host, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^host, :killed}
    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, :killed}

    assert_meter_settled(meter)

    assert %{calls: 1, input_tokens: nil, output_tokens: nil, cost_usd: nil} =
             Meter.snapshot(meter)
  end

  test "killing a host during a tool wait retains its completed response and removes the receipt",
       ctx do
    gate_tool(ctx.server, "review_equity_order", :review_held)
    executor = start_executor!(ctx, policy: allowing_policy())
    meter = meter!()

    {host, monitor} = spawn_monitor(fn -> hosted(ctx, executor, "dead-tool", meter: meter) end)
    assert_receive {:review_held, reviewer}, 1_000
    Process.exit(host, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^host, :killed}
    send(reviewer, :proceed)

    assert_meter_settled(meter)

    assert %{calls: 1, input_tokens: input, output_tokens: 0, cost_usd: cost} =
             Meter.snapshot(meter)

    assert input > 0 and cost > 0
    wait_for(fn -> :sys.get_state(executor).busy == nil end)
    assert Fake.calls(ctx.server, "place_") == []
  end

  test "close before worker exit retains a final receipt or settles its absence exactly once" do
    rates = %{"mock-1" => %BenchmarkProfile{cost_per_mtok_in: 1.0, cost_per_mtok_out: 2.0}}

    for finish? <- [true, false] do
      meter = start_supervised!({Meter, rates: rates}, id: {:closing, finish?})
      test = self()
      turn = make_ref()
      Meter.open(meter, turn)

      {worker, monitor} =
        spawn_monitor(fn ->
          Meter.observe(meter, turn, :started)
          send(test, :pending)

          receive do
            :release ->
              if finish? do
                Meter.observe(
                  meter,
                  turn,
                  {:finished, %{model: "mock-1", usage: %{input_tokens: 7, output_tokens: 2}}}
                )
              end
          end
        end)

      assert_receive :pending
      close = :gen_server.send_request(meter, {:close, turn})
      another_close = :gen_server.send_request(meter, {:close, turn})
      # A subsequent call from this sender proves both closes were handled.
      before_exit = Meter.snapshot(meter)
      send(worker, :release)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
      assert {:reply, :ok} = :gen_server.wait_response(close, 1_000)
      assert {:reply, :ok} = :gen_server.wait_response(another_close, 1_000)

      expected = if finish?, do: {7, 2}, else: {nil, nil}

      assert %{calls: 1, input_tokens: input, output_tokens: output, cost_usd: cost} =
               Meter.snapshot(meter)

      assert {input, output} == expected
      if finish?, do: assert_in_delta(cost, 0.000011, 1.0e-12), else: assert(is_nil(cost))
      assert %{calls: 0} = before_exit
      assert_meter_settled(meter)
    end
  end

  test "explicit close and process DOWN settle only once and leave other turns usable" do
    for first <- [:close, :down] do
      meter = start_supervised!({Meter, []}, id: first)
      owner = self()
      turn = make_ref()

      {worker, monitor} =
        spawn_monitor(fn ->
          Meter.open(meter, turn)
          Meter.observe(meter, turn, :started)
          send(owner, :pending)
          receive do: (:stop -> :ok)
        end)

      assert_receive :pending
      close = if first == :close, do: :gen_server.send_request(meter, {:close, turn})
      _ = Meter.snapshot(meter)
      send(worker, :stop)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
      if close, do: assert({:reply, :ok} = :gen_server.wait_response(close, 1_000))
      assert_meter_settled(meter)
      Meter.close(meter, turn)
      assert %{calls: 1, cost_usd: nil} = Meter.snapshot(meter)

      other = make_ref()
      Meter.open(meter, other)
      Meter.observe(meter, other, :started)
      Meter.observe(meter, other, {:finished, %{usage: %{input_tokens: 0, output_tokens: 0}}})
      Meter.close(meter, other)
      assert %{calls: 2} = Meter.snapshot(meter)
      assert_meter_settled(meter)
    end
  end

  test "an owner that goes down before any model attempt leaves no registration or usage" do
    meter = meter!()
    {owner, ref} = spawn_monitor(fn -> Meter.open(meter, make_ref()) end)
    assert_receive {:DOWN, ^ref, :process, ^owner, :normal}
    assert_meter_settled(meter)
    assert %{calls: 0, input_tokens: 0, output_tokens: 0, cost_usd: 0.0} = Meter.snapshot(meter)
  end

  defp assert_meter_settled(meter) do
    wait_for(fn ->
      case :sys.get_state(meter) do
        %{turns: turns, monitors: monitors} -> map_size(turns) == 0 and map_size(monitors) == 0
        _old_state -> false
      end
    end)

    assert {:monitors, []} = Process.info(meter, :monitors)
  end

  defp gate_tool(fake, tool, tag) do
    test = self()

    Fake.on_call(fake, tool, fn _ ->
      stop_at(test, tag)
      :answer
    end)
  end

  defp stop_at(test, tag) do
    send(test, {tag, self()})
    receive do: (:proceed -> :ok)
  end

  defp hosted(ctx, executor, id, opts \\ []) do
    proposal = %{"id" => "fixture", "name" => "broker_propose_equity", "arguments" => @order}

    AgentTurn.run(
      "Fixture proposal.",
      binding(ctx, executor, id),
      [backend: Mock, backend_opts: [tool_calls: [proposal]], timeout: @turn_timeout] ++ opts
    )
  end

  defp binding(ctx, executor, id),
    do: %{client: ctx.client, executor: executor, account_number: @account, intent_id: id}

  defp meter! do
    profile = %BenchmarkProfile{cost_per_mtok_in: 1.0, cost_per_mtok_out: 2.0}
    start_supervised!({Meter, rates: %{"mock-1" => profile}})
  end

  defp allowing_policy, do: Keyword.put(policy(), :llm_ask_above, d("125"))

  defp wait_for(check, attempts \\ 100)
  defp wait_for(_check, 0), do: flunk("fixture gate was not reached")

  defp wait_for(check, attempts) do
    unless check.() do
      Process.sleep(4)
      wait_for(check, attempts - 1)
    end
  end
end
