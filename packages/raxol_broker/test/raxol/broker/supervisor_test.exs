defmodule Raxol.Broker.SupervisorTest do
  use ExUnit.Case, async: true

  alias Raxol.Broker.{Executor, Intent, Journal, PolicyFile}
  alias Raxol.Broker.Policy.Context
  alias Raxol.Broker.MCP.Fake

  @moduletag :capture_log

  setup do
    base = Path.join(System.tmp_dir!(), "broker-sup-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)
    {:ok, path: Path.join(base, "journal")}
  end

  test "restarts a crashed journal on the same path", %{path: path} do
    journal = :"broker_sup_journal_#{System.unique_integer([:positive])}"

    sup =
      start_supervised!(
        {Raxol.Broker.Supervisor,
         name: :"broker_sup_#{System.unique_integer([:positive])}",
         journal: [name: journal, path: path]}
      )

    first = Process.whereis(journal)
    second = kill_and_restart(sup, Journal, first)
    assert second != first
    assert :ok == Journal.verify(journal)
  end

  test "a journal crash restarts the executor, which closes the ASK it had parked",
       %{path: path} do
    journal = :"broker_sup_journal_#{System.unique_integer([:positive])}"
    executor = :"broker_sup_executor_#{System.unique_integer([:positive])}"
    server = Fake.start()
    Fake.warnings(server, ["halted"])
    {:ok, policy} = PolicyFile.new(Decimal.new("1000"), Decimal.new("5000"))

    sup =
      start_supervised!(
        {Raxol.Broker.Supervisor,
         name: :"broker_sup_#{System.unique_integer([:positive])}",
         journal: [name: journal, path: path, clock: &Raxol.Broker.Test.Broker.t0/0],
         executor: [
           name: executor,
           session: Fake.session(server),
           account_number: "FAKE-0001",
           clock: &Raxol.Broker.Test.Broker.t0/0,
           policy: policy
         ]}
      )

    assert :ok = Executor.await_port(executor)
    :ok = Raxol.Broker.Test.Broker.arm!(journal)

    {:ok, intent} =
      Intent.limit(:buy, "AAPL", Decimal.new("2"), Decimal.new("125"),
        provenance: :strategy,
        id: "sup-parked"
      )

    context = %Context{
      policy: policy,
      portfolio_value: Decimal.new("100000"),
      start_of_day_value: Decimal.new("100000"),
      day_pnl: Decimal.new("0"),
      quotes: %{"AAPL" => Decimal.new("125")},
      market_session: :regular
    }

    assert {:ask, gid, _prompts} = Executor.run(executor, intent, context)
    assert {:ok, [^gid]} = Journal.open_groups(journal)

    old_executor = Process.whereis(executor)
    executor_ref = Process.monitor(old_executor)
    kill_and_restart(sup, Journal, Process.whereis(journal))
    assert_receive {:DOWN, ^executor_ref, :process, ^old_executor, _reason}
    new_executor = child(sup, Executor)
    assert is_pid(new_executor) and new_executor != old_executor
    assert :ok = Executor.await_port(executor)
    assert Executor.parked(executor) == []
    assert Journal.open_groups(journal) == {:ok, []}
    assert Fake.calls(server, "place_") == []
  end

  test "an executor bound to another journal is refused", %{path: path} do
    assert {:error, {:journal_mismatch, :elsewhere}} =
             Raxol.Broker.Supervisor.start_link(
               name: :"broker_sup_#{System.unique_integer([:positive])}",
               journal: [
                 name: :"broker_sup_journal_#{System.unique_integer([:positive])}",
                 path: path
               ],
               executor: [journal: :elsewhere, session: [], account_number: "ACC-1"]
             )
  end

  test "the executor's shutdown outlasts an order call" do
    {:ok, policy} = PolicyFile.new(Decimal.new("1000"), Decimal.new("5000"))

    {:ok, {_flags, children}} =
      Raxol.Broker.Supervisor.init(
        journal: [name: :j, path: "unused"],
        executor: [session: [], account_number: "ACC-1", policy: policy, place_timeout: 60_000]
      )

    %{shutdown: shutdown} = Enum.find(children, &(&1.id == Executor))
    assert is_integer(shutdown) and shutdown >= 60_000
  end

  test "an unreachable endpoint survives a journal crash and refuses runs", %{path: path} do
    journal = :"broker_sup_journal_#{System.unique_integer([:positive])}"
    executor = :"broker_sup_executor_#{System.unique_integer([:positive])}"
    server = Fake.start()
    {:ok, policy} = PolicyFile.new(Decimal.new("1000"), Decimal.new("5000"))

    session =
      server
      |> Fake.session()
      |> Keyword.put(:resolver, fn _host, _family -> {:error, :nxdomain} end)

    sup =
      start_supervised!(
        {Raxol.Broker.Supervisor,
         name: :"broker_sup_#{System.unique_integer([:positive])}",
         journal: [name: journal, path: path],
         executor: [name: executor, session: session, account_number: "FAKE-0001", policy: policy]}
      )

    sup_ref = Process.monitor(sup)

    for _crash <- 1..2 do
      old_executor = child(sup, Executor)
      executor_ref = Process.monitor(old_executor)
      kill_and_restart(sup, Journal, child(sup, Journal))
      assert_receive {:DOWN, ^executor_ref, :process, ^old_executor, _reason}
    end

    refute_received {:DOWN, ^sup_ref, _, _, _}
    assert Process.alive?(sup)
    assert is_pid(child(sup, Journal))
    assert is_pid(child(sup, Executor))

    {:ok, intent} =
      Intent.limit(:buy, "AAPL", Decimal.new("1"), Decimal.new("125"),
        provenance: :strategy,
        id: "sup-not-ready"
      )

    assert {:error, :port_not_ready} = Executor.run(executor, intent, %Context{policy: policy})
    assert Journal.open_groups(journal) == {:ok, []}
    assert Fake.calls(server, "") == []
  end

  for {description, failure} <- [{"whose resolver raises", :raise}, {"killed mid-connect", :kill}] do
    test "a client #{description} leaves the executor and the root up", %{path: path} do
      verify_connect_failure(path, unquote(failure))
    end
  end

  test "a feed crash restarts the strategy supervisor, which restores its strategies",
       %{path: path} do
    alias Raxol.Broker.{Feed, Strategy}
    alias Raxol.Broker.MCP.Client

    id = System.unique_integer([:positive])
    journal = :"broker_sup_journal_#{id}"
    strategies = :"broker_sup_strategies_#{id}"
    server = Fake.start(quotes: %{"F" => "9.80"})
    {:ok, policy} = PolicyFile.new(Decimal.new("1000"), Decimal.new("5000"))

    sup =
      start_supervised!(
        {Raxol.Broker.Supervisor,
         name: :"broker_sup_#{id}",
         journal: [name: journal, path: path],
         executor: [
           name: :"broker_sup_executor_#{id}",
           session: Fake.session(server),
           account_number: "ACC-1",
           policy: policy
         ],
         client: Fake.client_opts(server, name: :"broker_sup_client_#{id}"),
         feed: [name: :"broker_sup_feed_#{id}", bucket: [name: :"broker_sup_bucket_#{id}"]],
         strategies: [name: strategies]}
      )

    {:ok, spec} = Strategy.spec("dip_buy", %{"symbol" => "F", "usd" => "25"})
    :ok = Strategy.Supervisor.add(spec, journal: journal, supervisor: strategies)
    [{before, _}] = Strategy.Supervisor.running(strategies)

    _feed = kill_and_restart(sup, Feed, child(sup, Feed))
    restorer = child(Process.whereis(strategies), Strategy.Restorer)
    :sys.get_state(restorer)

    assert [{after_restart, %{id: "dip_buy-F"}}] = Strategy.Supervisor.running(strategies)
    assert after_restart != before
    assert is_pid(child(sup, Client))
  end

  test "executor account automatically captures using the configured read client", %{path: path} do
    id = System.unique_integer([:positive])
    journal = :"broker_baseline_journal_#{id}"
    client = :"broker_baseline_client_#{id}"
    fake = Fake.start(portfolio: %{"total_value" => "1000", "currency" => "USD"})
    {clock, _agent} = Raxol.Broker.Test.Broker.clock(~U[2026-10-02 04:00:00Z])
    owner = self()

    _sup =
      start_supervised!(
        {Raxol.Broker.Supervisor,
         name: :"broker_baseline_sup_#{id}",
         journal: [name: journal, path: path, clock: clock],
         executor: [
           name: :"broker_baseline_executor_#{id}",
           session: Fake.session(fake),
           account_number: "FAKE-0001",
           clock: clock,
           policy: Raxol.Broker.Test.Broker.policy()
         ],
         client: Fake.client_opts(fake, name: client),
         daily_baseline: [schedule: fn delay -> send(owner, {:baseline_scheduled, delay}) end]}
      )

    assert_receive {:baseline_scheduled, 86_400_000}, 5_000

    assert Journal.day_baseline("FAKE-0001", ~U[2026-10-02 04:00:00Z], journal) ==
             {:ok, Decimal.new("1000")}

    assert Fake.calls(fake, "get_portfolio") == ["get_portfolio"]
  end

  defp verify_connect_failure(path, failure) do
    journal = :"broker_sup_journal_#{System.unique_integer([:positive])}"
    executor = :"broker_sup_executor_#{System.unique_integer([:positive])}"
    server = Fake.start()
    {:ok, policy} = PolicyFile.new(Decimal.new("1000"), Decimal.new("5000"))
    test_pid = self()
    gate = make_ref()

    session =
      server
      |> Fake.session()
      |> Keyword.put(:resolver, fn _host, _family ->
        test_ref = Process.monitor(test_pid)
        send(test_pid, {gate, self()})

        receive do
          {^gate, :raise} -> raise "resolver blew up"
          {:DOWN, ^test_ref, :process, ^test_pid, _} -> exit(:shutdown)
        end
      end)

    sup =
      start_supervised!(
        {Raxol.Broker.Supervisor,
         name: :"broker_sup_#{System.unique_integer([:positive])}",
         journal: [name: journal, path: path],
         executor: [
           name: executor,
           session: session,
           account_number: "FAKE-0001",
           policy: policy,
           reconnect_ms: 60_000
         ]}
      )

    sup_ref = Process.monitor(sup)
    pid = child(sup, Executor)
    executor_ref = Process.monitor(pid)

    assert_receive {^gate, client}, 5_000

    assert %{
             connect: %Task{pid: connect},
             port: {_mod, %{pid: ^client}},
             port_status: :connecting
           } =
             :sys.get_state(pid)

    # A client exit also unblocks the task's call. Hold the task so its result
    # cannot win the race with the linked EXIT that this test exercises.
    assert :erlang.suspend_process(connect)
    connect_ref = Process.monitor(connect)
    client_ref = Process.monitor(client)

    :ok =
      :sys.install(
        pid,
        {fn
           _state, {:in, {:EXIT, ^client, _reason}}, _name ->
             send(test_pid, {gate, :client_exit})
             :done

           state, _event, _name ->
             state
         end, nil}
      )

    reason =
      case failure do
        :raise ->
          send(client, {gate, :raise})

          assert_receive {:DOWN, ^client_ref, :process, ^client,
                          {%RuntimeError{message: "resolver blew up"}, _stack}}

          RuntimeError

        :kill ->
          Process.exit(client, :kill)
          assert_receive {:DOWN, ^client_ref, :process, ^client, :killed}
          :killed
      end

    # A client DOWN reaches the test independently of the executor's EXIT.
    # After the executor sees the EXIT, a system call observes its new state.
    assert_receive {^gate, :client_exit}

    assert %{connect: nil, port: nil, port_status: {:down, {:port_exited, ^reason}}} =
             :sys.get_state(pid)

    assert_receive {:DOWN, ^connect_ref, :process, ^connect, :killed}

    refute_received {:DOWN, ^executor_ref, _, _, _}
    refute_received {:DOWN, ^sup_ref, _, _, _}
    assert child(sup, Executor) == pid
    assert Executor.await_port(executor, 0) == {:error, :port_not_ready}
    assert Fake.calls(server, "") == []
  end

  # Kills the `module` child, waits for it to go down, then reads the restarted
  # child. The supervisor restarts while handling the EXIT, so the call that
  # follows the :DOWN sees the new pid without polling.
  defp kill_and_restart(sup, module, old) do
    ref = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old, :killed}
    new = child(sup, module)
    assert is_pid(new) and new != old
    new
  end

  defp child(sup, module) do
    Enum.find_value(Supervisor.which_children(sup), fn
      {_id, pid, _type, [^module]} -> pid
      _other -> nil
    end)
  end
end
