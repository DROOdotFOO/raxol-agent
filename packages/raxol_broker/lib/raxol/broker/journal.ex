defmodule Raxol.Broker.Journal do
  @moduledoc """
  The broker's decision journal: one hash-chained `Raxol.Agent.Journal.FileStore`
  per install, at `~/.raxol/broker/journal` (`$RAXOL_BROKER_JOURNAL` or the
  `:path` option), opened private (directory 0700, files 0600).

  Every order decision is a group of records sharing a `group_id`: the
  intent, a context snapshot, the `:pre_review` and `:post_review` verdicts,
  the review response, any approval of an ASK, `placing`, and a terminal
  record (order response, DENY verdict, declined approval or close). This
  process is the only appender and syncs every broker record to disk before
  replying.

  ## Claim

  `claim/1` claims the journal for the calling process until it exits. Only
  a process whose proc_lib initial call is `{Raxol.Broker.Executor, :init,
  1}` may claim (`{:error, :not_an_executor}`); another live claimant is
  `{:error, {:journal_claimed, pid}}`. Every group write is checked against
  the claim before anything the caller sent is read: `{:error, :unclaimed}`
  or `{:error, {:not_claimant, id}}`. A new group's intent and context are
  then rebuilt from plain data, so no protocol of caller data runs here.
  `append_fill/2` is not a group write and takes no claim.

  ## Placing

  `{:placing}` is written only when the group has a review and an ALLOW
  post-review verdict or an approval (`{:not_reviewed, id}`), and no other
  group placed the same intent id without failing (`{:duplicate_intent,
  other}`). The journal prices the order from the group's own intent and
  context and records that notional (`{:unpriced_order, reason}` otherwise;
  cancels record nil). After `placing` only an order response or a close
  may follow; a close then records an `unknown` outcome.

  ## Writes and recovery

  Group writes wait `:infinity` by default; a caller that gives up does not
  undo its write. Each Writer call is bounded by `:write_deadline` (default
  60 s); a Writer that misses it is killed and the journal stops with
  `{:writer_stalled, ms}`. It never answers `{:error, _}` there: the write
  may still land, and a `placing` landing after its group was closed as
  refused would turn an unsent order into a counted unknown.

  On start the chain is verified. A damaged journal stays up but refuses
  every append and query. On a healthy one, every group left open is closed:
  as `crash_before_verdict` (DENY) without `placing`, as
  `crash_outcome_unknown` (still counted) with it.

  Queries read an ETS table named after the server. An order counts toward
  `today_notional/2` and `orders_last_minute/2` from its `placing` record
  until a `:failed` response; cancels never count. The day boundary is the
  caller's, a UTC instant. Queries are `{:error, _}` while the journal is
  damaged or down, so a context left `nil` denies. `placing_for_intent/2`
  is the executor's idempotency check. `verify/1` walks the chain on disk
  now, where `status/1` reports what start found; arming must call it first.

  ## Events

  Strategy runners record emitted intents before handing them to the executor.
  An intent stays pending until a dispatch record names it. A restarted runner
  resends pending intents and the executor checks whether it already placed them.
  The journal also tracks added strategies until a stop record names them.
  Event writes require no claim and follow the same durability rules as group writes.

    * `mode`: `armed` (`record_armed/2`) or `disarmed` (`record_disarmed/2`).
      `mode/1` reads the latest; with none the broker is disarmed. Only
      `Raxol.Broker.Mode.arm/1`, after its checks, may write an `armed`
      record: `Raxol.Broker.Executor.StructureTest` fails if any other
      module references `record_armed/2`. Disarming is open to anyone.
    * `halt`: strategies paused or stopped and why (`Raxol.Broker.Halt`).
    * `resolve`: how an order whose outcome was unknown, or a proposal
      pending the owner's approval, turned out (`resolve/4`). An order the
      broker never received, or a proposal declined or expired, stops
      counting and frees its intent id.
    * `day_baseline`: the first live USD account total observed in the first
      60 seconds after New York midnight (`record_day_baseline/2`).
      Only `Raxol.Broker.DailyBaseline` references that writer in production.
      `day_baseline/3` reads the exact account/day's durable value; duplicate
      writes cannot reset losses, and invalid or duplicate recovery records
      make the journal unavailable. There is no intraday/manual substitute.
  """

  use GenServer

  require Logger

  alias Raxol.Agent.Journal.FileStore
  alias Raxol.Agent.OperatorFile
  alias Raxol.Broker.{Intent, JournalReports, Policy, Redact}
  alias Raxol.Broker.Journal.{Codec, Groups, Index}
  alias Raxol.Broker.Executor.{Place, ProposalEvidence, Review}
  alias Raxol.Broker.Policy.Context

  @recent 20
  @event_types ~w(emit dispatch strategy mode halt resolve)
  @observation_types ~w(proposal_binding reconcile_issue)
  # Halt reasons that pause the strategy runners, and the pause they set;
  # and the reasons that end one, written only by `record_resume/2`.
  @pauses %{"drawdown_halt" => :drawdown_halt, "dead_man_pause" => :dead_man}
  @resumes %{"dead_man_resume" => :dead_man}
  @types ~w(intent context verdict review approval placing order close fill day_baseline) ++
           @event_types ++ @observation_types
  @phases [:pre_review, :post_review]
  @order_statuses [:placed, :pending_approval, :failed, :unknown]
  @decisions [:approved, :declined]
  @before_placing [:context, :verdict, :review, :approval, :placing]
  @default_write_deadline 60_000

  @type server :: atom()
  @type group_id :: String.t()
  @type entry ::
          {:verdict, :pre_review | :post_review, Policy.result()}
          | {:context, Context.t()}
          | {:review, map()}
          | {:approval, :approved | :declined, String.t()}
          | {:placing}
          | {:order, :placed | :pending_approval | :failed | :unknown, map()}
          | {:close, atom()}
  @type group :: %{intent: Intent.t(), context: Context.t(), entries: [entry()]}
  @type fill :: %{
          order_id: String.t(),
          symbol: String.t(),
          side: :buy | :sell,
          qty: Decimal.t(),
          price: Decimal.t(),
          realized_pnl: Decimal.t()
        }
  @type status :: :ok | {:damaged, pos_integer()} | {:error, term()}

  @doc """
  Start the journal. Options: `:name` (default `#{inspect(__MODULE__, structs: false)}`, also
  the ETS table name), `:path`, `:clock`, a zero-arity function returning
  the UTC `DateTime` stamped on records (default `DateTime.utc_now/0`), and
  `:write_deadline`, the milliseconds each Writer call may take before the
  journal kills the Writer and stops (default 60_000, see "Writes and recovery").
  A shared Writer must run on the Journal's BEAM node. The locked FileStore
  requires a local Writer for the flush used by recovery and verification.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    :ok = JournalReports.install!()
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}
  end

  @doc "The journal directory: `:path`, `$RAXOL_BROKER_JOURNAL`, or `~/.raxol/broker/journal`."
  @spec path(keyword()) :: Path.t() | nil
  def path(opts \\ []),
    do: Keyword.get(opts, :path) || OperatorFile.path("RAXOL_BROKER_JOURNAL", "broker/journal")

  @doc "Identify the account and policy checked by arming."
  @spec authorization(String.t(), keyword()) :: map()
  def authorization(account, policy) do
    encoded = :erlang.term_to_binary(Enum.sort(policy), [:deterministic])
    %{"account_number" => account, "policy_digest" => digest(encoded)}
  end

  @doc "The current executor's account and policy, if it has claimed this journal."
  @spec executor_authorization(server()) :: map() | nil
  def executor_authorization(server) do
    case select(fn -> :ets.lookup(server, :executor_authorization) end) do
      [{:executor_authorization, binding}] -> binding
      _ -> nil
    end
  end

  @doc "Whether the arm was recorded for this journal directory."
  @spec bound_arm?(server(), map()) :: boolean()
  def bound_arm?(server, record) do
    case directory(server) do
      path when is_binary(path) -> record["journal_digest"] == digest(path)
      _ -> false
    end
  end

  defp digest(bytes),
    do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  @doc "Capture the armed generation for a broker attempt."
  @spec placement_generation(server(), map()) :: reference() | nil
  def placement_generation(server, binding) do
    with false <- binding["session_binding"] == "unverified",
         {:ok, generation} <- arm_generation(server),
         false <- halt_pending?(server),
         {:ok, :armed, record} <- mode(server),
         true <- bound_arm?(server, record),
         true <- Map.take(record, Map.keys(binding)) == binding,
         {:ok, ^generation} <- arm_generation(server) do
      generation
    else
      _ -> nil
    end
  end

  @doc "The selected directory of a running journal."
  @spec directory(server()) :: Path.t() | nil
  def directory(server) do
    case select(fn -> :ets.lookup(server, :directory) end) do
      [{:directory, path}] -> path
      _ -> nil
    end
  end

  @doc "Split a journal path into `{base_dir, session_id}` for FileStore's read-side functions."
  @spec location(Path.t()) :: {Path.t(), String.t()}
  def location(path) do
    path = Path.expand(path)
    {Path.dirname(path), Path.basename(path)}
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    name = Keyword.fetch!(opts, :name)

    with {:ok, deadline} <- write_deadline(opts),
         path when is_binary(path) <- path(opts) || {:error, :no_journal_path},
         path = Path.expand(path),
         {:ok, handle} <- open_store(path) do
      table = Index.new(name)
      :ets.insert(table, {:directory, path})
      :ets.insert(table, {:halt_request_path, Raxol.Broker.HaltRequest.path(path)})
      :ets.insert(table, {:arm_generation, make_ref()})

      state = %{
        handle: handle,
        table: table,
        clock: Keyword.get(opts, :clock, &DateTime.utc_now/0),
        write_deadline: deadline,
        open: %{},
        claimant: nil,
        status: :ok
      }

      recover(state)
    else
      {:error, reason} -> {:stop, {:journal_open_failed, reason}}
    end
  end

  # The largest timeout a receive accepts.
  @max_deadline 4_294_967_295

  defp write_deadline(opts) do
    case Keyword.get(opts, :write_deadline, @default_write_deadline) do
      ms when is_integer(ms) and ms > 0 and ms <= @max_deadline -> {:ok, ms}
      _other -> {:error, :invalid_write_deadline}
    end
  end

  defp open_store(path) do
    {base, session} = location(path)

    opts = [
      base_dir: base,
      chain: true,
      private: true,
      immediate_sync_types: @types,
      title: "raxol broker journal"
    ]

    with {:ok, handle} <- JournalReports.open_store(session, opts) do
      # A joined Writer was started by (and is linked to) another process:
      # link it here too, so its death stops this journal instead of leaving
      # it appending into a dead handle.
      unless handle.owner?, do: Process.link(handle.writer)

      {:ok, handle}
    end
  end

  @impl GenServer
  def terminate(_reason, state) do
    # proc_lib reports the pending mailbox separately from GenServer status.
    Process.flag(:sensitive, true)
    FileStore.close(state.handle)
  catch
    :exit, _ -> :ok
  end

  @impl GenServer
  def format_status(status) do
    Map.new(status, fn
      {:state, state} ->
        {:state,
         %{
           status: status_reason(state.status),
           write_deadline: state.write_deadline,
           open_group_count: map_size(state.open)
         }}

      {:reason, reason} ->
        {:reason, status_reason(reason)}

      {:message, message} ->
        {:message, Redact.shape(message)}

      {:log, _events} ->
        {:log, []}

      other ->
        other
    end)
  end

  defp status_reason({:journal_writer_down, reason}),
    do: {:journal_writer_down, reason_tag(reason)}

  defp status_reason({:writer_stalled, ms}) when is_integer(ms), do: {:writer_stalled, ms}
  defp status_reason({:damaged, offset}) when is_integer(offset), do: {:damaged, offset}
  defp status_reason(reason), do: reason_tag(reason)

  defp reason_tag(reason) do
    case Redact.collapse(reason) do
      {tag, _detail} -> tag
      tag -> tag
    end
  end

  @doc """
  Write the intent and its context snapshot, durable before any review or
  order call. Returns the new group's id. Only the claimant may open a group
  (`{:error, :unclaimed}` or `{:error, {:not_claimant, nil}}`, see "Claim").

  `opts[:mode]` (`:dry_run` or `:armed`) is stored on the intent record and
  shown by replay; it is omitted when not given. `opts[:timeout]` bounds the
  call (default `:infinity`, see "Writes and recovery").
  """
  @spec open_group(Intent.t(), Context.t(), server(), keyword()) ::
          {:ok, group_id()} | {:error, term()}
  def open_group(%Intent{} = intent, %Context{} = context, server \\ __MODULE__, opts \\ []) do
    {timeout, opts} = Keyword.pop(opts, :timeout, :infinity)

    case Keyword.get(opts, :mode) do
      mode when mode in [nil, :dry_run, :armed] ->
        GenServer.call(server, {:append_group, intent, context, [], opts}, timeout)

      mode ->
        {:error, {:invalid_mode, mode}}
    end
  end

  @doc """
  Add one record to an open group (see `t:entry/0`). Only the claimant may
  add any record (`{:error, :unclaimed}` or `{:error, {:not_claimant, id}}`,
  see "Claim"):

    * `{:verdict, phase, result}`: a DENY finishes the group;
    * `{:review, response}`;
    * `{:approval, :approved | :declined, by}`: a human's answer to an ASK; a
      decline finishes the group as DENY;
    * `{:placing}`: written immediately before the order call; refused unless
      the group was reviewed and allowed or approved (`{:not_reviewed, id}`),
      and no other group placed this intent without failing
      (`{:duplicate_intent, other}`).
      The journal records the order's notional and counts it from here, and
      refuses with `{:unpriced_order, reason}` when a non-cancel intent cannot
      be priced;
    * `{:order, :placed | :pending_approval | :failed | :unknown, response}`:
      finishes the group; refused with `{:not_placing, id}` before
      `{:placing}`. `:failed` stops the order counting and frees the intent
      for a retry; `:pending_approval` (a proposal the owner has yet to
      approve at the broker) keeps both, like `:placed`;
    * `{:close, reason}`: finishes the group, as DENY before `{:placing}` and
      as an unknown outcome (still counted) after it.

  Only an order response or a close may follow `{:placing}`
  (`{:already_placing, id}` otherwise).

  `timeout` bounds the call (default `:infinity`, see "Writes and recovery").
  """
  @spec append_to_group(group_id(), entry(), server(), timeout()) :: :ok | {:error, term()}
  def append_to_group(group_id, entry, server \\ __MODULE__, timeout \\ :infinity)
      when is_binary(group_id),
      do: GenServer.call(server, {:append_to_group, group_id, entry}, timeout)

  @doc "Record a refreshed approval context, only from the claimant, before placing."
  @spec record_context(group_id(), Context.t(), server()) :: :ok | {:error, term()}
  def record_context(group_id, context, server \\ __MODULE__),
    do: append_to_group(group_id, {:context, context}, server)

  @doc """
  Write a whole group (intent, context, then `entries` in order) as one
  contiguous run of records, with the same rules as `append_to_group/2`.
  Returns the group's id. `timeout` bounds the call (default `:infinity`,
  see "Writes and recovery").
  """
  @spec append_group(group(), server(), timeout()) :: {:ok, group_id()} | {:error, term()}
  def append_group(group, server \\ __MODULE__, timeout \\ :infinity)

  def append_group(
        %{intent: %Intent{} = intent, context: %Context{} = context, entries: entries},
        server,
        timeout
      )
      when is_list(entries),
      do: GenServer.call(server, {:append_group, intent, context, entries, []}, timeout)

  def append_group(other, _server, _timeout), do: {:error, {:invalid_group, other}}

  @doc "Record a fill with the realized P&L the broker reported for it."
  @spec append_fill(fill(), server()) :: :ok | {:error, term()}
  def append_fill(fill, server \\ __MODULE__), do: GenServer.call(server, {:append_fill, fill})

  @doc "Persist the first boundary observation for an account/day; never replace it."
  @spec record_day_baseline(map(), server()) :: :ok | {:error, term()}
  def record_day_baseline(fields, server \\ __MODULE__),
    do: GenServer.call(server, {:day_baseline, fields}, :infinity)

  @doc "Read the durable boundary value for this exact account and New York day."
  @spec day_baseline(String.t(), DateTime.t(), server()) ::
          {:ok, Decimal.t() | nil} | {:error, term()}
  def day_baseline(account, %DateTime{} = day, server \\ __MODULE__) do
    with :ok <- healthy(server) do
      key = {:day_baseline, account, Index.to_us(day)}
      select(fn -> {:ok, baseline_value(server, key)} end)
    end
  end

  @doc """
  Claim the journal for the calling process, the only one allowed to write
  group records (see "Claim"). Only a `Raxol.Broker.Executor` process may
  claim (proc_lib initial call `{Raxol.Broker.Executor, :init, 1}`); any
  other caller gets `{:error, :not_an_executor}`. Released when the claimant
  exits; the claimant may claim again. Returns `{:error, {:journal_claimed,
  pid}}` while another live process holds the claim.
  """
  @spec claim(server()) :: :ok | {:error, term()}
  def claim(server \\ __MODULE__), do: claim(server, nil)

  @doc "Claim the journal with the executor’s configured account and policy."
  @spec claim(server(), map() | nil) :: :ok | {:error, term()}
  def claim(server, binding), do: GenServer.call(server, {:claim, binding})

  @doc "USD notional of counted orders at or after `since` (both sides)."
  @spec today_notional(DateTime.t(), server()) :: {:ok, Decimal.t()} | {:error, term()}
  def today_notional(%DateTime{} = since, server \\ __MODULE__) do
    with :ok <- healthy(server),
         do: select(fn -> {:ok, Index.sum(server, :order, Index.to_us(since))} end)
  end

  @doc "Counted orders in the 60 seconds ending at `now` (exclusive start, inclusive end)."
  @spec orders_last_minute(DateTime.t(), server()) :: {:ok, non_neg_integer()} | {:error, term()}
  def orders_last_minute(%DateTime{} = now, server \\ __MODULE__) do
    with :ok <- healthy(server),
         do: select(fn -> {:ok, Index.orders_last_minute(server, Index.to_us(now))} end)
  end

  @doc "Realized P&L of fills at or after `since`."
  @spec realized_pnl_today(DateTime.t(), server()) :: {:ok, Decimal.t()} | {:error, term()}
  def realized_pnl_today(%DateTime{} = since, server \\ __MODULE__) do
    with :ok <- healthy(server),
         do: select(fn -> {:ok, Index.sum(server, :fill, Index.to_us(since))} end)
  end

  @doc """
  The id of a group for `intent_id` that reached `placing` with an outcome
  other than `:failed`, or nil when none did.
  """
  @spec placing_for_intent(String.t(), server()) :: {:ok, group_id() | nil} | {:error, term()}
  def placing_for_intent(intent_id, server \\ __MODULE__) when is_binary(intent_id) do
    with :ok <- healthy(server),
         do: select(fn -> {:ok, Index.intent_placing(server, intent_id)} end)
  end

  @doc false
  @spec bind_proposal(String.t(), String.t(), server()) :: :ok | {:error, term()}
  def bind_proposal(id, fingerprint, server),
    do: GenServer.call(server, {:bind_proposal, id, fingerprint}, :infinity)

  @doc false
  @spec ordinary_intent(String.t(), server()) :: :ok | {:error, term()}
  def ordinary_intent(id, server) do
    with :ok <- healthy(server),
         {:ok, nil} <- select(fn -> {:ok, Index.proposal_binding(server, id)} end) do
      :ok
    else
      {:ok, _bound} -> {:error, :proposal_entry_required}
      {:error, _reason} = error -> error
    end
  end

  @doc "The recorded terminal resolution of a host-bound agent proposal, if known."
  @spec proposal_resolution(group_id(), server()) :: {:ok, String.t() | nil} | {:error, term()}
  def proposal_resolution(group_id, server) do
    with :ok <- healthy(server),
         do: select(fn -> {:ok, Index.proposal_resolution(server, group_id)} end)
  end

  @doc "Ids of the groups still open (no terminal record), oldest first."
  @spec open_groups(server()) :: {:ok, [group_id()]} | {:error, term()}
  def open_groups(server \\ __MODULE__), do: GenServer.call(server, :open_groups)

  @doc """
  What start-up recovery found: `:ok`, `{:damaged, offset}`, or `{:error,
  reason}` when recovery or indexing failed.
  """
  @spec status(server()) :: status()
  def status(server \\ __MODULE__) do
    case Index.status(server) do
      {:ok, status} -> status
      :error -> {:error, :journal_not_ready}
    end
  rescue
    ArgumentError -> {:error, :journal_not_running}
  end

  @doc """
  Walk the chain on disk now: `:ok`, `{:broken, offset}`, or `{:error,
  reason}` when the chain cannot be checked at all (e.g. `:unchained`, the
  chain flag gone from `meta.json`). Anything but `:ok` also marks the journal
  damaged, so later appends and queries are refused.

  The walk reads the whole journal inside this process with no timeout, and
  every append waits behind it.
  """
  @spec verify(server()) :: :ok | {:broken, pos_integer()} | {:error, term()}
  def verify(server \\ __MODULE__), do: GenServer.call(server, :verify, :infinity)

  # -- Events -------------------------------------------------------------------

  defp event(type, fields, server) when type in @event_types do
    with {:ok, json} <- Jason.encode(Codec.term(fields)) do
      GenServer.call(server, {:event, type, json}, :infinity)
    end
  end

  @doc "Record that strategy `strategy_id` emitted `intent` (see \"Events\")."
  @spec emit(Intent.t(), String.t(), server()) :: :ok | {:error, term()}
  def emit(%Intent{} = intent, strategy_id, server \\ __MODULE__) when is_binary(strategy_id) do
    fields = %{"strategy_id" => strategy_id, "intent" => Codec.encode_intent(intent)}
    event("emit", fields, server)
  end

  @doc "Record that the emitted intent `intent_id` reached the executor, and how it ended."
  @spec dispatched(String.t(), String.t(), server()) :: :ok | {:error, term()}
  def dispatched(intent_id, outcome, server \\ __MODULE__)
      when is_binary(intent_id) and is_binary(outcome),
      do: event("dispatch", %{"intent_id" => intent_id, "outcome" => outcome}, server)

  @doc "Intents `strategy_id` emitted that no `dispatch` record names yet, oldest first."
  @spec pending_intents(String.t(), server()) :: {:ok, [Intent.t()]} | {:error, term()}
  def pending_intents(strategy_id, server \\ __MODULE__) when is_binary(strategy_id) do
    with {:ok, emissions} <- pending_emissions(strategy_id, server) do
      {:ok, Enum.map(emissions, & &1.intent)}
    end
  end

  @doc "Pending intents with their journal emit timestamp, oldest first. Invalid timestamps are preserved for fail-closed expiry."
  @spec pending_emissions(String.t(), server()) ::
          {:ok, [%{intent: Intent.t(), at: term()}]} | {:error, term()}
  def pending_emissions(strategy_id, server \\ __MODULE__) when is_binary(strategy_id) do
    with :ok <- healthy(server),
         {:ok, emitted} <-
           select(fn -> {:ok, Index.pending_emissions(server, strategy_id)} end) do
      decode_all(emitted, &decode_emission/1)
    end
  end

  @doc "Record a strategy as added: `spec` holds a string `\"id\"`."
  @spec put_strategy(map(), server()) :: :ok | {:error, term()}
  def put_strategy(%{"id" => id} = spec, server \\ __MODULE__) when is_binary(id),
    do: event("strategy", %{"action" => "add", "strategy_id" => id, "spec" => spec}, server)

  @doc "Record the strategy `id` as stopped."
  @spec drop_strategy(String.t(), server()) :: :ok | {:error, term()}
  def drop_strategy(id, server \\ __MODULE__) when is_binary(id),
    do: event("strategy", %{"action" => "stop", "strategy_id" => id}, server)

  @doc "Specs of the strategies added and not stopped, in the order they were added."
  @spec strategies(server()) :: {:ok, [map()]} | {:error, term()}
  def strategies(server \\ __MODULE__) do
    with :ok <- healthy(server) do
      select(fn -> {:ok, Index.strategies(server)} end)
    end
  end

  defp decode_emission({intent, at}) do
    with {:ok, intent} <- Codec.decode_intent(intent), do: {:ok, %{intent: intent, at: at}}
  end

  defp decode_all(items, decode) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case decode.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  @doc """
  Record the broker as armed, with `fields` (who, what was checked). Only
  `Raxol.Broker.Mode.arm/1` calls this, after its checks; see "Events".
  """
  @spec record_armed(map(), server()) :: :ok | {:error, term()}
  def record_armed(fields, server \\ __MODULE__) when is_map(fields),
    do: record_armed(fields, server, :any)

  @doc "Arm only if no mode change or halt occurred during the checks."
  @spec record_armed(map(), server(), reference() | :any) :: :ok | {:error, term()}
  def record_armed(fields, server, generation) when is_map(fields),
    do:
      with(
        {:ok, json} <- Jason.encode(Codec.term(fields)),
        do: GenServer.call(server, {:arm, json, generation}, :infinity)
      )

  @doc "The journal-local generation invalidated by every mode record or restart."
  @spec arm_generation(server()) :: {:ok, reference()} | {:error, term()}
  def arm_generation(server \\ __MODULE__) do
    with :ok <- healthy(server) do
      select(fn -> generation_result(:ets.lookup(server, :arm_generation)) end)
    end
  end

  defp generation_result([{:arm_generation, generation}]), do: {:ok, generation}
  defp generation_result([]), do: {:error, :journal_not_ready}

  @doc "Record the broker as disarmed, with `fields` (who, why). Open to any caller."
  @spec record_disarmed(map(), server()) :: :ok | {:error, term()}
  def record_disarmed(fields, server \\ __MODULE__) when is_map(fields),
    do: event("mode", Map.put(fields, "mode", "disarmed"), server)

  @doc """
  Record a halt (see `Raxol.Broker.Halt`): `fields` hold its `\"reason\"`. A
  reason that ends a pause is refused (`{:error, {:resume_reason, reason}}`):
  only `record_resume/2` writes those.
  """
  @spec record_halt(map(), server()) :: :ok | {:error, term()}
  def record_halt(%{"reason" => reason} = fields, server \\ __MODULE__) when is_binary(reason) do
    if Map.has_key?(@resumes, reason),
      do: {:error, {:resume_reason, reason}},
      else: event("halt", fields, server)
  end

  @doc """
  Record the end of a pause (`#{inspect(Map.keys(@resumes))}`). Only
  `Raxol.Broker.Heartbeat` calls this: `Raxol.Broker.Executor.StructureTest`
  fails if any other module references it.
  """
  @spec record_resume(map(), server()) :: :ok | {:error, term()}
  def record_resume(%{"reason" => reason} = fields, server \\ __MODULE__)
      when is_map_key(@resumes, reason),
      do: event("halt", fields, server)

  @doc """
  The latest mode record: `{:ok, :armed | :disarmed, record}`, or
  `{:ok, :disarmed, nil}` when there is none.
  """
  @spec mode(server()) :: {:ok, :armed | :disarmed, map() | nil} | {:error, term()}
  def mode(server \\ __MODULE__) do
    with :ok <- healthy(server) do
      select(fn -> mode_record(:ets.lookup(server, :mode)) end)
    end
  end

  defp mode_record([{:mode, %{"mode" => "armed"} = record}]), do: {:ok, :armed, record}
  defp mode_record([{:mode, record}]), do: {:ok, :disarmed, record}
  defp mode_record([]), do: {:ok, :disarmed, nil}

  @doc "Whether a cross-process halt marker exists; unreadable state blocks arming."
  @spec halt_pending?(server()) :: boolean()
  def halt_pending?(server \\ __MODULE__) do
    case select(fn -> :ets.lookup(server, :halt_request_path) end) do
      [{:halt_request_path, path}] ->
        Raxol.Broker.HaltRequest.pending?(path) or not is_nil(halt_incomplete(server))

      _unreadable ->
        true
    end
  end

  @doc "The durable, incomplete kill attempt, when one exists."
  @spec halt_incomplete(server()) :: String.t() | nil
  def halt_incomplete(server) do
    case select(fn -> :ets.lookup(server, :halt_incomplete) end) do
      [{:halt_incomplete, id}] -> id
      _ -> nil
    end
  end

  @doc "Whether the journal is claimed by this executor."
  @spec claimed_by?(server(), pid()) :: boolean()
  def claimed_by?(server, pid) do
    select(fn -> :ets.lookup(server, :executor_pid) end) == [{:executor_pid, pid}]
  end

  @doc "Whether cleanup for this provider object already succeeded durably."
  @spec cleanup_confirmed?(server(), String.t(), atom(), String.t()) :: boolean()
  def cleanup_confirmed?(server, account, kind, id) do
    key = {:confirmed_cleanup, account, Atom.to_string(kind), id}
    select(fn -> :ets.member(server, key) end) == true
  end

  @doc """
  The reasons strategy runners are paused for now, sorted: a `halt` record
  pauses (`#{inspect(Map.keys(@pauses))}`), an `armed` record ends the
  drawdown pause. A runner reads them when it starts, so a runner restarted
  or added during a pause starts paused.
  """
  @spec pauses(server()) :: {:ok, [atom()]} | {:error, term()}
  def pauses(server \\ __MODULE__) do
    with :ok <- healthy(server) do
      select(fn ->
        {:ok, server |> :ets.match({{:pause, :"$1"}, :_}) |> Enum.map(&hd/1) |> Enum.sort()}
      end)
    end
  end

  @doc """
  The last `count` finished decision groups, newest first: `%{"group_id",
  "at", "intent", "outcome"}` with the intent and outcome as one-line text.
  At most 20 are kept.
  """
  @spec recent(server(), pos_integer()) :: {:ok, [map()]} | {:error, term()}
  def recent(server \\ __MODULE__, count \\ 10) do
    with :ok <- healthy(server) do
      select(fn ->
        decisions =
          server
          |> :ets.match_object({{:decision, :_}, :_})
          |> Enum.sort_by(&elem(&1, 0), :desc)
          |> Enum.take(count)
          |> Enum.map(&elem(&1, 1))

        {:ok, decisions}
      end)
    end
  end

  @doc """
  Counted groups whose outcome is still open: an order journaled `:unknown`
  (or closed `crash_outcome_unknown`) and a `:pending_approval` proposal.
  Each is `%{"group_id", "intent_id", "status", "at", "approval_id",
  "approval_required"}`, oldest first; `"at"` is the `placing` time,
  `"approval_id"` is read from the order response when it carries one, and
  `"approval_required"` says the review asked for the owner's approval (the
  order Robinhood makes from an approved proposal carries the approval id,
  not the `ref_id` sent).
  """
  @spec unresolved(server()) :: {:ok, [map()]} | {:error, term()}
  def unresolved(server \\ __MODULE__) do
    with :ok <- healthy(server) do
      select(fn ->
        entries =
          server
          |> :ets.match_object({{:unresolved, :_}, :_})
          |> Enum.map(&elem(&1, 1))
          |> Enum.sort_by(& &1["at"])

        {:ok, entries}
      end)
    end
  end

  @doc """
  Record how an unresolved group turned out: `"placed"` or `"approved"` (an
  order exists and keeps counting), or `"absent"`, `"declined"` or
  `"expired"` (none does: the group stops counting and its intent id is
  free again for ordinary orders). Agent proposals retain their identity
  after a customer decline or expiry. `detail` is journaled with it.
  Only the journal's claimant
  (the executor) may write one: `{:error, {:not_claimant, group_id}}` for
  any other caller, `{:error, :unclaimed}` when nothing holds the claim.
  """
  @spec resolve(group_id(), String.t(), map(), server()) :: :ok | {:error, term()}
  def resolve(group_id, resolution, detail, server \\ __MODULE__)
      when resolution in ~w(placed approved absent declined expired) and is_map(detail) do
    fields = %{"group_id" => group_id, "resolution" => resolution, "detail" => detail}
    GenServer.call(server, {:resolve, Codec.term(fields)}, :infinity)
  end

  @doc "Replace the claimant's session, carrying an arm only across a proven refresh."
  @spec replace_session(map(), map(), boolean(), server()) :: :ok | {:error, term()}
  def replace_session(previous, next, continuous?, server) do
    GenServer.call(server, {:replace_session, previous, next, continuous?}, :infinity)
  end

  @doc "Persist ambiguous proposal identity without resolving or freeing the group."
  @spec record_approval_ambiguity(group_id(), server()) :: :ok | {:error, term()}
  def record_approval_ambiguity(group_id, server) do
    GenServer.call(server, {:approval_ambiguity, group_id}, :infinity)
  end

  defp baseline_value(table, key) do
    case :ets.lookup(table, key) do
      [{_key, value}] -> value
      [] -> nil
    end
  end

  # -- Server -------------------------------------------------------------------

  @impl GenServer
  def handle_call(:verify, _from, state) do
    case FileStore.verify(state.handle) do
      :ok ->
        {:reply, :ok, state}

      {:broken, offset} ->
        {:reply, {:broken, offset}, set_status(state, {:damaged, offset})}

      {:error, reason} ->
        {:reply, {:error, reason}, set_status(state, {:error, {:unverifiable, reason}})}
    end
  end

  def handle_call({:claim, binding}, {pid, _tag}, state) do
    cond do
      not executor?(pid) ->
        {:reply, {:error, :not_an_executor}, state}

      match?({^pid, _ref}, state.claimant) ->
        :ets.insert(state.table, {:executor_authorization, binding})
        {:reply, :ok, state}

      claimed_by_other?(state.claimant) ->
        {:reply, {:error, {:journal_claimed, elem(state.claimant, 0)}}, state}

      true ->
        :ets.insert(state.table, [{:executor_authorization, binding}, {:executor_pid, pid}])
        {:reply, :ok, take_claim(state, pid)}
    end
  end

  def handle_call(_request, _from, %{status: status} = state) when status != :ok,
    do: {:reply, {:error, refusal(status)}, state}

  def handle_call({:replace_session, previous, next, continuous?}, {caller, _}, state) do
    with :ok <- claimant(state, caller, nil),
         ^previous <- executor_authorization(state.table) do
      replace_session_binding(state, previous, next, continuous?)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
      _ -> {:reply, {:error, :executor_configuration_mismatch}, state}
    end
  end

  def handle_call({:approval_ambiguity, id}, {caller, _}, state) do
    with :ok <- claimant(state, caller, id),
         [{{:unresolved, ^id}, %{"status" => "pending_approval"} = entry}] <-
           :ets.lookup(state.table, {:unresolved, id}) do
      persist_approval_ambiguity(state, id, entry)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
      _ -> {:reply, {:error, :unknown_approval}, state}
    end
  end

  def handle_call(:open_groups, _from, state) do
    ids = state.open |> Enum.sort_by(fn {_id, group} -> group.seq end) |> Enum.map(&elem(&1, 0))
    {:reply, {:ok, ids}, state}
  end

  def handle_call({:day_baseline, fields}, _from, state) do
    with {:ok, {fields, at}} <- Raxol.Broker.Plain.normalize({fields, state.clock.()}),
         {:ok, record} <- Codec.encode_day_baseline(fields, at),
         key = {:day_baseline, fields.account, Index.to_us(fields.day_start)},
         [] <- :ets.lookup(state.table, key),
         {:ok, _offsets} <- write(state, [record]) do
      :ets.insert(state.table, {key, fields.value})
      {:reply, :ok, state}
    else
      [_existing] -> {:reply, {:error, :day_baseline_exists}, state}
      {:error, {:not_plain, _path}} -> refuse(state, :invalid_day_baseline)
      {:error, reason} -> refuse(state, reason)
    end
  end

  def handle_call({:append_group, intent, context, entries, opts}, {caller, _tag}, state) do
    with :ok <- claimant(state, caller, nil),
         {:ok, id, group, records} <- build_group(state, intent, context, entries, opts),
         {:ok, _offsets} <- write(state, records) do
      {:reply, {:ok, id}, settle(state, id, group, records)}
    else
      {:error, reason} -> refuse(state, reason)
    end
  end

  def handle_call({:append_to_group, id, entry}, {caller, _tag}, state) do
    with :ok <- claimant(state, caller, id),
         {:ok, group} <- fetch_open(state, id),
         {:ok, records, group} <- apply_entries([entry], id, group, state),
         {:ok, _offsets} <- write(state, records) do
      {:reply, :ok, settle(state, id, group, records)}
    else
      {:error, reason} -> refuse(state, reason)
    end
  end

  def handle_call({:append_fill, fill}, _from, state) do
    with {:ok, fields} <- Codec.encode_fill(fill),
         at = state.clock.(),
         record = %{"kind" => "broker", "type" => "fill", "at" => iso(at), "fill" => fields},
         {:ok, [offset]} <- write(state, [record]) do
      Index.put_fill(state.table, Index.to_us(at), offset, fill.realized_pnl)
      {:reply, :ok, state}
    else
      {:error, reason} -> refuse(state, reason)
    end
  end

  def handle_call({:arm, json, expected}, _from, state) do
    [{:arm_generation, current}] = :ets.lookup(state.table, :arm_generation)

    cond do
      halt_pending?(state.table) ->
        {:reply, {:error, :halt_requested}, state}

      expected != :any and expected != current ->
        {:reply, {:error, :mode_changed}, state}

      true ->
        append_arm(state, json, expected)
    end
  end

  # Decode the caller payload here so only JSON data reaches the Writer.
  def handle_call({:event, type, json}, _from, state)
      when type in @event_types and is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"mode" => "armed"}} when type == "mode" ->
        {:reply, {:error, :invalid_event_fields}, state}

      {:ok, fields} when is_map(fields) ->
        append_event_record(state, type, fields)

      _invalid ->
        {:reply, {:error, :invalid_event_fields}, state}
    end
  end

  def handle_call({:event, _type, _fields}, _from, state),
    do: {:reply, {:error, :invalid_event}, state}

  def handle_call({:bind_proposal, id, fingerprint}, {caller, _tag}, state)
      when is_binary(id) and is_binary(fingerprint) do
    case claimant(state, caller, id) do
      :ok -> bind_proposal_record(state, id, fingerprint)
      {:error, reason} -> refuse(state, reason)
    end
  end

  # A resolution can release the cap and free an intent id, so it is a
  # claimant's write, like a group record.
  def handle_call({:resolve, %{"group_id" => id} = fields}, {caller, _tag}, state) do
    record =
      Map.merge(fields, %{"kind" => "broker", "type" => "resolve", "at" => iso(state.clock.())})

    with :ok <- claimant(state, caller, id),
         {:ok, _offsets} <- write(state, [record]) do
      Index.event(state.table, record)
      {:reply, :ok, state}
    else
      {:error, reason} -> refuse(state, reason)
    end
  end

  defp bind_proposal_record(state, id, fingerprint) do
    owned? =
      Index.ordinary_owner?(state.table, id) or not is_nil(Index.intent_placing(state.table, id))

    case {Index.proposal_binding(state.table, id), owned?} do
      {^fingerprint, _} ->
        {:reply, :ok, state}

      {nil, false} ->
        append_event_record(state, "proposal_binding", %{
          "intent_id" => id,
          "fingerprint" => fingerprint
        })

      {nil, _} ->
        {:reply, {:error, :proposal_identity_conflict}, state}

      _ ->
        {:reply, {:error, :proposal_terms_conflict}, state}
    end
  end

  defp persist_approval_ambiguity(state, _id, %{
         "reconcile_issue" => "ambiguous_approval_identity"
       }),
       do: {:reply, :ok, state}

  defp persist_approval_ambiguity(state, id, _entry) do
    record = %{
      "kind" => "broker",
      "type" => "reconcile_issue",
      "at" => iso(state.clock.()),
      "group_id" => id,
      "reason" => "ambiguous_approval_identity"
    }

    case write(state, [record]) do
      {:ok, _offsets} ->
        Index.event(state.table, record)
        {:reply, :ok, state}

      {:error, reason} ->
        refuse(state, reason)
    end
  end

  defp replace_session_binding(state, previous, next, continuous?) do
    generation = placement_generation(state.table, previous)
    result = session_transition(state, next, continuous?, generation)

    case result do
      {:reply, :ok, _state} -> :ets.insert(state.table, {:executor_authorization, next})
      _failure -> :ok
    end

    result
  end

  defp session_transition(state, next, continuous?, generation) do
    case {continuous?, generation, mode(state.table)} do
      {true, generation, {:ok, :armed, record}} when is_reference(generation) ->
        fields = Map.merge(record, next) |> Map.put("session_transition", "refresh")
        append_event_record(state, "mode", fields)

      {_, _, {:ok, :armed, _record}} ->
        append_event_record(state, "mode", %{
          "mode" => "disarmed",
          "reason" => "credential_changed",
          "by" => "executor"
        })

      _ ->
        {:reply, :ok, state}
    end
  end

  defp append_event_record(state, type, fields) do
    record =
      fields
      |> Map.delete("group_id")
      |> Map.merge(%{"kind" => "broker", "type" => type, "at" => iso(state.clock.())})

    case write(state, [record]) do
      {:ok, _offsets} ->
        Index.event(state.table, record)
        {:reply, :ok, state}

      {:error, reason} ->
        refuse(state, reason)
    end
  end

  @impl GenServer
  def handle_info({:EXIT, writer, reason}, %{handle: %{writer: writer}} = state),
    do: {:stop, {:journal_writer_down, reason_tag(reason)}, state}

  def handle_info({:DOWN, ref, :process, pid, _reason}, %{claimant: {pid, ref}} = state) do
    :ets.delete(state.table, :executor_authorization)
    :ets.delete(state.table, :executor_pid)
    {:noreply, %{state | claimant: nil}}
  end

  # Only the message's tag is logged: a message from any process may hold a
  # credential, or a struct whose Inspect implementation must not run here.
  def handle_info(message, state) do
    Logger.warning(
      "#{inspect(__MODULE__, structs: false)} ignored an unexpected message: " <>
        Redact.shape(message)
    )

    {:noreply, state}
  end

  # The journal takes no casts. Overriding the `use GenServer` default keeps
  # it from raising, which would make the crash report inspect the cast term
  # with structs on inside this process.
  @impl GenServer
  def handle_cast(_message, state) do
    Logger.warning("#{inspect(__MODULE__, structs: false)} ignored an unexpected cast")
    {:noreply, state}
  end

  # The claim goes only to a process started as `Raxol.Broker.Executor`
  # (proc_lib records its initial call). Reading another process's dictionary
  # is how the BEAM exposes that; a dead caller has none and is refused.
  defp executor?(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} ->
        List.keyfind(dictionary, :"$initial_call", 0) ==
          {:"$initial_call", {Raxol.Broker.Executor, :init, 1}}

      nil ->
        false
    end
  end

  defp claimed_by_other?(nil), do: false
  defp claimed_by_other?({other, _ref}), do: Process.alive?(other)

  defp append_arm(state, json, expected) do
    with {:ok, fields} when is_map(fields) <- Jason.decode(json),
         :ok <- check_arm_binding(fields, executor_authorization(state.table), expected) do
      fields =
        Map.merge(fields, %{"mode" => "armed", "journal_digest" => digest(directory(state.table))})

      append_event_record(state, "mode", fields)
    else
      {:error, %Jason.DecodeError{}} -> {:reply, {:error, :invalid_event_fields}, state}
      {:ok, _} -> {:reply, {:error, :invalid_event_fields}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp check_arm_binding(_fields, nil, _expected), do: :ok
  defp check_arm_binding(_fields, _binding, :any), do: {:error, :arm_confirmation_required}

  defp check_arm_binding(fields, binding, _expected) do
    if Map.take(fields, Map.keys(binding)) == binding,
      do: :ok,
      else: {:error, :executor_configuration_mismatch}
  end

  # A dead claimant's :DOWN may still be queued; drop it with the old monitor.
  defp take_claim(%{claimant: {_other, ref}} = state, pid) do
    Process.demonitor(ref, [:flush])
    take_claim(%{state | claimant: nil}, pid)
  end

  defp take_claim(state, pid), do: %{state | claimant: {pid, Process.monitor(pid)}}

  # Every group record comes from the claimant: with no claim held nothing
  # may write a group, and with one held only its holder may. A claimant
  # that died before its :DOWN arrived still holds the claim here, so every
  # other caller stays refused until the claim is released.
  defp claimant(%{claimant: nil}, _caller, _id), do: {:error, :unclaimed}
  defp claimant(%{claimant: {caller, _ref}}, caller, _id), do: :ok
  defp claimant(_state, _caller, id), do: {:error, {:not_claimant, id}}

  # A new group's id, open state and records (intent, context, then
  # `entries`), built only after the claimant check and only from the
  # normalized intent and context.
  defp build_group(state, intent, context, entries, opts) do
    with {:ok, intent, context} <- Policy.normalize(intent, context) do
      id = Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
      group = new_group(intent, context, System.unique_integer([:monotonic]))
      group = Map.put(group, :authorization, Keyword.get(opts, :authorization))
      head = group_head(state, id, intent, context, Keyword.get(opts, :mode))

      with {:ok, records, group} <- apply_entries(entries, id, group, state),
           do: {:ok, id, group, head ++ records}
    end
  end

  defp group_head(state, id, intent, context, mode) do
    intent_fields = %{"intent" => Codec.encode_intent(intent)}

    intent_fields =
      if mode, do: Map.put(intent_fields, "mode", mode_name(mode)), else: intent_fields

    [
      record(state, "intent", id, intent_fields),
      record(state, "context", id, %{"context" => Codec.encode_context(context)})
    ]
  end

  defp mode_name(:dry_run), do: "dry_run"
  defp mode_name(:armed), do: "armed"

  defp new_group(intent, context, seq) do
    %{
      intent: intent,
      context: context,
      placing: nil,
      finished?: false,
      seq: seq,
      reviewed?: false,
      approval_required?: false,
      post_action: nil,
      approved?: false
    }
  end

  # Validate entries in order against the group's state and build their
  # records. The group state carries what the rules need: the group's own
  # intent and context (to price `placing`), whether it was reviewed, its
  # latest post-review action and whether an ASK was approved (to gate
  # `placing`), its `placing` record (an order response needs one; nothing but
  # an order response or a close may follow it) and whether a terminal record
  # has been written.
  defp apply_entries(entries, id, group, state) do
    Enum.reduce_while(entries, {:ok, [], group}, fn
      _entry, {:ok, _records, %{finished?: true}} ->
        {:halt, {:error, {:group_finished, id}}}

      entry, {:ok, records, group} ->
        case entry_record(entry, id, group, state) do
          {:ok, record, group} -> {:cont, {:ok, [record | records], group}}
          {:error, _} = error -> {:halt, error}
        end
    end)
    |> case do
      {:ok, records, group} -> {:ok, Enum.reverse(records), group}
      error -> error
    end
  end

  defp entry_record(entry, id, %{placing: %{}}, _state)
       when is_tuple(entry) and tuple_size(entry) > 0 and elem(entry, 0) in @before_placing,
       do: {:error, {:already_placing, id}}

  defp entry_record({:context, context}, id, group, state) do
    with {:ok, context} <- Context.normalize(context) do
      record = record(state, "context", id, %{"context" => Codec.encode_context(context)})
      {:ok, record, %{group | context: context, post_action: nil, approved?: false}}
    end
  end

  defp entry_record({:verdict, phase, result}, id, group, state) when phase in @phases do
    with {:ok, encoded} <- Codec.encode_result(result) do
      fields = %{
        "phase" => Atom.to_string(phase),
        "result" => encoded,
        "rule_ids" => Enum.map(Policy.rule_ids(), &Atom.to_string/1)
      }

      group = finish_if(group, encoded["action"] == "deny")
      group = if phase == :post_review, do: %{group | post_action: encoded["action"]}, else: group
      {:ok, record(state, "verdict", id, fields), group}
    end
  end

  defp entry_record({:review, response}, id, group, state) when is_map(response) do
    record = record(state, "review", id, %{"response" => Codec.term(response)})
    approval? = Review.customer_approval_required?(response)
    {:ok, record, %{group | reviewed?: true, approval_required?: approval?}}
  end

  defp entry_record({:approval, decision, by}, id, group, state)
       when decision in @decisions and is_binary(by) and by != "" do
    fields = %{"decision" => Atom.to_string(decision), "by" => by}
    group = %{group | approved?: group.approved? or decision == :approved}
    {:ok, record(state, "approval", id, fields), finish_if(group, decision == :declined)}
  end

  defp entry_record({:placing}, id, group, state),
    do: placing_record(id, group, state, false, nil)

  defp entry_record({:proposal_placing, deadline}, id, group, state),
    do: placing_record(id, group, state, true, deadline)

  defp entry_record({:order, status, response}, id, group, state)
       when status in @order_statuses and is_map(response) do
    if group.placing do
      fields = %{"status" => Atom.to_string(status), "response" => Codec.term(response)}
      {:ok, record(state, "order", id, fields), finish_if(group, true)}
    else
      {:error, {:not_placing, id}}
    end
  end

  defp entry_record({:close, reason}, id, group, state)
       when is_atom(reason) and not is_nil(reason) do
    outcome = if group.placing, do: "unknown", else: "deny"
    fields = %{"reason" => Atom.to_string(reason), "outcome" => outcome}
    {:ok, record(state, "close", id, fields), finish_if(group, true)}
  end

  defp entry_record(entry, _id, _group, _state), do: {:error, {:invalid_entry, entry}}

  defp placing_record(id, group, state, proposal?, deadline) do
    with :ok <- placing_allowed(id, group, state),
         :ok <- proposal_placing_allowed(group, state.table, proposal?, deadline),
         {:ok, notional} <- placing_notional(group.intent, group.context),
         record = record(state, "placing", id, %{"notional" => notional}),
         {:ok, binding} <- authorize_placing(group, state.table) do
      record = Map.merge(record, binding)
      record = if proposal?, do: Map.put(record, "proposal_only", true), else: record
      {:ok, record, %{group | placing: record}}
    end
  end

  defp proposal_placing_allowed(group, table, proposal?, deadline) do
    bound? = is_binary(Index.proposal_binding(table, group.intent.id))

    cond do
      proposal? != bound? ->
        {:error, :proposal_entry_required}

      proposal? and not group.approval_required? ->
        {:error, :customer_approval_unconfirmed}

      is_integer(deadline) and System.monotonic_time(:millisecond) >= deadline ->
        {:error, :ask_timeout}

      true ->
        :ok
    end
  end

  defp finish_if(group, finished?), do: %{group | finished?: finished?}

  defp placing_allowed(id, %{reviewed?: true} = group, state)
       when group.post_action == "allow" or group.approved? do
    case Index.intent_placing(state.table, group.intent.id) do
      other when other not in [nil, id] -> {:error, {:duplicate_intent, other}}
      _ -> :ok
    end
  end

  defp placing_allowed(id, _group, _state), do: {:error, {:not_reviewed, id}}

  # The confirmed placing append is the cutoff for a send already in flight.
  defp authorize_placing(group, table) do
    case executor_authorization(table) do
      nil -> {:ok, %{}}
      binding -> authorize_executor_placing(group, table, binding)
    end
  end

  defp authorize_executor_placing(
         %{authorization: :cleanup, intent: %Intent{kind: kind, provenance: :human}},
         _table,
         binding
       )
       when kind in [:cancel, :decline], do: {:ok, Map.take(binding, ["account_number"])}

  defp authorize_executor_placing(
         %{authorization: generation, context: %{policy: policy}},
         table,
         binding
       )
       when is_reference(generation) and is_list(policy) do
    account = binding["account_number"]

    with %{"policy_digest" => digest} <- authorization(account, policy),
         true <- digest == binding["policy_digest"],
         ^generation <- placement_generation(table, binding) do
      {:ok, Map.take(binding, ["account_number", "policy_digest"])}
    else
      _ -> {:error, :not_armed}
    end
  end

  defp authorize_executor_placing(_group, _table, _binding), do: {:error, :not_armed}

  # The notional recorded on `placing`: a decimal string, or nil for a cancel
  # or a decline, which never count. Anything else that cannot be priced is
  # not sent.
  defp placing_notional(%Intent{kind: kind}, _context) when kind in [:cancel, :decline],
    do: {:ok, nil}

  defp placing_notional(intent, context) do
    case Policy.notional(intent, context) do
      {:ok, notional} -> {:ok, Decimal.to_string(notional)}
      {:error, reason} -> {:error, {:unpriced_order, reason}}
    end
  end

  # After a successful write: keep the group open or drop it, count a
  # `placing` record and uncount a failed order.
  defp settle(state, id, group, records) do
    open =
      if group.finished?,
        do: Map.delete(state.open, id),
        else: Map.put(state.open, id, group)

    state = %{state | open: open}

    if group.finished?,
      do: remember(state.table, id, Codec.encode_intent(group.intent), List.last(records))

    Enum.reduce(records, state, fn
      %{"type" => "intent"} = record, state ->
        Index.event(state.table, record)
        state

      %{"type" => "placing"} = placing, state ->
        indexed(state, Index.placed(state.table, group.intent.id, id, placing))

      %{"type" => "order", "status" => "placed", "response" => response}, state ->
        mark_placed(state.table, id, group.intent, group.placing, response)
        state

      %{"type" => "order", "status" => "failed"}, state ->
        indexed(state, Index.failed(state.table, group.intent.id, id, group.placing))

      %{"type" => "order", "status" => status} = order, state
      when status in ["unknown", "pending_approval"] ->
        unresolved(state.table, id, group, status, order["response"])
        state

      %{"type" => "close", "outcome" => "unknown"}, state ->
        unresolved(state.table, id, group, "unknown", nil)
        state

      _record, state ->
        state
    end)
  end

  defp mark_placed(table, id, intent, %{"proposal_only" => true} = placing, response) do
    case ProposalEvidence.placement(response, proposal_args(intent, placing)) do
      {:placed, _response} -> Index.confirmed_proposal(table, id)
      _ -> unresolved(table, id, intent, placing, "unknown", response, true)
    end
  end

  defp mark_placed(table, _id, %Intent{} = intent, placing, _response),
    do: mark_cleanup(table, Codec.encode_intent(intent), placing)

  defp mark_placed(table, _id, intent, placing, _response),
    do: mark_cleanup(table, intent, placing)

  defp mark_cleanup(table, %{"kind" => kind, "order_id" => id}, %{"account_number" => account})
       when kind in ["cancel", "decline"] do
    :ets.insert(table, {{:confirmed_cleanup, account, kind, id}, true})
  end

  defp mark_cleanup(_table, _intent, _placing), do: :ok

  defp indexed(state, :ok), do: state
  defp indexed(state, {:error, reason}), do: set_status(state, {:error, reason})

  # An order whose outcome is not known (or a proposal the owner has yet to
  # answer) until reconciliation resolves it; see `unresolved/1`. Cancels
  # and declines record no notional and are not tracked.
  defp unresolved(table, id, group, status, response) do
    unresolved(
      table,
      id,
      group.intent,
      group.placing,
      status,
      response,
      group.approval_required?
    )
  end

  defp unresolved(_table, _id, _intent_id, %{"notional" => nil}, _status, _response, _approval?),
    do: true

  defp unresolved(table, id, intent, placing, status, response, approval?) do
    args = proposal_args(intent, placing)

    entry = %{
      "group_id" => id,
      "intent_id" => intent_id(intent),
      "status" => status,
      "at" => placing["at"],
      "approval_id" => indexed_approval_id(placing, response, args),
      "account_number" => placing["account_number"],
      "approval_required" => approval?
    }

    entry =
      if placing["proposal_only"] == true,
        do: Map.merge(entry, %{"proposal_only" => true, "proposal_args" => args}),
        else: entry

    :ets.insert(table, {{:unresolved, id}, entry})
  end

  defp indexed_approval_id(%{"proposal_only" => true}, response, args),
    do: ProposalEvidence.approval_id(response, args)

  defp indexed_approval_id(_placing, response, _args), do: approval_id(response)

  defp intent_id(%Intent{id: id}), do: id
  defp intent_id(%{"id" => id}), do: id

  defp proposal_args(%Intent{} = intent, %{"proposal_only" => true, "account_number" => account})
       when is_binary(account),
       do: Place.equity_args(intent, account)

  defp proposal_args(%{"id" => _} = encoded, %{"proposal_only" => true} = placing) do
    with {:ok, intent} <- Codec.decode_intent(encoded), do: proposal_args(intent, placing)
  end

  defp proposal_args(_intent, _placing), do: nil

  defp approval_id(%{"content" => content}) when is_list(content) do
    case content |> Enum.flat_map(&approval_ids/1) |> Enum.uniq() do
      [id] when is_binary(id) and byte_size(id) > 0 -> id
      _ -> nil
    end
  end

  defp approval_id(_response), do: nil

  defp approval_ids(%{"type" => "text", "text" => text}) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{} = body} ->
        layers = [body, body["data"]]

        for layer <- layers,
            is_map(layer),
            Map.has_key?(layer, "approval_id"),
            do: layer["approval_id"]

      _ ->
        []
    end
  end

  defp approval_ids(_block), do: []

  defp fetch_open(state, id) do
    case Map.fetch(state.open, id) do
      {:ok, group} -> {:ok, group}
      :error -> {:error, {:unknown_or_finished_group, id}}
    end
  end

  # One scan of the journal: a damaged one is only scanned again to name the
  # offset. Closing a crashed group changes no count (an in-flight group
  # counts before and after its `unknown` close, an open one neither), so the
  # index is built from the records as read. Returns the `init/1` result.
  defp recover(state) do
    case FileStore.read(state.handle) do
      {:ok, records} -> recover_records(state, records)
      {:error, reason} -> {:ok, set_status(state, damage_or(state, reason))}
    end
  end

  defp recover_records(state, records) do
    {groups, fills} = Groups.fold(records)

    with :ok <- index_day_baselines(state.table, records),
         {:ok, _offsets} <- write(state, crash_closes(state, groups)),
         :ok <- Index.build(state.table, groups, fills) do
      Enum.each(groups, &restore_group(state.table, &1))
      Enum.each(records, &Index.event(state.table, &1))

      for group <- Enum.take(groups, -@recent),
          Groups.outcome(group) not in [:open, :in_flight],
          do: remember(state.table, group.id, group.intent, List.last(group.records))

      {:ok, set_status(state, :ok)}
    else
      {:error, {:writer_stalled, _ms} = reason} -> {:stop, reason}
      {:error, reason} -> {:ok, set_status(state, damage_or(state, reason))}
    end
  end

  defp restore_group(table, group) do
    restore_unresolved(table, group)

    if match?(%{"status" => "placed"}, group.order) do
      mark_placed(table, group.id, group.intent, group.placing, group.order["response"])
    end
  end

  # A group still `in_flight` here is closed as `crash_outcome_unknown` by
  # this recovery.
  defp restore_unresolved(table, group) do
    case {group.placing, unresolved_status(group)} do
      {%{} = placing, status} when is_binary(status) ->
        response = group.order && group.order["response"]

        status = restored_status(status, group.intent, placing, response)

        unresolved(
          table,
          group.id,
          group.intent,
          placing,
          status,
          response,
          approval_required?(group)
        )

      _settled_or_never_placed ->
        :ok
    end
  end

  defp restored_status("pending_approval", intent, %{"proposal_only" => true} = placing, response) do
    case ProposalEvidence.placement(response, proposal_args(intent, placing)) do
      {:pending_approval, _} -> "pending_approval"
      _ -> "unknown"
    end
  end

  defp restored_status(status, _intent, _placing, _response), do: status

  defp unresolved_status(group) do
    case Groups.outcome(group) do
      :pending_approval -> "pending_approval"
      outcome when outcome in [:unknown, :in_flight] -> "unknown"
      _settled -> nil
    end
  end

  defp approval_required?(group) do
    Enum.any?(group.records, fn
      %{"type" => "review", "response" => response} when is_map(response) ->
        Review.customer_approval_required?(response)

      _record ->
        false
    end)
  end

  # The last @recent finished groups, for `recent/2`, keyed by a monotonic
  # sequence number. The terminal record says how each ended.
  defp remember(table, id, intent, last) do
    decision = %{
      "group_id" => id,
      "at" => last["at"],
      "intent" => intent_text(intent),
      "outcome" => outcome_text(last)
    }

    :ets.insert(table, {{:decision, System.unique_integer([:monotonic])}, decision})

    table
    |> :ets.match({{:decision, :"$1"}, :_})
    |> Enum.map(&hd/1)
    |> Enum.sort(:desc)
    |> Enum.drop(@recent)
    |> Enum.each(&:ets.delete(table, {:decision, &1}))
  end

  defp intent_text(%{} = intent) do
    [
      intent["kind"],
      intent["side"],
      intent["symbol"],
      intent["qty"],
      intent["limit"],
      intent["notional"]
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp intent_text(_intent), do: "?"

  defp outcome_text(%{"type" => "order", "status" => status}), do: status

  defp outcome_text(%{"type" => "close", "outcome" => outcome, "reason" => reason}),
    do: "#{outcome} #{reason}"

  defp outcome_text(%{"type" => "approval", "by" => by}), do: "declined by #{by}"
  defp outcome_text(%{"type" => "verdict", "result" => %{"rule" => rule}}), do: "deny #{rule}"
  defp outcome_text(_record), do: "finished"

  defp index_day_baselines(table, records) do
    Enum.reduce_while(records, :ok, fn
      %{"type" => "day_baseline"} = record, :ok ->
        with {:ok, fields} <- Codec.decode_day_baseline(record),
             key = {:day_baseline, fields.account, Index.to_us(fields.day_start)},
             true <- :ets.insert_new(table, {key, fields.value}) do
          {:cont, :ok}
        else
          _invalid -> {:halt, {:error, :invalid_or_duplicate_day_baseline}}
        end

      _record, :ok ->
        {:cont, :ok}
    end)
  end

  defp crash_closes(state, groups) do
    for group <- groups, Groups.outcome(group) in [:open, :in_flight] do
      {reason, outcome} = Groups.crash_close(group)
      record(state, "close", group.id, %{"reason" => reason, "outcome" => outcome})
    end
  end

  defp record(state, type, id, fields) do
    Map.merge(fields, %{
      "kind" => "broker",
      "type" => type,
      "group_id" => id,
      "at" => iso(state.clock.())
    })
  end

  # Each Writer call is bounded by the write deadline (see "Writes and recovery").
  # A call that misses it may still land, so it is never reported as a
  # failed write: the Writer is killed, and dead before this returns, so
  # nothing lands after the journal stops.
  defp write(_state, []), do: {:ok, []}

  defp write(state, records) do
    case FileStore.append_many(state.handle, records, state.write_deadline) do
      {:error, {:writer_down, :timeout}} -> stall(state)
      result -> result
    end
  end

  defp stall(%{handle: %{writer: writer}, write_deadline: deadline}) do
    ref = Process.monitor(writer)
    Process.exit(writer, :kill)
    receive do: ({:DOWN, ^ref, :process, ^writer, _reason} -> :ok)
    {:error, {:writer_stalled, deadline}}
  end

  # A stalled Writer stops the journal with no reply: every caller exits.
  defp refuse(state, {:writer_stalled, _ms} = reason), do: {:stop, reason, state}
  defp refuse(state, reason), do: {:reply, {:error, reason}, state_after(state, reason)}

  # A write the Writer refused as damaged means the chain broke under us.
  defp state_after(state, :damaged), do: set_status(state, damage_or(state, :damaged))
  defp state_after(state, _reason), do: state

  defp damage_or(state, reason) do
    case FileStore.status(state.handle) do
      {:damaged, offset} -> {:damaged, offset}
      :ok -> {:error, reason}
    end
  end

  defp set_status(state, status) do
    Index.put_status(state.table, status)
    %{state | status: status}
  end

  defp refusal({:damaged, offset}), do: {:journal_damaged, offset}
  defp refusal({:error, reason}), do: {:journal_unavailable, reason}

  defp healthy(server) do
    case status(server) do
      :ok -> :ok
      other -> {:error, refusal_or(other)}
    end
  end

  defp refusal_or({:error, reason}) when reason in [:journal_not_running, :journal_not_ready],
    do: reason

  defp refusal_or(status), do: refusal(status)

  # The table goes with the process: a journal that stops between `healthy/1`
  # and the read is not running.
  defp select(read) do
    read.()
  rescue
    ArgumentError -> {:error, :journal_not_running}
  end

  defp iso(%DateTime{} = at), do: at |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_iso8601()
end
