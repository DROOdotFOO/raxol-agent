defmodule Raxol.Broker.Test.Broker do
  @moduledoc """
  Real processes for broker tests: a journal in a fresh temporary directory
  and an executor on a `Raxol.Broker.MCP.Fake` session, both started under
  the test's supervisor.
  """

  import ExUnit.Callbacks
  import ExUnit.Assertions

  alias Raxol.Agent.Journal.FileStore
  alias Raxol.Broker.{DailyBaseline, Executor, Journal, MarketCalendar, PolicyFile}
  alias Raxol.Broker.MCP.{Client, Fake}

  @t0 ~U[2026-10-02 14:30:00.000000Z]

  @doc "A fixed instant tests use as now."
  def t0, do: @t0

  def d(value), do: Decimal.new(value)

  def policy(per_order \\ "1000", cap \\ "5000", extra \\ []) do
    {:ok, policy} = PolicyFile.new(d(per_order), d(cap))
    Keyword.merge(policy, extra)
  end

  @doc """
  Start a journal in a temporary directory: `%{journal, path, journal_opts,
  base}`. `opts` are merged into the journal options (e.g. `:clock`).
  """
  def journal!(opts \\ []) do
    base = Path.join(System.tmp_dir!(), "broker-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)

    name = :"broker_test_journal_#{System.unique_integer([:positive])}"
    path = Path.join(base, "journal")
    journal_opts = Keyword.merge([name: name, path: path, clock: fn -> @t0 end], opts)
    start_journal!(journal_opts)
    %{journal: name, path: path, journal_opts: journal_opts, base: base}
  end

  def start_journal!(opts) do
    id = {Journal, System.unique_integer([:positive])}
    start_supervised!(Supervisor.child_spec({Journal, opts}, id: id, restart: :temporary))
  end

  @doc "Arm a Fake fixture with its exact executor configuration."
  def arm!(journal, by \\ "test") do
    binding =
      Journal.executor_authorization(journal) ||
        Map.merge(Journal.authorization("FAKE-0001", policy()), %{
          "fixture_arm" => true,
          "session_binding" => nil
        })

    {:ok, generation} = Journal.arm_generation(journal)
    :ok = Journal.record_armed(Map.put(binding, "by", by), journal, generation)
  end

  @doc "Complete a fixture arm requested before its Fake executor started."
  def bind_fixture_arm!(journal) do
    case Journal.mode(journal) do
      {:ok, :armed, %{"fixture_arm" => true, "by" => by}} -> arm!(journal, by)
      _ -> :ok
    end
  end

  @doc "Start an executor on `fake` writing to `journal`, and wait for its port."
  def executor!(journal, fake, extra \\ []) do
    opts =
      Keyword.merge(
        [
          journal: journal,
          session: Raxol.Broker.MCP.Fake.session(fake),
          account_number: "FAKE-0001",
          policy: policy(),
          clock: fn -> @t0 end
        ],
        extra
      )

    id = {Executor, System.unique_integer([:positive])}
    pid = start_supervised!(Supervisor.child_spec({Executor, opts}, id: id, restart: :temporary))
    :ok = Executor.await_port(pid, 5_000)
    bind_fixture_arm!(journal)
    pid
  end

  @doc "Every record in the journal at `path`, in order."
  def records(path) do
    {base, session} = Journal.location(path)
    {:ok, records} = FileStore.read_records(session, base_dir: base)
    records
  end

  @doc "Flip one bit in the middle of the journal's segment file."
  def flip_byte!(path) do
    [segment] = Path.wildcard(Path.join(path, "journal/*.jsonl"))
    bytes = File.read!(segment)
    at = div(byte_size(bytes), 2)
    <<pre::binary-size(^at), byte, post::binary>> = bytes
    File.write!(segment, <<pre::binary, Bitwise.bxor(byte, 1), post::binary>>)
  end

  @doc "A clock an `Agent` holds; `{clock_fun, agent}`."
  def clock(start) do
    {:ok, agent} = Agent.start_link(fn -> start end)
    {fn -> Agent.get(agent, & &1) end, agent}
  end

  @doc "Capture through the real worker at midnight, then advance to the requested instant."
  def baseline_journal!(fake, now \\ @t0) do
    {clock, clock_agent} = clock(MarketCalendar.day_start(now))
    ctx = journal!(clock: clock)
    baseline = capture_baseline!(ctx.journal, fake, clock)

    assert {:ok, %Decimal{}} =
             Journal.day_baseline("FAKE-0001", MarketCalendar.day_start(now), ctx.journal)

    Agent.update(clock_agent, fn _ -> now end)
    Map.merge(ctx, %{clock: clock, clock_agent: clock_agent, baseline: baseline})
  end

  @doc "Start the real read client and boundary worker, waiting for its completed attempt."
  def capture_baseline!(journal, fake, clock, opts \\ []) do
    id = System.unique_integer([:positive])

    client =
      start_supervised!(Supervisor.child_spec({Client, Fake.client_opts(fake)}, id: {Client, id}))

    owner = self()
    token = make_ref()
    {schedule, opts} = Keyword.pop(opts, :schedule, fn _delay -> :ok end)

    opts =
      Keyword.merge(
        [journal: journal, client: client, account: "FAKE-0001", clock: clock],
        opts
      )

    opts =
      Keyword.put(opts, :schedule, fn delay ->
        schedule.(delay)
        send(owner, {token, delay})
      end)

    worker =
      start_supervised!(
        Supervisor.child_spec({DailyBaseline, opts}, id: {DailyBaseline, id}, restart: :temporary)
      )

    assert_receive {^token, _delay}, 5_000
    %{worker: worker, client: client}
  end

  @doc """
  Write a trusted `broker.policy.exs` in a fresh 0700 directory under
  `base`, with `max_notional_per_order` set to `per_order`. Returns its path.
  """
  def policy_file!(base, per_order \\ "1000", drawdown \\ ":unset") do
    dir = Path.join(base, "policy-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    path = Path.join(dir, "broker.policy.exs")

    File.write!(path, """
    [
      max_notional_per_order: Decimal.new("#{per_order}"),
      daily_notional_cap: Decimal.new("5000"),
      max_position_weight: :unset,
      order_types: [:limit],
      options: false,
      advanced_orders: false,
      after_hours_market: false,
      symbols_allow: :unset,
      symbols_deny: [],
      max_orders_per_minute: :unset,
      drawdown_halt: #{drawdown},
      llm_ask_above: :unset,
      ask_timeout: 300_000,
      dead_man_timeout: 86_400_000
    ]
    """)

    File.chmod!(path, 0o600)
    path
  end
end
