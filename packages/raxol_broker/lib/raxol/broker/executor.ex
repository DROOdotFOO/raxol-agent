defmodule Raxol.Broker.Executor do
  @moduledoc """
  The one path every order takes, each step journaled before the next runs:

      open_group   intent + context (policy and journal counters set here)
      verdict      :pre_review; DENY ends here
      review       the review tool's response; its warnings feed the context
      verdict      :post_review; DENY ends here, ASK parks the group
      [approval]   approve/3 or decline/3 on a parked group
      placing      Raxol.Broker.Executor.Place, with the ReviewReceipt
      order        :placed | :pending_approval | :failed | :unknown

  The executor builds the policy context from its own read tools and journal.
  Daily notional resets at midnight in New York. Failed reads leave fields
  unknown and rules that need those fields deny. The caller's inputs are
  normalized in the caller and again before use. A verified day-boundary observation supplies the drawdown baseline.

  ## Drawdown breaker

  A pre-review DENY by `:drawdown_breaker` (today's loss past the policy's
  `drawdown_halt`) also halts the broker: `Raxol.Broker.Halt.pause/2`
  disarms, journals a `halt` record and pauses every strategy runner. Only
  a fresh arm resumes them.

  ## Guards

    * Decisions are serialized through this process. One executor per
      journal: `init/1` takes `Raxol.Broker.Journal.claim/1`, and the
      journal refuses group writes from any other process. The executor
      monitors the journal and stops with `{:journal_down, reason}` with it.
    * Only `Raxol.Broker.Executor.Place` names an order tool, and it needs a
      `Raxol.Broker.Executor.ReviewReceipt` for the same intent and group,
      verified under a key this process generates. No caller code runs
      here: `:journal` must be an atom or pid and `:clock` runs in a task.
    * Once the order call is made the result is `{:ok, map}`; if its record
      could not be written the map has `journaled: false` and
      `journal_error`, and the order may exist at the broker.
    * An intent id whose group reached `placing` without failing is
      `{:ok, :duplicate}`; every place also sends a `ref_id` derived from it.
      Pass `:id` to the `Raxol.Broker.Intent` constructor, or a re-run gets
      a fresh id and can place twice.
    * A review saying `customer_approval_required` makes a successful place
      `:pending_approval`; it keeps counting and its intent stays a duplicate.

  A post-review ASK parks the group and returns `{:ask, group_id, prompts}`.
  `approve/3` re-reads the counters, journals the approval and re-runs the
  policy (DENY ends the group); an approve refused before the approval is
  journaled leaves the group parked. `decline/3` and `close/3` end it.
  Parked groups live in this process; on start every open group is closed
  with `:executor_restarted`.

  Context, review and approval refresh run in tasks, so `parked/2` and `await_port/2` answer during
  it; other calls queue (a dead caller is dropped). The port
  (`Raxol.Broker.Executor.Port.MCP`) connects after `init/1`; until it is
  ready `run/3` and `approve/3` are `{:error, :port_not_ready}`. A dead port
  reconnects with backoff (doubling to 60 s), never restarting the executor.

  The dashboard shows parked groups. A group still parked after the
  policy's `ask_timeout` gets a post-review DENY, even without a dashboard.
  Halt interrupts an ordinary read. Approval refreshes the context before journaling approval.

  ## Reconciliation

  Counted groups whose outcome is open (`Raxol.Broker.Journal.unresolved/1`)
  are checked against Robinhood once the port first connects and every
  `:reconcile_ms` after:

    * an order journaled `:unknown`, or closed `crash_outcome_unknown`, is
      looked up by the `ref_id` its place sent in every page of
      `get_equity_orders` (agent-initiated, since its day). Found, it is
      resolved `placed` and keeps counting. It is resolved `absent` (it
      stops counting and its intent may be sent again; Robinhood
      deduplicates on `ref_id` in any case) only when every page was read,
      its `placing` is at least `:reconcile_min_age_ms` old (default
      120_000, so an order still on its way is not taken for a lost one),
      and its review did not ask for the owner's approval: an order made
      from an approved proposal carries the approval id, not the `ref_id`,
      so for those absence proves nothing and the group keeps counting;
    * a `:pending_approval` proposal is read back with `get_trade_approvals`
      (`approval_ids`, from its place response, 100 per call). `approved`
      keeps counting; `declined` or `expired` releases the cap and the
      intent.

  Each resolution is a `resolve` record in the journal.

  ## Mode

  Disarmed ordinary orders are journaled as dry runs and end before review.
  The journal checks the attempt's armed generation and configuration before
  accepting placing. Human cleanup of known order and approval IDs remains
  available while disarmed. The default :dry_run option requires
  a sandbox session. :live allows Robinhood sessions. Live arming and placement also respect any pending halt request.

  ## Live session

  The optional :credential configuration loads a stored credential and
  refreshes it through Raxol.Broker.Session before expiry or on a 401.
  Reconnection waits for any review in progress to finish.
  A refused refresh grant disarms the broker until a new sign-in and arm.

  ## Options

  Required: `:policy` (`{:invalid_policy, r}`), `:session` (a sandboxed
  `Raxol.MCP.Client` spec, `:session_required`), `:account_number`.
  Optional: `:journal` (atom or pid, `{:invalid_journal, v}`), `:mode`
  (`:dry_run` or `:live`), `:clock` (zero-arity, UTC `DateTime`, 5 s;
  a bad result is `{:error, {:context, r}}`), `:review_timeout`,
  `:place_timeout` (default 30 s) and `:reconnect_ms` (default 1 s), all ms
  in 1..4_294_000_000 (`{:invalid_timeout, key, v}`), `:name`. The optional `:strategies` supervisor receives
  drawdown pauses. Invalid options stop startup; `:shutdown` (default `place_timeout + 5_000`) raises in
  `child_spec/1`. A second executor on a journal gets `{:journal_claimed, pid}`.
  Set `:require_customer_approval` to require a positive upstream approval flag.

  See `reconcile/2` and the reconciliation section for its timing options.
  """

  use GenServer

  require Logger

  alias Raxol.Agent.Secret

  alias Raxol.Broker.AgentTurn.Lease
  alias Raxol.Broker.Executor.{Options, Parked, Place, Port, Read, Review, ReviewReceipt}
  alias Raxol.Broker.Executor.ProposalEvidence

  alias Raxol.Broker.Executor.Port.MCP, as: PortMCP
  alias Raxol.Broker.Executor.Port.ProposalSession
  alias Raxol.Agent.Auth.Credential

  alias Raxol.Broker.{
    AccountPin,
    Halt,
    Intent,
    Journal,
    MarketCalendar,
    Mode,
    Clock,
    Policy
  }

  alias Raxol.Broker.MCP.Fake
  alias Raxol.Broker.Session
  alias Raxol.Broker.Journal.Codec
  alias Raxol.Broker.Policy.{Context, ContextBuilder}
  alias Raxol.Broker.Tools.Catalog
  import Raxol.Broker.Redact, only: [collapse: 1, shape: 1]

  @max_backoff 60_000
  @max_timeout Options.max_timeout()
  @refresh_retry_ms 60_000

  @type placed :: %{
          required(:group_id) => String.t(),
          required(:status) => Place.status(),
          required(:response) => map(),
          required(:journaled) => boolean(),
          optional(:journal_error) => term()
        }

  @type result ::
          {:ok, placed()}
          | {:ok, :duplicate}
          | {:ask, String.t(), [{Policy.rule_id(), String.t()}]}
          | {:deny, String.t(), term()}
          | {:error, term()}

  @doc "Start the executor. See the moduledoc for options."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {gen_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc """
  Run `intent` through the pipeline. See the moduledoc.

  Both structs are rebuilt from plain data here (`Intent.normalize/1`,
  `Context.normalize/1`) and again inside the executor; anything else is
  `{:error, {:invalid_intent, reason}}` or `{:error, {:invalid_context,
  reason}}` and nothing is sent to the executor.
  """
  @spec run(GenServer.server(), Intent.t(), Context.t()) :: result()
  def run(server, %Intent{} = intent, %Context{} = context) do
    with {:ok, intent, context} <- Policy.normalize(intent, context),
         do: GenServer.call(server, {:run, intent, context}, :infinity)
  end

  @doc """
  Submit an equity proposal for a host-bound account. This entry point
  obtains evidence from the executor and requires Robinhood customer
  approval regardless of the executor's default configuration.
  """
  @spec propose_equity(GenServer.server(), String.t(), Intent.t()) ::
          result() | {:ok, {:proposal_resolved, String.t()}}
  def propose_equity(server, account, %Intent{} = intent) when is_binary(account) do
    propose_equity(server, account, intent, nil)
  end

  @doc false
  def propose_equity(server, account, %Intent{} = intent, lease) when is_binary(account) do
    GenServer.call(server, {:propose_equity, account, intent, lease}, :infinity)
  end

  @doc "Approve a parked ASK; `by` names who approved (non-empty string)."
  @spec approve(GenServer.server(), String.t(), String.t()) :: result()
  def approve(server, token, by) when is_binary(token) and is_binary(by) and by != "",
    do: GenServer.call(server, {:approve, token, by}, :infinity)

  @doc "Decline a parked ASK; the group ends as DENY. `by` is a non-empty string."
  @spec decline(GenServer.server(), String.t(), String.t()) :: :ok | {:error, term()}
  def decline(server, token, by) when is_binary(token) and is_binary(by) and by != "",
    do: GenServer.call(server, {:decline, token, by}, :infinity)

  @doc "Abandon a parked ASK with `{:close, reason}`; `reason` is a non-nil atom."
  @spec close(GenServer.server(), String.t(), atom()) :: :ok | {:error, term()}
  def close(server, token, reason)
      when is_binary(token) and is_atom(reason) and not is_nil(reason),
      do: GenServer.call(server, {:close, token, reason}, :infinity)

  @doc "Parked ASKs: `[%{group_id, intent, prompts, expires_at}]`, oldest first."
  @spec parked(GenServer.server(), timeout()) :: [map()]
  def parked(server, timeout \\ :infinity), do: GenServer.call(server, :parked, timeout)

  @doc "The account this executor sends orders for (its `:account_number`)."
  @spec account(GenServer.server(), timeout()) :: String.t()
  def account(server, timeout \\ 5_000), do: GenServer.call(server, :account, timeout)

  @doc """
  The kill switch's order step: list the account's open agent-initiated
  equity orders (`get_equity_orders` with `agent_initiated: true`, once
  per open state, every page) and its pending trade approvals
  (`get_trade_approvals`, every page), then cancel every order and decline
  every approval through `Raxol.Broker.Executor.Place`, all at once, each
  call bounded by `bound` milliseconds. Every cancel and decline is its own
  journaled group. A later kill may retry an unconfirmed outcome after
  a fresh listing. A durable success is never replayed. Cleanup intents use
  `:human` provenance and run whatever the mode.

  `{:ok, %{orders: listed, approvals: listed, results: results}}`, where a
  listing is `{:ok, ids}`, or `{:error, {:incomplete, ids, reasons}}` when
  some listing failed (the ids that were read are still cancelled), and
  `results` are `%{kind, id, group_id, outcome}`; or `{:error,
  :port_not_ready}`.
  """
  @spec halt_orders(GenServer.server(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def halt_orders(server, bound) when is_integer(bound) and bound > 0,
    do: GenServer.call(server, {:halt_orders, bound}, :infinity)

  @doc """
  Reconcile now (see "Reconciliation"), each read bounded by `bound`
  milliseconds: `{:ok, [%{group_id, intent_id, resolution}]}` for the
  groups it durably resolved. Partial failures return
  `{:error, %{resolved: results, failures: failures}}`.
  """
  @spec reconcile(GenServer.server(), pos_integer()) :: {:ok, [map()]} | {:error, term()}
  def reconcile(server, bound \\ Options.default_timeout()) when is_integer(bound) and bound > 0,
    do: GenServer.call(server, {:reconcile, bound}, :infinity)

  @doc """
  Wait until the port session is ready: `:ok`, or `{:error, :port_not_ready}`
  once `timeout` milliseconds pass first. Answered even while a review is in
  flight. A timeout above 4_294_000_000 ms is `{:error, {:invalid_timeout,
  :await_port, timeout}}`.
  """
  @spec await_port(GenServer.server(), non_neg_integer()) ::
          :ok | {:error, :port_not_ready | {:invalid_timeout, :await_port, term()}}
  def await_port(server, timeout \\ Options.default_timeout())
      when is_integer(timeout) and timeout >= 0,
      do: GenServer.call(server, {:await_port, timeout}, :infinity)

  @doc """
  A child spec whose `:shutdown` covers one place call (`place_timeout +
  5_000`, or the `:shutdown` option), so a supervisor stopping the executor
  mid-place waits for the order response. A `:shutdown` that is not a
  positive integer raises `ArgumentError`.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      shutdown: Options.shutdown(opts)
    }
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)

    with {:ok, config} <- Options.check(opts),
         {:ok, client_spec} <- prepare_port(config),
         {:ok, journal_ref} <- monitor_journal(config.journal),
         binding = configured_binding(config),
         :ok <- safe(fn -> Journal.claim(config.journal, binding) end),
         :ok <- invalidate_replaced_session(config.journal, binding) do
      state = base_state(config, client_spec, journal_ref)
      close_orphans(state)
      {:ok, state, {:continue, :connect}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  # Pure: refuses a live spec in dry run before anything connects.
  defp prepare_port(config) do
    PortMCP.prepare(session_spec(config.session, config.credential),
      mode: config.mode,
      call_timeout: max(config.review_timeout, config.place_timeout),
      reconnect_ms: config.reconnect_ms
    )
  end

  defp session_spec(session, nil), do: session
  defp session_spec(session, %{credential: credential}), do: Session.spec(credential, session)

  defp configured_binding(config) do
    fields = Journal.authorization(config.account, config.policy)

    Map.merge(fields, %{
      "session_binding" => session_binding(config),
      "customer_approval_guard" => config.require_customer_approval
    })
  end

  defp session_binding(%{session: session, credential: nil}) do
    if Fake.session?(session[:url], session),
      do: nil,
      else: "unverified"
  end

  defp session_binding(%{session: session, credential: %{credential: credential}}) do
    url = Keyword.get(session, :url, Session.url())

    if Session.armable?(url, session),
      do: Session.fingerprint(credential, Fake.session?(url, session)),
      else: "unverified"
  end

  defp invalidate_replaced_session(journal, %{"session_binding" => next}) do
    with {:ok, :armed, %{"session_binding" => previous} = record} when previous != next <-
           Journal.mode(journal),
         true <- Journal.bound_arm?(journal, record) do
      safe(fn -> Mode.disarm("credential_changed", journal: journal, by: "executor") end)
    else
      _ -> :ok
    end
  end

  # The claim lives in the journal's memory, so a journal restart drops it.
  # The executor stops with the journal; its supervisor restarts it, and the
  # new one claims again and closes the groups this one left open.
  defp monitor_journal(journal) when is_pid(journal), do: {:ok, Process.monitor(journal)}

  defp monitor_journal(journal) do
    case Process.whereis(journal) do
      pid when is_pid(pid) -> {:ok, Process.monitor(pid)}
      nil -> {:error, :journal_not_running}
    end
  end

  defp base_state(config, client_spec, journal_ref) do
    %{
      journal: config.journal,
      binding: configured_binding(config),
      journal_ref: journal_ref,
      clock: config.clock,
      strategies: config.strategies,
      mode: config.mode,
      account: config.account,
      policy: config.policy,
      require_customer_approval: config.require_customer_approval,
      review_timeout: config.review_timeout,
      place_timeout: config.place_timeout,
      key: Secret.new(:crypto.strong_rand_bytes(32)),
      session: config.session,
      credential: config.credential,
      refresh: nil,
      refresh_timer: nil,
      pending_session: nil,
      restart_port: false,
      client_spec: client_spec,
      port: nil,
      proposal_session: ProposalSession.new(),
      port_status: :connecting,
      connect: nil,
      catalog: %{},
      reconnect_ms: config.reconnect_ms,
      backoff: config.reconnect_ms,
      port_waiters: %{},
      parked: Parked.new(),
      busy: nil,
      queue: :queue.new(),
      reconcile_ms: config.reconcile_ms,
      reconcile_min_age_ms: config.reconcile_min_age_ms,
      reconciled: false
    }
  end

  # A group the journal still has open was parked or mid-flight in an
  # executor that is gone; nothing may resume it.
  defp close_orphans(state) do
    case safe(fn -> Journal.open_groups(state.journal) end) do
      {:ok, ids} ->
        Enum.each(ids, &close_group(state, &1, :executor_restarted))

      {:error, reason} ->
        Logger.warning(
          "[Broker.Executor] could not list open groups: #{inspect(collapse(reason), structs: false)}"
        )
    end
  end

  @impl GenServer
  def handle_call(:account, _from, state), do: {:reply, state.account, state}

  def handle_call(:parked, _from, state) do
    {:reply, Parked.list(state.parked), state}
  end

  def handle_call({:await_port, _timeout}, _from, %{port_status: :ready} = state),
    do: {:reply, :ok, state}

  def handle_call({:await_port, timeout}, from, state)
      when is_integer(timeout) and timeout >= 0 and timeout <= @max_timeout do
    timer = Process.send_after(self(), {:await_port_timeout, from}, timeout)
    {:noreply, %{state | port_waiters: Map.put(state.port_waiters, from, timer)}}
  end

  def handle_call({:await_port, timeout}, _from, state),
    do: {:reply, {:error, {:invalid_timeout, :await_port, timeout}}, state}

  # Halt alone bypasses ordinary work. Read tasks never own the journal
  # claim or a receipt key, and their refs are discarded before cancellation.
  def handle_call(
        {:halt_orders, _bound} = request,
        {pid, _tag} = from,
        %{busy: %{stage: :halt}} = state
      ) do
    entry = {request, from, Process.monitor(pid)}
    {:noreply, %{state | queue: :queue.in_r(entry, state.queue)}}
  end

  def handle_call({:halt_orders, _bound} = request, from, state) do
    state = interrupt_read(state)

    case dispatch(request, from, state) do
      {:reply, reply, state} -> {:reply, reply, drain_later(state)}
      {:await, state} -> {:noreply, state}
    end
  end

  # Ordinary requests keep arrival order, even while waiting for :drain.
  def handle_call(request, {pid, _tag} = from, state) do
    if state.busy == nil and :queue.is_empty(state.queue) do
      case dispatch(request, from, state) do
        {:reply, reply, state} -> {:reply, reply, state}
        {:await, state} -> {:noreply, state}
      end
    else
      entry = {request, from, Process.monitor(pid)}
      {:noreply, %{state | queue: :queue.in(entry, state.queue)}}
    end
  end

  @impl GenServer
  def handle_continue(:connect, state), do: {:noreply, state |> schedule_refresh() |> connect()}

  @impl GenServer
  def handle_info({ref, result}, %{busy: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    stage_done(state, result)
  end

  def handle_info({ref, result}, %{connect: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, connected(%{state | connect: nil}, result)}
  end

  def handle_info({ref, result}, %{refresh: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, refreshed(%{state | refresh: nil}, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{busy: %{ref: ref} = pending} = state),
    do: stage_done(state, stage_crashed(pending.stage, collapse(reason)))

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{connect: %Task{ref: ref}} = state),
    do: {:noreply, connected(%{state | connect: nil}, {:error, {:connect_crashed, reason}})}

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{refresh: %Task{ref: ref}} = state),
    do: {:noreply, refreshed(%{state | refresh: nil}, {:error, {:refresh_crashed, reason}})}

  # Queued callers get an exit from their call; linked read tasks die with
  # this process; the next executor closes groups left open.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{journal_ref: ref} = state) do
    Logger.warning(
      "[Broker.Executor] journal went down: #{inspect(collapse(reason), structs: false)}"
    )

    {:stop, {:journal_down, reason}, state}
  end

  # A queued caller died: drop its request.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {gone, queue} = :queue.to_list(state.queue) |> Enum.split_with(&(elem(&1, 2) == ref))
    Enum.each(gone, fn {request, _from, _ref} -> dropped(request) end)
    {:noreply, %{state | queue: :queue.from_list(queue)}}
  end

  # The connect task is shut down for its side effect only; the state is
  # updated whatever `Task.shutdown/2` returns.
  def handle_info({:EXIT, pid, reason}, %{port: {PortMCP, %PortMCP{pid: pid}}} = state) do
    if state.connect, do: Task.shutdown(state.connect, :brutal_kill)
    {:noreply, port_failed(%{state | port: nil, connect: nil}, {:port_exited, reason})}
  end

  # Review, clock and connect tasks are linked; their exits are handled
  # through their monitors. A port this process stopped exits here too.
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(:reconnect, %{port: nil} = state), do: {:noreply, connect(state)}

  def handle_info(:refresh_due, state),
    do: {:noreply, start_refresh(%{state | refresh_timer: nil})}

  def handle_info(:retry_session_transition, %{pending_session: {credential, origin}} = state),
    do: {:noreply, use_credential(state, credential, origin)}

  def handle_info({:ask_timeout, group_id}, state),
    do: {:noreply, ask_timed_out(state, group_id)}

  # Periodic reconciliation uses the same serialized read stage as a
  # caller's request. A busy executor leaves it until the next interval.
  def handle_info(:reconcile, state) do
    Process.send_after(self(), :reconcile, state.reconcile_ms)

    if state.busy == nil and :queue.is_empty(state.queue) do
      case dispatch({:reconcile, state.review_timeout}, nil, state) do
        {:reply, reply, state} ->
          reply_to(nil, reply)
          {:noreply, state}

        {:await, state} ->
          {:noreply, state}
      end
    else
      {:noreply, state}
    end
  end

  # A :drain left over from an earlier turn may arrive during a read stage;
  # stage_done/2 sends a fresh one when it finishes.
  def handle_info(:drain, %{busy: nil} = state), do: {:noreply, drain(state)}
  def handle_info(:drain, state), do: {:noreply, state}

  def handle_info({:await_port_timeout, from}, state) do
    case Map.pop(state.port_waiters, from) do
      {nil, _waiters} ->
        {:noreply, state}

      {_timer, waiters} ->
        GenServer.reply(from, {:error, :port_not_ready})
        {:noreply, %{state | port_waiters: waiters}}
    end
  end

  # Only the shape is logged: the message is any term, and inspecting a
  # struct would run its Inspect implementation here.
  def handle_info(message, state) do
    Logger.debug("[Broker.Executor] unexpected message: #{shape(message)}")
    {:noreply, state}
  end

  # Nothing is cast to the executor. The default clause would crash it, and
  # the crash report would inspect the message in this process.
  @impl GenServer
  def handle_cast(message, state) do
    Logger.debug("[Broker.Executor] unexpected cast: #{shape(message)}")
    {:noreply, state}
  end

  @impl GenServer
  def terminate(_reason, %{port: nil}), do: :ok
  def terminate(_reason, state), do: Port.stop(state.port)

  # The client connects on its own (retrying a failed connect with backoff
  # from `:reconnect_ms`); a task waits for it, so this process keeps
  # answering meanwhile.
  defp connect(state) do
    case PortMCP.start_client(ProposalSession.wrap(state.client_spec, state.proposal_session)) do
      {:ok, port} ->
        account = state.account
        task = Task.async(fn -> await_catalog(port, account) end)
        %{state | port: port, port_status: :connecting, connect: task}

      {:error, reason} ->
        port_failed(state, {:connect_failed, reason})
    end
  end

  # The session's tool classes: the live list reconciled against the frozen
  # capture (`Raxol.Broker.Tools.Catalog`). A port whose list cannot be read
  # never becomes ready, so no tool is ever called unclassified; nor one
  # whose `get_accounts` does not mark this executor's account as the
  # agentic one (`Raxol.Broker.AccountPin`).
  defp await_catalog(port, account) do
    with :ok <- PortMCP.await_ready(port),
         {:ok, tools} <- PortMCP.list_tools(port),
         catalog = Catalog.reconcile(tools),
         :ok <- AccountPin.check(Read.call(port, catalog, "get_accounts", %{}, 30_000), account) do
      {:ok, catalog}
    end
  catch
    :exit, reason -> {:error, collapse(reason)}
  end

  defp connected(state, {:ok, catalog}) do
    Enum.each(state.port_waiters, fn {from, timer} ->
      Process.cancel_timer(timer)
      GenServer.reply(from, :ok)
    end)

    unless state.reconciled, do: send(self(), :reconcile)

    %{
      state
      | port_status: :ready,
        catalog: catalog,
        backoff: state.reconnect_ms,
        port_waiters: %{},
        reconciled: true
    }
  end

  # A 401 at connect means the token is stale: refresh it, and reconnect
  # once the refresh lands.
  defp connected(%{port: port} = state, {:error, reason}) do
    if port, do: Port.stop(port)
    state = %{state | port: nil}

    if state.credential != nil and unauthorized?(reason) do
      Logger.warning("[Broker.Executor] the session's token was refused at connect; refreshing")
      start_refresh(%{state | port_status: {:down, :unauthorized}})
    else
      port_failed(state, {:connect_failed, reason})
    end
  end

  defp unauthorized?({:http, 401}), do: true

  defp unauthorized?(reason) when is_tuple(reason),
    do: reason |> Tuple.to_list() |> Enum.any?(&unauthorized?/1)

  defp unauthorized?(_reason), do: false

  # The reason is collapsed before it is logged or kept: an exit from the
  # inner MCP client can carry a stacktrace whose arguments are the client
  # spec, bearer header included.
  defp port_failed(state, reason) do
    reason = collapse(reason)

    Logger.warning(
      "[Broker.Executor] port not ready (#{inspect(collapse(reason), structs: false)}); " <>
        "reconnecting in #{state.backoff} ms"
    )

    Process.send_after(self(), :reconnect, state.backoff)

    %{
      state
      | port_status: {:down, reason},
        backoff: min(state.backoff * 2, @max_backoff)
    }
  end

  # The receipt key and the session spec (bearer header, stdio env) never
  # reach a crash report or `:sys.get_status`; neither do the failure terms
  # OTP adds next to the state.
  @impl GenServer
  def format_status(status) do
    status
    |> Secret.redact_status([
      :key,
      :client_spec,
      :account,
      :session,
      :credential,
      :binding,
      :pending_session
    ])
    |> Map.new(fn
      {:reason, reason} -> {:reason, collapse(reason)}
      {:message, message} -> {:message, shape(message)}
      other -> other
    end)
  end

  # -- Credential ---------------------------------------------------------------

  defp schedule_refresh(
         %{credential: %{credential: %Credential{expires_at: %DateTime{}}}} = state
       ) do
    %{credential: credential, skew: skew} = state.credential
    if state.refresh_timer, do: Process.cancel_timer(state.refresh_timer)

    delay =
      credential.expires_at
      |> DateTime.add(-skew, :second)
      |> DateTime.diff(DateTime.utc_now(), :millisecond)
      |> max(0)
      |> min(@max_timeout)

    %{state | refresh_timer: Process.send_after(self(), :refresh_due, delay)}
  end

  defp schedule_refresh(state), do: state

  # The refresh grant and the store run in a task: the store's key provider
  # and the auth options are caller code.
  defp start_refresh(%{pending_session: {_credential, _origin}} = state), do: state
  defp start_refresh(%{refresh: %Task{}} = state), do: state
  defp start_refresh(%{credential: nil} = state), do: state

  defp start_refresh(%{credential: held} = state) do
    task =
      Task.async(fn -> Session.refresh_with_origin(held.credential, held.store, held.auth) end)

    %{state | refresh: task}
  end

  defp refreshed(state, {:ok, credential, origin}), do: use_credential(state, credential, origin)

  defp refreshed(state, {:unpersisted, credential, reason, origin}) do
    Logger.error(
      "[Broker.Executor] refreshed, but the rotated credential could not be stored " <>
        "(#{inspect(collapse(reason), structs: false)}); it is used until this executor stops"
    )

    use_credential(state, credential, origin)
  end

  # Robinhood refusing the refresh token means the grant is gone: disarm,
  # so signing in again needs a fresh arm. The refresh keeps retrying, and
  # `Session.refresh/3` takes over the credential a new sign-in stores.
  defp refreshed(state, {:error, reason}) do
    if rejected?(reason) do
      Logger.error(
        "[Broker.Executor] Robinhood refused the refresh token " <>
          "(#{inspect(collapse(reason), structs: false)}); disarmed until a new sign-in and arm"
      )

      case Journal.mode(state.journal) do
        {:ok, :disarmed, %{"reason" => "reauth_required"}} -> :ok
        _other -> Mode.disarm("reauth_required", journal: state.journal, by: "executor")
      end
    else
      Logger.warning(
        "[Broker.Executor] token refresh failed (#{inspect(collapse(reason), structs: false)}); " <>
          "retrying in #{@refresh_retry_ms} ms"
      )
    end

    %{state | refresh_timer: Process.send_after(self(), :refresh_due, @refresh_retry_ms)}
  end

  defp rejected?({:token_rejected, status, _code}) when status in [400, 401], do: true
  defp rejected?(:no_refresh_token), do: true
  defp rejected?(_transient), do: false

  defp use_credential(state, credential, origin) do
    refreshed = %{state | credential: %{state.credential | credential: credential}}
    binding = configured_binding(refreshed)

    with {:ok, client_spec} <- prepare_port(refreshed),
         :ok <- update_binding(state, credential, binding, origin) do
      %{refreshed | client_spec: client_spec, binding: binding, pending_session: nil}
      |> schedule_refresh()
      |> restart_port()
    else
      {:error, reason} ->
        Logger.error(
          "[Broker.Executor] refreshed session refused: #{inspect(collapse(reason), structs: false)}"
        )

        retry_session_transition(state, credential, origin, reason)
    end
  end

  # Retain the already-rotated credential and its proof. A failed retry
  # falls back to the supervisor, which starts from durable state.
  defp retry_session_transition(%{pending_session: nil} = state, credential, origin, _reason) do
    Process.send_after(self(), :retry_session_transition, 1_000)
    %{state | pending_session: {credential, origin}}
  end

  defp retry_session_transition(_state, _credential, _origin, reason),
    do: exit({:credential_transition_failed, collapse(reason)})

  defp update_binding(state, credential, binding, origin) do
    old_subject = state.credential.credential.user_uuid
    new_subject = credential.user_uuid
    same_subject? = is_nil(old_subject) or is_nil(new_subject) or old_subject == new_subject
    custom_refresh? = Keyword.has_key?(state.credential.auth, :http_fn)
    fake? = Fake.session?(state.session[:url], state.session)
    continuous? = origin == :refresh and same_subject? and (not custom_refresh? or fake?)

    safe(fn -> Journal.replace_session(state.binding, binding, continuous?, state.journal) end)
  end

  # A review in flight finishes on the old session first.
  defp restart_port(%{busy: %{}} = state), do: %{state | restart_port: true}

  defp restart_port(state) do
    if state.connect, do: Task.shutdown(state.connect, :brutal_kill)
    if state.port, do: Port.stop(state.port)
    connect(%{state | port: nil, connect: nil, restart_port: false, port_status: :connecting})
  end

  # -- Dispatch -----------------------------------------------------------------

  defp dispatch({:propose_equity, account, intent, lease}, from, %{account: account} = state) do
    with :ok <- Lease.check(lease),
         {:ok, %Intent{provenance: provenance} = intent, context}
         when provenance == :llm or
                (is_tuple(provenance) and elem(provenance, 0) == :model_turn) <-
           Policy.normalize(intent, %Context{}),
         true <- Review.equity?(intent) and Intent.agent_proposal_id?(intent.id) do
      awaiting(bind_proposal(state, intent, context, lease), from)
    else
      {:error, :turn_deadline} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :invalid_proposal}, state}
    end
  end

  defp dispatch({:propose_equity, _account, _intent, _lease}, _from, state),
    do: {:reply, {:error, :account_mismatch}, state}

  defp dispatch({:run, intent, context}, from, state) do
    case Policy.normalize(intent, context) do
      {:ok, intent, context} ->
        case safe(fn -> Journal.ordinary_intent(intent.id, state.journal) end) do
          :ok -> awaiting(run_intent(state, intent, context), from)
          {:error, reason} -> {:reply, {:error, reason}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp dispatch({:approve, token, by}, from, state),
    do: awaiting(approve_parked(state, token, by), from)

  defp dispatch({:decline, token, by}, _from, state),
    do: finish_parked(state, token, {:approval, :declined, by})

  defp dispatch({:close, token, reason}, _from, state),
    do: finish_parked(state, token, {:close, reason})

  defp dispatch({:halt_orders, bound}, from, state),
    do: awaiting(halt_orders_now(state, bound), from)

  defp dispatch({:reconcile, bound}, from, state),
    do: awaiting(reconcile_now(state, bound), from)

  defp dispatch(_request, _from, state), do: {:reply, {:error, :unknown_request}, state}

  defp awaiting({:await, pending, state}, from),
    do: {:await, %{state | busy: Map.put(pending, :from, from)}}

  defp awaiting(done, _from), do: done

  defp stage_done(%{busy: pending} = state, result) do
    case complete_stage(%{state | busy: nil}, pending, result) do
      {:reply, reply, state} ->
        reply_to(pending.from, reply)
        state = if state.restart_port, do: restart_port(state), else: state
        {:noreply, drain_later(state)}

      {:await, next, state} ->
        {:await, state} = awaiting({:await, next, state}, pending.from)
        {:noreply, state}
    end
  end

  defp complete_stage(state, %{stage: :review} = pending, result),
    do: reviewed(state, pending, result)

  defp complete_stage(
         state,
         %{stage: :context, intent: intent, authorization: authorization} = pending,
         {:ok, context, context_at}
       ) do
    with :ok <- Lease.check(pending[:lease]),
         :ok <- port_up(state),
         {:ok, group_id} <- open(state, intent, context, authorization) do
      pre_review(
        state,
        Map.merge(pending, %{group_id: group_id, context: context, context_at: context_at})
      )
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp complete_stage(state, %{stage: :approval_context} = pending, {:ok, context, context_at}),
    do: finish_approval_context(state, pending, context, context_at)

  defp complete_stage(state, %{stage: :proposal_approval_review} = pending, result),
    do: finish_approval_review(state, pending, result)

  defp complete_stage(state, %{stage: :reconcile}, {:ok, resolved}),
    do: {:reply, journal_resolutions(state, resolved), state}

  defp complete_stage(state, %{stage: :halt, bound: bound} = pending, {:ok, orders, approvals}),
    do: halt_orders_listed(state, pending, bound, orders, approvals)

  defp complete_stage(state, %{stage: :halt, first: previous}, {:error, reason}),
    do: incomplete_halt(state, previous, reason)

  defp complete_stage(state, %{stage: :place_clock} = pending, {:ok, finished}) do
    with :ok <- Lease.check(pending[:lease]),
         :ok <- placement_epoch(pending.context_at, finished),
         :ok <- port_up(state),
         :ok <- authorized_approval(state, pending),
         :ok <- reviewed_port(state, pending) do
      handoff_order(state, pending)
    else
      {:error, reason} -> refuse_approval_place(state, pending, reason)
    end
  end

  defp complete_stage(state, %{stage: :place_clock} = pending, {:error, reason}),
    do: refuse_approval_place(state, pending, reason)

  defp complete_stage(state, _pending, {:error, reason}),
    do: {:reply, {:error, reason}, state}

  defp handoff_order(state, pending) do
    handoff =
      if pending[:proposal_only],
        do:
          Map.take(pending, [:proposal_only, :deadline, :reviewed_port, :session_token, :lease]),
        else: %{}

    send_order(
      unpark_approval(state, pending),
      pending.intent,
      pending.group_id,
      pending.receipt,
      pending.customer_approval_required,
      handoff
    )
  end

  defp stage_crashed(:review, reason), do: {:error, {:review_crashed, reason}}
  defp stage_crashed(stage, reason), do: {:error, {stage, {:crashed, reason}}}

  defp reply_to(nil, {:error, %{failures: failures}}) do
    reasons = Enum.uniq(Enum.map(failures, &collapse(&1.reason)))

    Logger.warning(
      "[Broker.Executor] #{length(failures)} unresolved reconciliation failures: #{inspect(reasons, structs: false)}"
    )
  end

  defp reply_to(nil, {:error, reason}),
    do:
      Logger.warning(
        "[Broker.Executor] reconcile failed: #{inspect(collapse(reason), structs: false)}"
      )

  defp reply_to(nil, _reply), do: :ok
  defp reply_to(from, reply), do: GenServer.reply(from, reply)

  defp read_stage(state, stage, pending, fun) do
    task = Task.async(fun)
    {:await, Map.merge(pending, %{stage: stage, ref: task.ref, pid: task.pid}), state}
  end

  defp context_stage(state, stage, pending, context, intent) do
    env = Map.take(state, [:clock, :journal, :policy, :port, :catalog, :account, :review_timeout])

    read_stage(state, stage, pending, fn -> fill(env, context, intent) end)
  end

  defp interrupt_read(%{busy: nil} = state), do: state

  defp interrupt_read(%{busy: pending} = state) do
    Process.demonitor(pending.ref, [:flush])
    Process.exit(pending.pid, :kill)

    state =
      case Map.fetch(pending, :group_id) do
        {:ok, group_id} ->
          _ = close_group(state, group_id, :not_armed)
          %{state | parked: Map.delete(state.parked, group_id)}

        :error ->
          state
      end

    reason = if pending.stage == :reconcile, do: :halted, else: :not_armed
    reply_to(pending.from, {:error, reason})
    %{state | busy: nil}
  end

  defp drain(%{busy: nil} = state) do
    case :queue.out(state.queue) do
      {:empty, _queue} ->
        state

      {{:value, entry}, queue} ->
        drain_entry(%{state | queue: queue}, entry)
    end
  end

  # A caller that died while queued is never dispatched: its order would be
  # placed with nobody to receive the result. Its monitor tells: a DOWN
  # already delivered (but not yet handled) makes the demonitor report
  # false. `Process.alive?/1` is only asked about a local pid.
  #
  # At most one request is dispatched per callback, so one callback never
  # runs more than one place call: the rest wait for a `:drain` message,
  # and the shutdown bound covers the one in progress.
  defp drain_entry(state, {request, {pid, _tag} = from, ref}) do
    if Process.demonitor(ref, [:flush, :info]) and (node(pid) != node() or Process.alive?(pid)) do
      case dispatch(request, from, state) do
        {:reply, reply, state} ->
          GenServer.reply(from, reply)
          drain_later(state)

        {:await, state} ->
          state
      end
    else
      dropped(request)
      drain(state)
    end
  end

  defp drain_later(state) do
    unless :queue.is_empty(state.queue), do: send(self(), :drain)
    state
  end

  defp dropped(request),
    do: Logger.info("[Broker.Executor] dropped a queued #{request_kind(request)}: caller is gone")

  defp request_kind(request) when is_tuple(request) and is_atom(elem(request, 0)),
    do: elem(request, 0)

  defp request_kind(_request), do: :request

  defp bind_proposal(state, intent, context, lease) do
    intent = ProposalEvidence.normalize_terms(intent)
    fingerprint = intent |> Review.order_args(state.account) |> ProposalEvidence.fingerprint()

    case safe(fn -> Journal.bind_proposal(intent.id, fingerprint, state.journal) end) do
      :ok -> run_bound_proposal(state, intent, context, lease)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp run_bound_proposal(state, intent, context, lease) do
    case placed_before(state, intent) do
      {:ok, id} when is_binary(id) -> duplicate(state, id, true)
      {:ok, nil} -> run_intent(state, intent, context, true, lease)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp run_intent(state, intent, context, proposal_only \\ false, lease \\ nil) do
    with :ok <- port_up(state),
         :ok <- Parked.check_intent(state.parked, intent),
         {:ok, nil} <- placed_before(state, intent),
         {:ok, _tool} <- Review.tool(intent) do
      start_intent(state, intent, context, authorization(state, intent), proposal_only, lease)
    else
      {:ok, group_id} when is_binary(group_id) -> duplicate(state, group_id, proposal_only)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp duplicate(state, group_id, true) do
    reply =
      case safe(fn -> Journal.proposal_resolution(group_id, state.journal) end) do
        {:ok, nil} -> {:ok, :duplicate}
        {:ok, resolution} -> {:ok, {:proposal_resolved, resolution}}
        {:error, _reason} = error -> error
      end

    {:reply, reply, state}
  end

  defp duplicate(state, _group_id, false), do: {:reply, {:ok, :duplicate}, state}

  defp start_intent(state, intent, _context, :cleanup, false, _lease),
    do: cleanup_intent(state, intent)

  defp start_intent(state, intent, context, generation, proposal_only, lease)
       when is_reference(generation) do
    context_stage(
      state,
      :context,
      %{intent: intent, authorization: generation, proposal_only: proposal_only, lease: lease},
      %{context | review_warnings: []},
      intent
    )
  end

  defp start_intent(state, intent, _context, nil, _proposal_only, _lease) do
    case open(state, intent, %Context{policy: state.policy}, nil) do
      {:ok, group_id} -> not_armed(state, group_id)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp cleanup_intent(state, intent) do
    case open_unreviewed(state, intent) do
      {:ok, {receipt, ^intent, group_id}} -> send_order(state, intent, group_id, receipt, false)
      {:error, ^intent, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp authorization(_state, %Intent{kind: kind, provenance: :human})
       when kind in [:cancel, :decline],
       do: :cleanup

  defp authorization(%{pending_session: {_credential, _origin}}, _intent), do: nil

  defp authorization(state, _intent),
    do: Journal.placement_generation(state.journal, state.binding)

  defp current_attempt?(state, %{intent: intent, authorization: generation}),
    do: authorization(state, intent) == generation

  defp port_up(%{port_status: :ready}), do: :ok
  defp port_up(_state), do: {:error, :port_not_ready}

  defp placed_before(state, intent),
    do: safe(fn -> Journal.placing_for_intent(intent.id, state.journal) end)

  defp open(state, intent, context, authorization) do
    mode = if is_reference(authorization), do: :armed, else: :dry_run

    safe(fn ->
      Journal.open_group(intent, context, state.journal, mode: mode, authorization: authorization)
    end)
  end

  defp pre_review(state, %{group_id: group_id} = pending) do
    cond do
      Lease.check(pending[:lease]) != :ok -> refuse_place(state, group_id, :turn_deadline)
      current_attempt?(state, pending) -> evaluate_pre_review(state, pending)
      true -> not_armed(state, group_id)
    end
  end

  defp evaluate_pre_review(
         state,
         %{intent: intent, context: context, group_id: group_id} = pending
       ) do
    verdict = Policy.evaluate(intent, context)

    case {append(state, group_id, {:verdict, :pre_review, verdict}), verdict} do
      {{:error, reason}, _verdict} ->
        {:reply, {:error, reason}, state}

      {:ok, {:deny, {:drawdown_breaker, detail} = reason}} ->
        Halt.pause(:drawdown_halt,
          journal: state.journal,
          strategies: state.strategies,
          detail: %{"group_id" => group_id, "detail" => Codec.term(detail)}
        )

        {:reply, {:deny, group_id, reason}, state}

      {:ok, {:deny, reason}} ->
        {:reply, {:deny, group_id, reason}, state}

      {:ok, _allow_or_ask} ->
        review(state, pending)
    end
  end

  defp review(state, pending), do: start_review(state, :review, pending)

  defp start_review(state, stage, pending) do
    %{port: port, catalog: catalog, account: account, review_timeout: timeout} = state
    token = if pending.proposal_only, do: ProposalSession.token()
    pending = Map.merge(pending, %{reviewed_port: port, session_token: token})

    read_stage(state, stage, pending, fn ->
      Review.run(port, catalog, pending.intent, account, timeout, token)
    end)
  end

  defp reviewed_port(%{port: port}, %{proposal_only: true, reviewed_port: port}), do: :ok
  defp reviewed_port(_state, %{proposal_only: true}), do: {:error, :proposal_session_changed}
  defp reviewed_port(_state, _pending), do: :ok

  defp reviewed(state, %{group_id: group_id}, {:error, reason}) do
    _ = close_group(state, group_id, :review_failed)
    {:reply, {:error, reason}, state}
  end

  defp reviewed(state, pending, {:ok, response, warnings}) do
    pending =
      pending
      |> Map.put(:context, %{pending.context | review_warnings: warnings})
      |> Map.put(:customer_approval_required, Review.customer_approval_required?(response))

    case append(state, pending.group_id, {:review, response}) do
      :ok ->
        finish_review(state, pending, response, warnings)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # Only an unambiguous proposal review can enter the post-review path,
  # including any parked ASK that a human answers later.
  defp finish_review(state, pending, response, warnings) do
    cond do
      Lease.check(pending[:lease]) != :ok ->
        refuse_place(state, pending.group_id, :turn_deadline)

      not current_attempt?(state, pending) ->
        not_armed(state, pending.group_id)

      pending.proposal_only and not proposal_review?(state, pending.intent, response, warnings) ->
        refuse_place(state, pending.group_id, :customer_approval_unconfirmed)

      true ->
        post_review(state, pending)
    end
  end

  defp proposal_review?(state, intent, response, warnings),
    do: ProposalEvidence.reviewed?(response, warnings, Review.order_args(intent, state.account))

  defp post_review(state, %{intent: intent, group_id: group_id} = pending) do
    receipt = ReviewReceipt.issue(Secret.reveal(state.key), intent, group_id)
    verdict = Policy.evaluate(intent, pending.context)

    case {append(state, group_id, {:verdict, :post_review, verdict}), verdict} do
      {{:error, reason}, _verdict} ->
        {:reply, {:error, reason}, state}

      {:ok, {:deny, reason}} ->
        {:reply, {:deny, group_id, reason}, state}

      {:ok, {:ask, prompts}} ->
        case Lease.check(pending[:lease]) do
          :ok -> park(state, pending, receipt, prompts)
          {:error, reason} -> refuse_place(state, group_id, reason)
        end

      {:ok, {:allow, _intent}} ->
        place(state, Map.put(pending, :receipt, receipt))
    end
  end

  # The timeout timer is this process's: an ASK nobody answers is denied
  # whether or not anything shows it.
  defp park(state, %{group_id: group_id} = pending, receipt, prompts) do
    timeout = Keyword.fetch!(state.policy, :ask_timeout)
    deadline = System.monotonic_time(:millisecond) + timeout
    Process.send_after(self(), {:ask_timeout, group_id}, deadline, abs: true)
    pending = Map.put(pending, :deadline, deadline)

    expires_at = DateTime.add(DateTime.utc_now(), timeout, :millisecond)
    parked = Parked.put(state.parked, group_id, pending, receipt, prompts, expires_at)
    {:reply, {:ask, group_id, prompts}, %{state | parked: parked}}
  end

  # A timer for a group answered meanwhile finds nothing parked.
  defp ask_timed_out(state, group_id) do
    case Map.pop(state.parked, group_id) do
      {nil, _parked} ->
        state

      {_group, parked} ->
        verdict = {:deny, {:ask_timeout, %{ms: Keyword.fetch!(state.policy, :ask_timeout)}}}

        with {:error, _reason} <- append(state, group_id, {:verdict, :post_review, verdict}),
             do: close_group(state, group_id, :ask_timeout)

        %{state | parked: parked}
    end
  end

  # Everything before the approval is journaled leaves the group parked.
  defp approve_parked(state, token, by) do
    with :ok <- port_up(state),
         {:ok, group} <- Parked.fetch(state.parked, token),
         :ok <- live_approval(state, approval_group(group, token)) do
      if current_attempt?(state, group) do
        context_stage(
          state,
          :approval_context,
          %{group_id: token, group: group, by: by},
          group.context,
          group.intent
        )
      else
        not_armed(%{state | parked: Parked.delete(state.parked, token)}, token)
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp finish_approval_context(
         state,
         %{group: %{proposal_only: true} = group} = pending,
         context,
         context_at
       ) do
    approval = approval_group(group, pending.group_id)

    with :ok <- authorized_approval(state, approval),
         :ok <- port_up(state) do
      attrs = Map.merge(approval, %{context: context, context_at: context_at, by: pending.by})
      start_review(state, :proposal_approval_review, attrs)
    else
      {:error, reason} -> refuse_approval_place(state, approval, reason)
    end
  end

  defp finish_approval_context(state, pending, context, context_at),
    do: approved(state, pending.group_id, pending.group, pending.by, context, context_at)

  defp finish_approval_review(state, pending, result) do
    with :ok <- authorized_approval(state, pending),
         {:ok, response, warnings} <- result,
         true <- proposal_review?(state, pending.intent, response, warnings),
         :ok <- append(state, pending.group_id, {:review, response}),
         :ok <-
           safe(fn ->
             Journal.record_context(pending.group_id, pending.context, state.journal)
           end),
         :ok <- authorized_approval(state, pending),
         :ok <- append(state, pending.group_id, {:approval, :approved, pending.by}) do
      recheck(state, pending.group_id, pending, pending.context, pending.context_at)
    else
      {:error, reason} -> refuse_approval_place(state, pending, reason)
      false -> refuse_approval_place(state, pending, :customer_approval_unconfirmed)
    end
  end

  defp authorized_approval(state, pending) do
    with :ok <- live_approval(state, pending) do
      if current_attempt?(state, pending), do: :ok, else: {:error, :not_armed}
    end
  end

  defp approval_group(%{proposal_only: true} = group, token),
    do: Map.merge(group, %{group_id: token, parked_approval: true})

  defp approval_group(group, _token), do: group

  defp live_approval(state, %{parked_approval: true, group_id: id, deadline: deadline}) do
    if Map.has_key?(state.parked, id) and System.monotonic_time(:millisecond) < deadline,
      do: :ok,
      else: {:error, :ask_timeout}
  end

  defp live_approval(_state, _pending), do: :ok

  defp unpark_approval(state, %{parked_approval: true, group_id: id}),
    do: %{state | parked: Parked.delete(state.parked, id)}

  defp unpark_approval(state, _pending), do: state

  defp refuse_approval_place(state, %{parked_approval: true, group_id: id}, :ask_timeout),
    do: {:reply, {:error, :ask_timeout}, ask_timed_out(state, id)}

  defp refuse_approval_place(state, pending, :not_armed),
    do: not_armed(unpark_approval(state, pending), pending.group_id)

  defp refuse_approval_place(state, pending, reason),
    do: refuse_place(unpark_approval(state, pending), pending.group_id, reason)

  defp approved(state, group_id, group, by, context, context_at) do
    unparked = %{state | parked: Parked.delete(state.parked, group_id)}

    with true <- current_attempt?(state, group),
         :ok <- safe(fn -> Journal.record_context(group_id, context, state.journal) end),
         :ok <- append(state, group_id, {:approval, :approved, by}) do
      recheck(unparked, group_id, group, context, context_at)
    else
      false ->
        not_armed(unparked, group_id)

      {:error, {:invalid_entry, _} = reason} ->
        {:reply, {:error, reason}, state}

      {:error, reason} ->
        _ = close_group(unparked, group_id, :approval_failed)
        {:reply, {:error, reason}, unparked}
    end
  end

  defp recheck(state, group_id, group, context, context_at) do
    verdict = Policy.evaluate(group.intent, context)

    case {append(state, group_id, {:verdict, :post_review, verdict}), verdict} do
      {{:error, reason}, _verdict} ->
        _ = close_group(state, group_id, :approval_failed)
        {:reply, {:error, reason}, unpark_approval(state, group)}

      {:ok, {:deny, {:drawdown_breaker, detail} = reason}} ->
        Halt.pause(:drawdown_halt,
          journal: state.journal,
          strategies: state.strategies,
          detail: %{"group_id" => group_id, "detail" => Codec.term(detail)}
        )

        {:reply, {:deny, group_id, reason}, unpark_approval(state, group)}

      {:ok, {:deny, reason}} ->
        {:reply, {:deny, group_id, reason}, unpark_approval(state, group)}

      {:ok, _ask_answered_or_allow} ->
        place(state, Map.merge(group, %{group_id: group_id, context_at: context_at}))
    end
  end

  # Dropped from the parked map whatever the journal says: without its
  # receipt the group can never reach `placing`.
  defp finish_parked(state, token, entry) do
    case Parked.pop(state.parked, token) do
      {:ok, parked} -> {:reply, append(state, token, entry), %{state | parked: parked}}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # The port can go down between review and here (its EXIT handled before
  # the review result): close the group without `placing`, send nothing.
  # So can the mode: a disarm while the group was parked or in review.
  defp place(state, %{intent: intent, group_id: group_id} = pending) do
    cond do
      port_up(state) != :ok ->
        refuse_approval_place(state, pending, :port_not_ready)

      not current_attempt?(state, pending) ->
        refuse_approval_place(state, pending, :not_armed)

      intent.kind in [:cancel, :decline] ->
        send_order(state, intent, group_id, pending.receipt, pending.customer_approval_required)

      true ->
        clock = state.clock

        attrs =
          Map.take(pending, [
            :intent,
            :group_id,
            :receipt,
            :authorization,
            :customer_approval_required,
            :proposal_only,
            :parked_approval,
            :reviewed_port,
            :session_token,
            :deadline,
            :lease,
            :context_at
          ])

        read_stage(state, :place_clock, attrs, fn -> Clock.now(clock) end)
    end
  end

  defp placement_epoch(%DateTime{} = at, %DateTime{} = finished) do
    if DateTime.compare(finished, at) != :lt and
         MarketCalendar.day_start(finished) == MarketCalendar.day_start(at) and
         MarketCalendar.session(finished) == MarketCalendar.session(at),
       do: :ok,
       else: {:error, {:context, :clock_changed}}
  end

  defp placement_epoch(_at, _finished), do: {:error, {:context, :clock_changed}}

  defp refuse_place(state, group_id, reason) do
    status =
      case reason do
        {:context, :clock_changed} -> :clock_changed
        :port_not_ready -> :port_not_ready
        :customer_approval_unconfirmed -> :customer_approval_unconfirmed
        _ -> :placing_refused
      end

    case close_group(state, group_id, status) do
      :ok -> {:reply, {:error, reason}, state}
      {:error, close_error} -> {:reply, {:error, {:close_failed, reason, close_error}}, state}
    end
  end

  defp not_armed(state, group_id) do
    _ = close_group(state, group_id, :not_armed)
    {:reply, {:error, :not_armed}, state}
  end

  defp send_order(state, intent, group_id, receipt, customer_approval_required, handoff \\ %{})

  defp send_order(
         %{require_customer_approval: true} = state,
         %Intent{kind: kind},
         group_id,
         _receipt,
         customer_approval_required,
         _handoff
       )
       when kind not in [:cancel, :decline] and customer_approval_required != true do
    refuse_place(state, group_id, :customer_approval_unconfirmed)
  end

  defp send_order(state, intent, group_id, receipt, customer_approval_required, handoff) do
    env = %{
      port: Map.get(handoff, :reviewed_port, state.port),
      catalog: state.catalog,
      journal: state.journal,
      account: state.account,
      key: state.key,
      timeout: state.place_timeout,
      customer_approval_required: customer_approval_required
    }

    env = Map.merge(env, handoff)
    ProposalSession.bind_lease(state.proposal_session, env[:session_token], env[:lease])

    reply =
      case Place.run(receipt, intent, group_id, env) do
        {:ok, status, response} ->
          {:ok, %{group_id: group_id, status: status, response: response, journaled: true}}

        {:error, {:order_unjournaled, status, response, reason}} ->
          {:ok,
           %{
             group_id: group_id,
             status: status,
             response: response,
             journaled: false,
             journal_error: reason
           }}

        # `placing` was refused, the receipt failed, or the intent has no
        # order tool: nothing was sent.
        {:error, reason} ->
          _ = close_group(state, group_id, :placing_refused)
          {:error, reason}
      end

    {:reply, reply, state}
  end

  # -- Reconciliation -------------------------------------------------------------

  @approvals_per_call 100

  defp reconcile_now(state, bound) do
    with :ok <- port_up(state),
         {:ok, entries} <- safe(fn -> Journal.unresolved(state.journal) end) do
      env = Map.take(state, [:port, :catalog, :account, :clock, :reconcile_min_age_ms])

      read_stage(state, :reconcile, %{}, fn ->
        {eligible, unbound} = Enum.split_with(entries, &(&1["account_number"] == env.account))

        {unknown, pending} =
          Enum.split_with(eligible, &(&1["status"] == "unknown" and &1["proposal_only"] != true))

        failures = Enum.map(unbound, &resolution_failure(&1, :unverified_account))

        {:ok,
         failures ++ resolve_unknown(env, unknown, bound) ++ resolve_pending(env, pending, bound)}
      end)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp journal_resolutions(state, candidates) do
    {resolved, failures} =
      Enum.reduce(candidates, {[], []}, &commit_resolution(state.journal, &1, &2))

    case failures do
      [] -> {:ok, Enum.reverse(resolved)}
      _ -> {:error, %{resolved: Enum.reverse(resolved), failures: Enum.reverse(failures)}}
    end
  end

  defp commit_resolution(
         journal,
         {:unresolved, %{reason: :ambiguous_approval_identity} = failure},
         {resolved, failures}
       ) do
    case safe(fn -> Journal.record_approval_ambiguity(failure.group_id, journal) end) do
      :ok -> {resolved, [failure | failures]}
      {:error, reason} -> {resolved, [Map.put(failure, :journal_error, reason) | failures]}
    end
  end

  defp commit_resolution(_journal, {:unresolved, failure}, {resolved, failures}),
    do: {resolved, [failure | failures]}

  defp commit_resolution(journal, {entry, resolution, detail}, {resolved, failures}) do
    case safe(fn -> Journal.resolve(entry["group_id"], resolution, detail, journal) end) do
      :ok ->
        result = %{
          group_id: entry["group_id"],
          intent_id: entry["intent_id"],
          resolution: resolution
        }

        {[result | resolved], failures}

      {:error, reason} ->
        {:unresolved, failure} = resolution_failure(entry, {:journal, reason})
        {resolved, [failure | failures]}
    end
  end

  defp resolution_failure(entry, reason),
    do:
      {:unresolved, %{group_id: entry["group_id"], intent_id: entry["intent_id"], reason: reason}}

  defp resolve_unknown(_state, [], _bound), do: []

  defp resolve_unknown(state, entries, bound) do
    args = %{
      "account_number" => state.account,
      "agent_initiated" => true,
      "created_at_gte" => entries |> Enum.map(& &1["at"]) |> Enum.min() |> String.slice(0, 10)
    }

    case Read.listing(
           state.port,
           state.catalog,
           "get_equity_orders",
           args,
           ["orders", "results"],
           bound
         ) do
      {:ok, orders} ->
        correlate_orders(state, entries, orders)

      {:error, reason} ->
        Enum.map(entries, &resolution_failure(&1, {:orders, reason}))
    end
  end

  defp correlate_orders(state, entries, orders) do
    rows = Enum.map(orders, &order_identity(&1, state.account))
    ref_count = rows |> Enum.flat_map(& &1.refs) |> Enum.frequencies()
    id_count = rows |> Enum.flat_map(& &1.ids) |> Enum.frequencies()
    valid_rows = Enum.filter(rows, &unique_order?(&1, ref_count, id_count))
    by_ref = Map.new(valid_rows, &{&1.ref, &1.detail})
    complete? = length(rows) == map_size(by_ref)
    now = Clock.now(state.clock)

    Enum.flat_map(entries, &resolve_order(state, &1, by_ref, complete?, now))
  end

  defp resolve_order(state, entry, by_ref, complete?, now) do
    case Map.fetch(by_ref, Place.ref_id(entry["intent_id"])) do
      {:ok, detail} -> [{entry, "placed", detail}]
      :error when not complete? -> [resolution_failure(entry, :incomplete_order_identity)]
      :error -> if absent?(state, entry, now), do: [{entry, "absent", %{}}], else: []
    end
  end

  defp unique_order?(%{ref: ref, id: id, account_matches?: true}, refs, ids),
    do: usable_ref?(ref) and is_binary(id) and refs[ref] == 1 and ids[id] == 1

  defp unique_order?(_row, _refs, _ids), do: false

  defp usable_ref?(ref) when is_binary(ref),
    do:
      Regex.match?(
        ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-8[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/,
        ref
      )

  defp usable_ref?(_ref), do: false

  defp order_identity(order, account) when is_map(order) do
    args = if is_map(order["args"]), do: order["args"], else: %{}
    refs = Enum.uniq([order["ref_id"], args["ref_id"]])
    ids = Enum.uniq([order["order_id"], order["id"]])
    id = identity(ids)

    %{
      ref: identity(refs),
      id: id,
      refs: refs,
      ids: ids,
      detail: %{"order_id" => id, "state" => order["state"]},
      account_matches?: account_matches?(order, account)
    }
  end

  defp order_identity(_row, _account), do: %{refs: [], ids: []}

  defp account_matches?(row, account) do
    args_account =
      case row["args"] do
        %{"account_number" => number} -> number
        _ -> nil
      end

    Enum.all?([row["account_number"], args_account], &(&1 in [nil, account]))
  end

  defp identity(values) do
    case values |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [value] when is_binary(value) and byte_size(value) > 0 -> value
      _ -> nil
    end
  end

  defp absent?(_state, %{"approval_required" => true}, _now), do: false
  defp absent?(_state, _entry, {:error, _reason}), do: false

  defp absent?(state, %{"at" => at}, {:ok, now}) do
    case DateTime.from_iso8601(at) do
      {:ok, placed_at, _offset} ->
        DateTime.diff(now, placed_at, :millisecond) >= state.reconcile_min_age_ms

      {:error, _reason} ->
        false
    end
  end

  defp resolve_pending(state, entries, bound) do
    {identified, unidentified} = Enum.split_with(entries, &is_binary(&1["approval_id"]))
    missing = Enum.map(unidentified, &resolution_failure(&1, :missing_approval_id))
    counts = Enum.frequencies_by(identified, & &1["approval_id"])
    {unique, repeated} = Enum.split_with(identified, &(counts[&1["approval_id"]] == 1))

    missing ++
      Enum.map(repeated, &resolution_failure(&1, :ambiguous_approval_identity)) ++
      (unique
       |> Enum.chunk_every(@approvals_per_call)
       |> Enum.flat_map(&resolve_pending_chunk(state, &1, bound)))
  end

  defp resolve_pending_chunk(state, entries, bound) do
    ids = Enum.map(entries, & &1["approval_id"])
    args = %{"account_number" => state.account, "approval_ids" => ids}

    case Read.listing(
           state.port,
           state.catalog,
           "get_trade_approvals",
           args,
           ["approvals", "results"],
           bound
         ) do
      {:ok, rows} ->
        approvals = Enum.reduce(rows, %{}, &index_approval/2)
        Enum.flat_map(entries, &resolve_approval(&1, approvals, state.account))

      {:error, reason} ->
        Enum.map(entries, &resolution_failure(&1, {:approvals, reason}))
    end
  end

  defp index_approval(row, indexed) when is_map(row) do
    ids = Enum.uniq([row["approval_id"], row["id"]])
    Enum.reduce(ids, indexed, &Map.update(&2, &1, [row], fn rows -> [row | rows] end))
  end

  defp index_approval(_row, indexed), do: indexed

  defp resolve_approval(entry, approvals, account) do
    id = entry["approval_id"]

    case approvals[id] do
      [approval] -> resolve_approval_row(entry, approval, account, id)
      nil -> [resolution_failure(entry, :unverified_approval)]
      _ -> [resolution_failure(entry, :ambiguous_approval_identity)]
    end
  end

  defp resolve_approval_row(entry, approval, account, id) do
    cond do
      row_identity(approval, "approval_id") != id ->
        [resolution_failure(entry, :ambiguous_approval_identity)]

      not account_matches?(approval, account) ->
        [resolution_failure(entry, :unverified_approval_account)]

      true ->
        approval_resolution(entry, approval)
    end
  end

  defp row_identity(row, key) when is_map(row), do: identity([row[key], row["id"]])

  defp approval_resolution(%{"proposal_only" => true} = entry, approval) do
    case ProposalEvidence.reconcile(approval, entry["approval_id"], entry["proposal_args"]) do
      :pending -> []
      {:ok, resolution, detail} -> [{entry, resolution, detail}]
      {:error, reason} -> [resolution_failure(entry, reason)]
    end
  end

  defp approval_resolution(entry, approval) do
    detail = %{
      "approval_id" => entry["approval_id"],
      "state" => identity([approval["state"], approval["status"]]),
      "order_id" => identity([approval["order_id"]])
    }

    case detail do
      %{"state" => state, "order_id" => id}
      when state in ["approved", "auto_approved", "auto-approved"] and is_binary(id) ->
        [{entry, "approved", detail}]

      %{"state" => state} when state in ["declined", "expired"] ->
        [{entry, state, detail}]

      %{"state" => "pending"} ->
        []

      _ ->
        [resolution_failure(entry, :unreadable_approval_state)]
    end
  end

  # -- Halt -----------------------------------------------------------------------

  # Robinhood lists open and closed orders together, newest first, a fixed
  # number per page: one listing per open state, every page, keeps closed
  # orders from pushing open ones off the first page. The states are read in
  # lifecycle order, so an order that moves on between two listings is read
  # by the later one.
  @open_states ["new", "unconfirmed", "queued", "confirmed", "partially_filled"]
  @closed_states ["filled", "cancelled", "canceled", "rejected", "failed", "expired", "voided"]

  # Open orders and pending approvals are listed through the read stage;
  # every cancel and decline gets its own group (no review tool, ALLOW by
  # policy), then `Place.run_many/3` sends them all at once under `bound`.
  defp halt_orders_now(state, bound) do
    case port_up(state) do
      :ok ->
        env = Map.take(state, [:port, :catalog, :account])
        read_stage(state, :halt, %{bound: bound}, fn -> halt_listings(env, bound) end)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp halt_listings(env, bound) do
    account = %{"account_number" => env.account}

    # Poll approvals first. A proposal approved during that read can already
    # appear in the subsequent order scan.
    approvals =
      listings(env, bound, ["approvals", "results"], "approval_id", [
        {"get_trade_approvals", account}
      ])

    calls =
      Enum.map(@open_states, fn status ->
        {"get_equity_orders", Map.merge(account, %{"agent_initiated" => true, "state" => status})}
      end)

    orders = listings(env, bound, ["orders", "results"], "order_id", calls)
    {:ok, orders, approvals}
  end

  defp halt_orders_listed(state, %{first: first}, bound, orders, approvals) do
    case port_up(state) do
      :ok ->
        attempted = Map.new(first.results, &{{&1.kind, &1.id}, true})
        cancels = halt_intents(orders, :cancel, attempted)
        results = first.results ++ send_halt_orders(state, bound, cancels)
        lingering = Enum.filter(listed_ids(orders), &Map.has_key?(attempted, {:cancel, &1}))
        errors = if lingering == [], do: [], else: [{:orders_still_open_after_cleanup, lingering}]
        orders = merge_listings(first.orders, orders, errors)
        approvals = merge_listings(first.approvals, approvals, pending_approval_errors(approvals))
        {:reply, {:ok, %{orders: orders, approvals: approvals, results: results}}, state}

      {:error, reason} ->
        incomplete_halt(state, first, reason)
    end
  end

  defp halt_orders_listed(state, _pending, bound, orders, approvals) do
    case port_up(state) do
      :ok ->
        intents =
          halt_intents(orders, :cancel, %{}) ++
            halt_intents(approvals, :decline, %{})

        summary = %{
          orders: orders,
          approvals: approvals,
          results: send_halt_orders(state, bound, intents)
        }

        finish_or_rescan_halt(state, bound, approvals, summary)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp finish_or_rescan_halt(state, bound, approvals, summary) do
    if listed_ids(approvals) == [] do
      {:reply, {:ok, summary}, state}
    else
      env = Map.take(state, [:port, :catalog, :account])

      read_stage(state, :halt, %{bound: bound, first: summary}, fn ->
        halt_listings(env, bound)
      end)
    end
  end

  defp incomplete_halt(state, first, reason) do
    orders = merge_listings(first.orders, {:ok, []}, [reason])
    approvals = merge_listings(first.approvals, {:ok, []}, [reason])
    {:reply, {:ok, %{first | orders: orders, approvals: approvals}}, state}
  end

  defp pending_approval_errors(approvals) do
    if listed_ids(approvals) == [], do: [], else: [:pending_approvals_after_sweep]
  end

  defp merge_listings(first, second, errors) do
    listing_result(
      Enum.uniq(listed_ids(first) ++ listed_ids(second)),
      listing_errors(first) ++ listing_errors(second) ++ errors
    )
  end

  defp listed_ids({:ok, ids}), do: ids
  defp listed_ids({:error, {:incomplete, ids, _errors}}), do: ids

  defp listing_errors({:ok, _ids}), do: []
  defp listing_errors({:error, {:incomplete, _ids, errors}}), do: errors

  defp send_halt_orders(state, bound, intents) do
    {previous, pending} =
      Enum.split_with(intents, fn intent ->
        Journal.cleanup_confirmed?(state.journal, state.account, intent.kind, intent.order_id)
      end)

    {ready, refused} =
      pending
      |> Enum.map(&open_unreviewed(state, &1))
      |> Enum.split_with(&match?({:ok, _item}, &1))

    sent = Place.run_many(Enum.map(ready, &elem(&1, 1)), send_env(state), bound)
    intent_of = Map.new(ready, fn {:ok, {_receipt, intent, group_id}} -> {group_id, intent} end)

    results =
      Enum.map(sent, fn {group_id, outcome} ->
        halt_result(Map.fetch!(intent_of, group_id), group_id, outcome)
      end) ++
        Enum.map(refused, fn {:error, intent, reason} -> halt_result(intent, nil, reason) end)

    results ++ Enum.map(previous, &halt_result(&1, nil, :previously_confirmed))
  end

  defp listings(state, bound, keys, id_key, calls) do
    {ids, errors} =
      Enum.reduce(calls, {[], []}, fn {tool, args}, {ids, errors} ->
        {items, page_errors} =
          case Read.listing_partial(state.port, state.catalog, tool, args, keys, bound) do
            {:ok, items} -> {items, []}
            {:error, items, reason} -> {items, [collapse(reason)]}
          end

        {recognized, row_errors} = open_ids(items, id_key, args["state"], state.account)
        failures = Enum.map(page_errors ++ row_errors, &{tool, args["state"], &1})
        {ids ++ recognized, errors ++ failures}
      end)

    listing_result(Enum.uniq(ids), errors)
  end

  defp listing_result(ids, []), do: {:ok, ids}
  defp listing_result(ids, errors), do: {:error, {:incomplete, ids, errors}}

  defp open_ids(items, id_key, queried_state, account) do
    Enum.reduce(items, {[], []}, &open_row(&1, id_key, queried_state, account, &2))
  end

  defp open_row(item, id_key, queried_state, account, {ids, errors}) when is_map(item) do
    state = identity([item["state"], item["status"]])
    id = row_identity(item, id_key)

    cond do
      not account_matches?(item, account) -> {ids, [:unverified_cleanup_account | errors]}
      closed_row?(state, id_key) -> {ids, errors}
      not valid_cleanup_id?(id, id_key) -> {ids, [:unreadable_open_row | errors]}
      open_row?(state, id_key) -> {[id | ids], errors}
      not is_nil(queried_state) -> {[id | ids], [:unreadable_open_order_state | errors]}
      true -> {ids, [:unreadable_open_row | errors]}
    end
  end

  defp open_row(_item, _key, _state, _account, {ids, errors}),
    do: {ids, [:unreadable_open_row | errors]}

  defp closed_row?(state, "approval_id"),
    do: state in ["declined", "approved", "auto_approved", "auto-approved", "expired"]

  defp closed_row?(state, "order_id"), do: state in @closed_states

  defp open_row?("pending", "approval_id"), do: true
  defp open_row?(state, "order_id"), do: state in @open_states
  defp open_row?(_state, _key), do: false

  defp valid_cleanup_id?(id, id_key) do
    build = if id_key == "order_id", do: &Intent.cancel/2, else: &Intent.decline/2
    match?({:ok, _}, build.(id, provenance: :human, id: "halt"))
  end

  defp halt_intents(listed, kind, attempted) do
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)

    for id <- listed_ids(listed),
        not Map.has_key?(attempted, {kind, id}) do
      build = if kind == :cancel, do: &Intent.cancel/2, else: &Intent.decline/2
      intent_id = "halt-#{kind}-#{Place.ref_id(id)}-#{nonce}"
      {:ok, intent} = build.(id, provenance: :human, id: intent_id)
      intent
    end
  end

  defp open_unreviewed(state, intent) do
    # Human cancels and declines bypass trading rules and need no fetched
    # context, counters or caller clock, even when that clock is held.
    context = %Context{policy: state.policy}

    with {:ok, nil} <- placed_before(state, intent),
         {:ok, group_id} <- open(state, intent, context, :cleanup),
         verdict = Policy.evaluate(intent, context),
         :ok <- append(state, group_id, {:verdict, :pre_review, verdict}),
         {:ok, response, []} <- Review.run(nil, %{}, intent, state.account, state.review_timeout),
         :ok <- append(state, group_id, {:review, response}),
         :ok <- append(state, group_id, {:verdict, :post_review, verdict}) do
      {:ok, {ReviewReceipt.issue(Secret.reveal(state.key), intent, group_id), intent, group_id}}
    else
      {:ok, group_id} when is_binary(group_id) -> {:error, intent, {:already_attempted, group_id}}
      {:error, reason} -> {:error, intent, reason}
    end
  end

  defp halt_result(intent, group_id, outcome) do
    %{kind: intent.kind, id: intent.order_id, group_id: group_id, outcome: outcome}
  end

  defp send_env(state) do
    %{
      port: state.port,
      catalog: state.catalog,
      journal: state.journal,
      account: state.account,
      timeout: state.place_timeout,
      customer_approval_required: false,
      key: state.key
    }
  end

  # -- Context and journal ------------------------------------------------------

  # The day starts at the New York midnight before this executor's clock;
  # no caller input moves it. With an intent, the fields the executor
  # fetches are read first (a cancel needs none).
  defp fill(state, %Context{} = context, intent) do
    with {:ok, now} <- Clock.now(state.clock),
         day_start = MarketCalendar.day_start(now),
         {:ok, notional} <- safe(fn -> Journal.today_notional(day_start, state.journal) end),
         {:ok, count} <- safe(fn -> Journal.orders_last_minute(now, state.journal) end),
         {:ok, context, context_at} <- fetched(state, context, intent, now) do
      {:ok,
       %{context | policy: state.policy, today_notional: notional, orders_last_minute: count},
       context_at}
    else
      {:error, reason} -> {:error, {:context, reason}}
    end
  end

  defp fetched(_state, context, %Intent{kind: kind}, now) when kind in [:cancel, :decline],
    do: {:ok, context, now}

  defp fetched(state, context, intent, now) do
    env = %{
      port: state.port,
      catalog: state.catalog,
      account: state.account,
      journal: state.journal,
      timeout: state.review_timeout,
      now: now
    }

    context = ContextBuilder.build(intent, context, env)

    with {:ok, finished} <- Clock.now(state.clock),
         true <-
           DateTime.compare(finished, now) != :lt and
             MarketCalendar.day_start(finished) == MarketCalendar.day_start(now) do
      {:ok, %{context | market_session: MarketCalendar.session(finished)}, finished}
    else
      false -> {:error, :clock_changed}
      {:error, _reason} = error -> error
    end
  end

  defp close_group(state, group_id, reason) do
    with {:error, error} <- append(state, group_id, {:close, reason}) do
      Logger.warning(
        "[Broker.Executor] could not close group #{group_id} (#{reason}): " <>
          inspect(error, structs: false)
      )

      {:error, error}
    end
  end

  defp append(state, group_id, entry),
    do: safe(fn -> Journal.append_to_group(group_id, entry, state.journal) end)

  defp safe(fun) do
    fun.()
  catch
    :exit, reason -> {:error, {:journal_down, reason}}
  end
end
