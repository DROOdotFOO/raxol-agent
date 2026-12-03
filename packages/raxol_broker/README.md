# Raxol Broker

A guarded order path from Raxol to Robinhood's agent MCP server: written
limits checked in code before and after Robinhood's own review, explicit
arming, a hash-chained journal of every decision, strategy runners, ASK
approvals in the terminal, LiveView and SSH, and kill and dead-man
switches. Equity orders only. The package is pre-alpha and has not yet
traded real money; a read-only session and the policy tooling work on
their own.

## Live preflight — 2026-11-16

Read-only checks against server `1.19.1` established the live envelopes now
used by the consumers: `data.results[].quote`,
`data.setting.human_must_approve_trades` (observed `true`) and
`data.buying_power.buying_power`. The reviewed tool capture and generated
read wrappers include the current contracts. Equity limit/stop orders
require whole shares; fractional and dollar market orders retain GFD and
regular-hours defaults. Unsupported option/advanced/crypto execution stays
refused rather than inferring instrument eligibility or changing prices.
Stable 36-byte UUID idempotency keys remain unchanged and satisfy the refreshed
server contract (a nonempty string of at most 256 bytes).

**This is not a live-soak GO.** The MCP server provides current USD
`total_value`, but no historical account NAV or complete daily P&L source.
The owner chose a durable New York day-boundary observation instead:
`DailyBaseline` captures during the first 60 seconds after local midnight.
Both request start and completion, and the journal's record timestamp, must
fit that window. A missed window leaves baseline-dependent orders denied all day.
The first drawdown-policy evaluation without it also disarms and pauses
strategies; a later capture does not resume or re-arm them automatically.
Collector timers round up and reschedule early wakes, including after wall-clock
changes. Configured clocks run in bounded tasks and are rebuilt as valid UTC ISO
timestamps; a refused clock leaves the collector alive and schedules another check.
No arbitrary intraday value, previous-close alias or caller context can
substitute for the capture; same-day restarts reuse it without replacement.

All five kill-state queries succeeded with empty orders. Positions and
pending approvals were empty too: their row fields, `ref_id` and actual
response cursors remain unverified. Field/type observations and remaining
gaps are recorded in
[`live_readiness_2026_11_16.json`](test/fixtures/robinhood/live_readiness_2026_11_16.json).
No arming, order action, credential refresh or policy access occurred.

## Quick start

Limits come first. Run these commands from `packages/raxol_broker` in the
reviewed broker source checkout, using its lockfile. Run `mix deps.get
--check-locked` before starting IEx. Use a fresh journal path for this setup
so startup begins disarmed.

Choose the journal before running any of the steps below.

```sh
export RAXOL_BROKER_JOURNAL="$HOME/.raxol/broker/first-run-journal"
test ! -e "$RAXOL_BROKER_JOURNAL"
```

1. Write the policy.

   ```sh
   mix raxol.broker.init --max-notional 25 --daily-cap 100
   ```

   Expect `Wrote broker.policy.exs` and the recommendation to turn on trade
   approvals in the Robinhood app.

2. Sign in and check the session.

   ```sh
   mix raxol.broker.connect
   ```

   The browser opens Robinhood's sign-in. Expect `signed in; credential
   stored`, `connected: 87 tools served`, `agentic account: <number>` and
   `no drift from the capture`.

3. Look before trading.

   ```sh
   mix raxol.broker.inspect --sample "buy F 1 @ 12.25"
   ```

   Expect the accounts, buying power, positions, `mode: disarmed`,
   `journal: ok` and the sample's verdict with `(no order placed)`.

4. Add a strategy.

   ```sh
   mix raxol.broker.strategy add dip_buy --symbol F --usd 25
   ```

   Expect `added dip_buy-F (dip_buy symbol=F usd=25)`.

5. Start the supervisor from `iex -S mix`. Use the same journal as in the
   previous steps and the account reported by `connect`. The executor and
   the read-only client both use the credential stored by `connect`.

   ```elixir
   alias Raxol.Broker.{Executor, Journal, Mode, PolicyFile, Supervisor}
   {:ok, policy} = PolicyFile.load(PolicyFile.filename())
   journal = Journal.path()
   account = "ACCOUNT_FROM_CONNECT" # replace with the account reported by connect
   executor = [
     mode: :live, session: [], credential: [], account_number: account,
     policy: policy, require_customer_approval: true
   ]
   {:ok, _broker} = Supervisor.start_link(
     journal: [path: journal], executor: executor, client: [],
     feed: [interval: 15_000], strategies: [], heartbeat: []
   )
   :ok = Executor.await_port(Executor, 5_000)
   :ok = Journal.verify(Journal)
   :disarmed = Mode.current(Journal)
   ```

   Open the terminal dashboard with `Raxol.run(Raxol.Broker.Dashboard)`.
   Expect `mode: DISARMED` and the strategy `running`. The example enables
   the optional heartbeat with the policy timeout. It also enables the
   controlled canary's customer-approval guard, which requires positive
   approval evidence in each order review.

   Keep the read-only client and supervisor running across New York
   midnight when `drawdown_halt` is configured. The executor's account
   automatically starts `DailyBaseline`, using the configured read client's
   name (or the separately started `Raxol.Broker.MCP.Client`). It does not
   create another credential/session. Before arming, check that
   `Raxol.Broker.Journal.day_baseline(account, day)` returns
   `{:ok, %Decimal{}}`, where
   `day = Raxol.Broker.MarketCalendar.day_start(DateTime.utc_now())`.
   Starting after the capture window cannot backfill today's baseline.

6. Arm, from the same `iex` session.

   ```elixir
   Mix.Task.rerun("raxol.broker.arm")
   ```

   Expect the checks, including `account <number> is the agentic account`
   and `trade approvals in the Robinhood app: on`, then type `ARM`; expect
   `armed`. `Mix.Task.rerun("raxol.broker.disarm")` or `K` then `y` on the
   dashboard stops it.
   If trade approvals are off, arming refuses with `{:approvals_off, account}`
   before confirmation and writes nothing; turn them on in the Robinhood app.

   Use `Mix.Task.rerun/2`, not `Mix.Task.run/2`, for every broker task in
   `iex`: `Mix.Task.run/2` runs a task once per VM and answers `:noop`
   after that, so a second arm, kill or beat would silently do nothing.

## Policy

```sh
mix raxol.broker.init --max-notional 1000 --daily-cap 5000
```

This writes `broker.policy.exs` (mode 0600) in the current directory. It prompts for a missing
flag only on a real terminal, and never replaces an existing file.
`Raxol.Broker.PolicyFile.new/2` builds the same policy from the two caps:

```elixir
[
  max_notional_per_order: Decimal.new("1000"),
  daily_notional_cap: Decimal.new("5000"),
  max_position_weight: :unset,
  order_types: [:limit],
  options: false,
  advanced_orders: false,
  after_hours_market: false,
  symbols_allow: :unset,
  symbols_deny: [],
  max_orders_per_minute: :unset,
  drawdown_halt: :unset,
  llm_ask_above: :unset,
  ask_timeout: 300_000,
  dead_man_timeout: 86_400_000
]
```

| Key | Accepted value |
| --- | --- |
| `max_notional_per_order`, `daily_notional_cap` | A `Decimal` > 0. Required, never `:unset`. |
| `max_position_weight` | `:unset`, or a `Decimal` in (0, 1]. |
| `order_types` | A nonempty, duplicate-free subset of `:market`, `:limit`, `:stop_limit`, `:stop_market`. |
| `options`, `advanced_orders`, `after_hours_market` | A boolean. |
| `symbols_allow` | `:unset`, or a nonempty, duplicate-free list of uppercase symbols. |
| `symbols_deny` | A duplicate-free list of uppercase symbols, possibly empty. |
| `max_orders_per_minute` | `:unset`, or an integer in 1..10_000. |
| `drawdown_halt` | `:unset`, or a `Decimal` in (0, 1]: the share of start-of-day value today's loss may reach. |
| `llm_ask_above` | `:unset` (every model-originated order asks), or a `Decimal` > 0. |
| `ask_timeout` | Milliseconds in 1..4_294_967_295. The generated default is `300_000` (five minutes). |
| `dead_man_timeout` | `:off`, or milliseconds in 1..4_294_967_295. The generated default is 24 hours. |

Every key is required. The file is parsed as data and never evaluated. Only these literals and
`Decimal.new("...")` are accepted. Anything else, an oversized file or invalid UTF-8 fails
closed. `PolicyFile.load/1` refuses symlinks and any file that
`Raxol.Agent.OperatorFile.trusted?/1` rejects (it must be owned by this account, with no group or
other write bit, in a safe parent directory).

Policy files created before `dead_man_timeout` require that key before they will load.

## Evaluating an order

```elixir
{:ok, intent} = Raxol.Broker.Intent.buy_usd("AAPL", Decimal.new("250"), provenance: :llm)

Raxol.Broker.Policy.evaluate(intent, %Raxol.Broker.Policy.Context{policy: policy, ...})
# => {:allow, intent} | {:ask, [{rule_id, prompt}]} | {:deny, {rule_id, detail}}
```

`evaluate/2` is pure and runs its rules through `Raxol.Agent.Authorization.Engine`: any deny wins,
then any ask. Caps are inclusive. A missing context field denies, untrusted provenance always
asks, and cancels are always allowed. `Policy.rule_ids/0` lists the rules in order.

Caller data crosses one boundary, `Raxol.Broker.Plain`, which checks terms by pattern matching
only, so no caller protocol implementation ever runs. `Intent.normalize/1` and
`Policy.Context.normalize/1` rebuild the structs from plain fields.

## Executor

`Raxol.Broker.Executor` is the only path an order can take: policy, the order's `review_*` tool,
policy again with the review's warnings, then `placing` and the order tool. Each step is
journaled before the next one runs.

```elixir
{:ok, policy} = Raxol.Broker.PolicyFile.load("broker.policy.exs")

children = [
  {Raxol.Broker.Supervisor,
   executor: [session: mcp_client_spec, account_number: "...", policy: policy]}
]

case Raxol.Broker.Executor.run(Raxol.Broker.Executor, intent, context) do
  {:ok, %{status: status, journaled: true}} -> {:sent, status}
  {:ok, %{journaled: false, journal_error: reason}} -> {:sent_unrecorded, reason}
  {:ok, :duplicate} -> :already_placed
  {:ask, token, prompts} -> {:needs_human, token, prompts}
  {:deny, _group_id, {rule_id, _detail}} -> {:denied, rule_id}
  {:error, reason} -> {:nothing_sent, reason}
end
```

Answer an ask with `approve/3`, `decline/3` or `close/3`. Approval re-reads the counters and
re-runs the policy.

The executor fills the risk context from its own read tools. Missing required data fails
closed. Daily notional resets at midnight in New York. A drawdown denial disarms the
broker and pauses runners until a fresh arm.

`Raxol.Broker.Executor.child_spec/1` sets `shutdown` to the place timeout
plus 5 s (35 s with the defaults), or to the `:shutdown` start option, a
positive integer. A stop during a place waits up to that bound for the
order call; a review in flight is not waited for. Journal writes have their own bound, `:write_deadline`, so a
journal stall that outlasts the shutdown bound ends with the executor
killed; on restart the group closes as `crash_outcome_unknown`, which keeps
counting and is never placed again. The executor
dispatches at most one queued run or approval per callback, so no callback
runs two place calls and the bound covers the place in progress.

A person answers an ASK later with `approve(executor, token, "name")`,
`decline(executor, token, "name")` or `close(executor, token, reason)`.

* **The context is the executor's.** The `:policy` start option (validated
  by `PolicyFile.validate/1`) replaces the context's `policy`;
  `today_notional` and `orders_last_minute` come from the journal, with
  the day starting at midnight America/New_York on both sides of a
  daylight-saving change (`Raxol.Broker.MarketCalendar`, over the `tz`
  database); current quotes, positions and USD portfolio `total_value`
  come through the executor's own session (`Raxol.Broker.Policy.ContextBuilder`,
  `get_equity_quotes`, `get_equity_positions`, `get_portfolio`).
  Start-of-day value comes only from the journal's account/day baseline;
  day P&L is current NAV minus that observation. This is not a cash-flow
  adjusted return: do not deposit or withdraw during the soak. Failed reads
  or a missing baseline leave the fields empty and the dependent rules deny.
  A context fetch crossing New York midnight or a backwards clock change
  is discarded before review; the market session is refreshed at completion.
  Immediately before placing, another asynchronous clock check refuses a
  snapshot whose day or market session changed, or whose clock moved backwards,
  including during review or approval. The executor sends nothing and does not
  retry inline. A retry, including the runner's existing retry path, fetches fresh
  context and reviews again. Cancels and declines remain exempt.
  Positions are read page by page; a listing that fails, cannot be read or
  is longer than
  its page limit leaves them empty too. Full-day NYSE holidays for 2026
  and 2027 and weekends are closed for the entire New York calendar day
  ([NYSE calendar](https://www.nyse.com/trade/hours-calendars)).
  New equity orders are denied on those days regardless of
  `after_hours_market`, preventing holiday-held proposals from using a new
  day's cap. Weekday overnight limit behavior is unchanged; human cancels
  and declines remain available. Half days and later years' holidays
  are not modelled.
* **Drawdown breaker.** A pre-review or approval-time DENY by `:drawdown_breaker` disarms
  the broker, journals a `halt` record and pauses every strategy runner
  (`Raxol.Broker.Halt.pause/2`). The pause is the journal's
  (`Raxol.Broker.Journal.pauses/1`): a runner restarted, or a strategy
  added, while it holds starts paused, and a paused runner sends no
  pending intent. Only a fresh `mix raxol.broker.arm` ends it.
* **Review is mandatory.** `Raxol.Broker.Executor.Place` is the only module
  that names an order tool, and it refuses without a `ReviewReceipt` for
  the same intent and group (an HMAC over the whole intent), verified under
  a key the executor generates at start and keeps in its own process
  dictionary; in any other process there is no key and every receipt is
  refused. The journal also refuses `placing` for a group without a review
  followed by an ALLOW or an approval. A test checks the compiled code for
  order tool calls outside `Place`.
* **Threat model.** The BEAM cannot stop code that deliberately writes
  into another module's private state, e.g. `Process.put` into its slots
  or `:sys.replace_state`. The guarantee is that no path through public
  APIs can send an order tool without the executor's review pipeline.
  Every remaining bypass requires impersonating the executor's private
  process-dictionary slots on purpose.
* **No caller code runs in the executor.** `run/3` rebuilds the intent
  and context from plain data (`Intent.normalize/1`,
  `Policy.Context.normalize/1`) in the caller and again inside the
  executor before anything else; a failure is
  `{:error, {:invalid_intent, reason}}` or
  `{:error, {:invalid_context, reason}}`, with nothing journaled or sent.
  An unrecognised call is `{:error, :unknown_request}`. `:journal` must be a
  registered name (an atom) or a pid; anything else, such as
  `{:via, mod, name}` or `{:global, name}`, is `{:invalid_journal, value}`,
  checked first. The `:clock` fun runs in a short-lived Task with a 5 s
  budget, outside the executor's process; a clock that is not a zero-arity
  fun is `{:invalid_clock, value}` at start, and one that crashes or
  returns anything but a UTC `DateTime` fails the call with
  `{:error, {:context, reason}}` and sends nothing. The clock's result
  passes `Plain.normalize/1` and must be an ISO-calendar `Etc/UTC`
  `DateTime`, otherwise the call is
  `{:error, {:context, {:invalid_clock, _}}}` with no group and no order.
  Terms from other processes (messages, exit reasons, call arguments) are
  only ever inspected with `structs: false`, which a structure test
  enforces for the executor and journal modules. The executor keeps the
  receipt key in a redacted `Raxol.Agent.Secret` in its state after it
  claims the journal.
* **Bounded timeouts.** `:review_timeout`, `:place_timeout` and
  `:reconnect_ms` must be integers in 1..4_294_000_000 ms, which leaves
  headroom under the VM's timer limit; anything else refuses start with
  `{:invalid_timeout, key, value}`.
* **Any review warning asks.** A warning turns ALLOW into ASK
  (`:review_warning`); a review response that cannot be read counts as one.
  `approve/3` re-fetches quotes, positions, portfolio, calendar and journal
  counters, records the refreshed context, journals approval and re-runs
  policy. A cap reached or position weight changed while waiting denies.
  A fresh drawdown DENY also disarms and pauses all runners. `decline/3`
  and `close/3` end the group. A bad approver name raises in the caller
  and leaves the group parked.
* **Counters come from the journal.** Decisions are serialized, so two
  callers cannot both pass the daily cap, which resets at New York midnight.
  Queued callers are monitored, and a queued run whose caller has died is
  dropped, never dispatched. Ordinary requests keep arrival order.
  Halt interrupts in-flight context, review and reconciliation reads before
  queued work; discarded task results cannot resume the order pipeline,
  even after rearming. Order writes stay bounded and journal-before-send.
* **One executor per journal.** The executor claims the journal at start;
  only a process started as an executor can claim, a second one fails with
  `{:journal_claimed, pid}`, and the journal takes any group record
  (`open_group`, `append_to_group`, `append_group`, every entry type) only
  from the claimant: another process gets `{:error, {:not_claimant, id}}`,
  and with no claim held every group write is `{:error, :unclaimed}`.
  Nothing is written either way. The claimant check comes before the
  journal reads anything the write carries; only then does it rebuild the
  intent and context from plain data (`{:invalid_intent, reason}` or
  `{:invalid_context, reason}` otherwise) and encode them. Fills are not
  group records. The claim lives in the journal's memory, so the executor
  monitors the journal and stops with `{:journal_down, reason}` when it
  goes down; its supervisor restarts it, and the new one claims again.
  Callers waiting on it get an exit. A group left open or parked before an
  executor restart is closed with `executor_restarted`.
* **Idempotent.** An intent id with a `placing` whose outcome is not
  `:failed` returns `{:ok, :duplicate}` and sends nothing, across
  restarts. Each place carries a `ref_id` derived from the intent id,
  which Robinhood deduplicates on. Give intents a stable `:id` for this to
  work.
* **Trade approvals.** When the review response says
  `customer_approval_required`, a successful place is
  `status: :pending_approval`, not `:placed`: Robinhood holds a proposal the
  account owner approves or declines in its app, and no order exists yet.
  The group keeps counting toward the caps and its intent is a duplicate
  until reconciliation reads the proposal back (see "Reconciliation"); the
  order placed after an approval carries the approval id, not the `ref_id`
  sent.
  A recorded response (`test/fixtures/robinhood/review_equity_order.json`)
  confirms the flag sits under `data`. `Raxol.Broker.MCP.Fake` models
  approvals with `trade_approvals: true`.
* **Review alerts.** Robinhood lists its pre-trade alerts in
  `data.order_checks`, `{}` when there are none. `Review` turns every entry
  into a warning, and so an ASK: `"<name>: <message>"` for a string or a
  `"message"`, `"order check <name>"` for a shape it does not know.
  `test/fixtures/robinhood/review_equity_order_checks.json` records a
  non-empty `EQUITY_NOT_ENOUGH_BP` alert from a review-only limit-buy
  simulation above available buying power; no order or approval resulted.
* **Account pin.** The executor's session is ready only when `get_accounts`
  marks its `:account_number` as the one `agentic_allowed` account; it is
  checked on every connect, and again when arming.
* **Two-stage approval requirement.** Start the executor with
  `require_customer_approval: true` to require a literal
  `customer_approval_required: true` from the recorded review before any new
  order is sent. A missing/false flag returns
  `{:error, :customer_approval_unconfirmed}` and closes the group without
  `placing`, including after an operator approves ASK. The default is `false`;
  enable this explicitly for the controlled canary. Cancels and approval
  declines remain available. This does not approve a proposal in Robinhood,
  re-read the upstream setting at placement, or guarantee that an order cannot fill.
* **Explicit order envelope.** Equity review and placement both send
  `time_in_force: "gfd"` and `market_hours: "regular_hours"`, pinning the
  documented defaults rather than relying on omitted arguments. Cancel and
  decline arguments are unchanged; no additional order type or session is enabled.
* **Fail closed.** Any journal error before `placing`, review error or
  unsupported order kind means no order. Once the order call is made the
  result is `{:ok, _}`: a place call that times out is journaled
  `:unknown` and keeps counting, and an order response the journal could
  not record comes back with `journaled: false`. While the port is not
  connected the executor stays up and refuses with
  `{:error, :port_not_ready}` until it reconnects.
* **Armed or disarmed.** Ordinary orders need an arm for the journal,
  account, policy and, for Robinhood, the authenticated bearer session. Disarmed
  intents fetch no context and close `not_armed`. A fresh arm starts a
  new generation. The journal checks that generation and the halt fence
  when accepting `placing`. Once that append is accepted, the send is
  in flight and can have an unknown outcome. Human cancels of known
  orders and declines of known approvals remain available while disarmed.
* **Sessions.** `mode: :dry_run` (the default) refuses a session that is not
  marked `sandbox: true` or whose URL is on `robinhood.com`. `mode: :live`
  admits Robinhood; with `credential: [store: ..., auth: ...]` the session
  carries the stored credential's bearer, is refreshed five minutes before
  the token expires and on a 401 at connect, and reconnects with the new
  token after any review in flight. A refresh Robinhood refuses disarms the
  broker (`reauth_required`): sign in again with `mix raxol.broker.connect`
  and the executor takes the new credential over, but orders wait for a
  fresh `mix raxol.broker.arm`. Refused refreshes continue retrying, but
  write no repeated `reauth_required` disarm while it is already the latest
  mode record.

Only equity orders (`review_equity_order`, `place_equity_order`) and equity
cancels are mapped until the generated tool adapters land; options and
advanced orders are refused with `{:error, {:no_adapter, kind}}`.

The package requires Plug 1.20.4 or a later 1.20 patch, fixing multipart-parser
advisory EEF-CVE-2026-120287, and Phoenix LiveView 1.2.14 or a later 1.2 patch,
fixing live-session hook bypass
[EEF-CVE-2026-126334](https://osv.dev/vulnerability/EEF-CVE-2026-126334).
Launch the canary from this package with the pinned `RAXOL_PATH` so it uses this
patched lock. Starting the Raxol checkout independently uses that project's own
lock and must be gated separately. An older running process is not upgraded by
changing either dependency lock.

Pagination regressions against the real Fake cover multi-page aggregation,
envelope cursors, later-page failures and the twenty-page bound. Those tests
prove local complete-listing behavior, not an actual upstream cursor round trip.
They do not satisfy or waive the live-pagination evidence gate.

## Arming

```sh
mix raxol.broker.connect --account NUMBER   # policy file first, then sign-in, pin and drift report
mix raxol.broker.inspect --sample "buy F 1 @ 12.25"
```

After the supervisor starts, run these tasks in its owning IEx session.

```elixir
Mix.Task.rerun("raxol.broker.arm", ["--account", account])
Mix.Task.rerun("raxol.broker.disarm")
```

In-process Mix tasks discover the default registered broker names. For a
custom-named deployment, call the broker APIs with the explicit journal,
executor and client names.

A shell process cannot open the writer while the broker owns it. In IEx,
an explicit `--journal` on a task that uses the running writer must match
its directory. Replay and evidence read an explicitly selected path directly.

`connect` refuses to run unless `broker.policy.exs` loads, so limits exist
before a credential is stored. It signs in, stores the credential
encrypted, checks that `--account` is the account Robinhood marks
`agentic_allowed` (without `--account` it names that account), and reports
which served tools were added, changed or are missing against the frozen
capture.

`inspect` prints the accounts, the agentic account's buying power (from
`get_portfolio`; `get_accounts` does not carry a reliable figure), its
positions, the mode, the journal's status and the pre-review policy
verdict for a sample intent, through the read-only session only: no review
and no order.

`arm` writes an `armed` mode record (`Raxol.Broker.Mode.arm/1`) only when
the policy file loads, the journal's hash chain verifies on disk (a
one-byte edit blocks arming), the read-only session is connected, the
account (`--account`, else the running executor's) is the agentic one, the
account's trade approvals are on (`human_must_approve_trades: true`), every added strategy's
symbols quote at or below `max_notional_per_order` (limit orders are whole
shares), and you type `ARM` after reading what was checked. The
confirmation shows whether Robinhood's own trade approvals are on
(`human_must_approve_trades`), and the `armed` record keeps it. Only the
owner can change that setting, in the app. `disarm` writes a `disarmed`
record unconditionally.
The checked policy, pinned account and authenticated bearer must match the
executor configuration. Use the broker's managed credential on both live
connections. A raw or unverified live session is ineligible for arming.
The journal commits the arm only if its generation still matches and
neither a halt marker nor an incomplete halt blocks it.
Restarting with the same configuration preserves a bound arm. Historical
arms without a complete binding, a journal restored to a different
directory, a changed account or policy, a change to the customer-approval
guard, and replacement by a different bearer require fresh confirmation.
A refresh performed on the executor's current credential can carry the
arm to the rotated bearer. When the executor takes over a different stored
bearer without that continuity evidence, it disarms even if the OAuth
registration is unchanged.
An off setting refuses with `{:approvals_off, account}` before confirmation
and writes nothing; an unreadable setting also refuses.

Both connections, the executor's and the read-only one, refresh through
`Raxol.Broker.Session.refresh/3`, which re-reads the store under a VM-wide
lock first: Robinhood rotates the refresh token, so one connection takes
over a credential the other already rotated rather than spending a token
that is no longer valid.

## Approvals and dashboard

An ASK parks its group in the executor. The executor also owns the
timeout: when the policy's `ask_timeout` (five minutes by default) passes
with the group still parked, it records a post-review DENY with rule id
`ask_timeout`, whether or not anything is showing the ASK.

`Raxol.Broker.Dashboard` is one TEA app for every surface. It shows the
mode, the agentic account with its buying power and positions, the
strategies, each parked ASK with its rules, prompts and the minutes left
before it is denied, and the last journal decisions. `j`/`k` pick an ASK,
`a` approves it, `d` declines it, `K` and then `y` pull the kill switch,
`r` re-reads the account, `q` quits. The focus is the ASK itself: if it is
answered elsewhere or times out, nothing is answered until `j`/`k` picks
again.

Refreshes, account reads, heartbeats, approvals, declines and kills run
independently off the TEA process, with one outstanding task per operation.
Slow approvals and kills remain visibly pending until their actual outcome
returns; frozen dependencies do not block input or independent heartbeats.
Initial account and snapshot loading starts on the first one-second tick.
Kill completion reports incomplete listings and each failed or unknown
cancel/decline explicitly, including the affected id. A successful response
count is not a claim that every order is cancelled; verify the Robinhood app.
If no optional heartbeat process is running, the view explicitly shows
`dead-man switch: not configured`, rather than an uncertain action outcome.

Only an operator may answer or kill, and the operator is what the
approval's `by` and the kill's trigger record. The terminal's operator is
`terminal:<OS user>`. An SSH session's comes from the server's
`:tenant_opts` for the authenticated user. LiveView uses
`liveview:<user>` only when TEALive forwards an authenticated session
identity with `authenticated_user_key: "user_id"`. Browser operator access
requires the upstream runtime identity-forwarding change and a verified
broker/runtime pairing. The locked broker package test alone does not
exercise that pairing. Protect the route with your application's
authentication; never set that session key from untrusted input. Missing or
malformed identities and headless sessions remain read-only.

```elixir
Raxol.run(Raxol.Broker.Dashboard)                                    # terminal, in the broker's VM
Raxol.LiveView.TEALive.mount(params, session, socket,
  app_module: Raxol.Broker.Dashboard, authenticated_user_key: "user_id")
Raxol.SSH.serve(Raxol.Broker.Dashboard,
  port: 2222,
  authorized_keys_dir: dir,
  tenant_opts: fn user -> {:ok, [dashboard: [operator: "ssh:" <> user]]} end
)
```

The dashboard reads the processes registered under their default names;
`config :raxol_broker, Raxol.Broker.Dashboard, executor: ..., journal: ...`
names others.

## Broker-hosted Agent turns

Use `Raxol.Broker.AgentTurn.run/3` with the Broker read client and executor
selected by the host. Pass a fresh prompt and a stable logical order ID to
reuse across retries. The return value is the list of ordinary Agent stream
events.

```elixir
events = Raxol.Broker.AgentTurn.run(
  prompt,
  %{client: read_client, executor: executor, account_number: account, intent_id: order_id},
  backend: backend,
  backend_opts: backend_opts,
  meter: meter
)
```

The hosted turn offers live, catalogued quote, filing, alert and scanner
reads and the guarded equity proposal below. The host checks a fresh list
on the authenticated HTTP session when advertising and sending reads. That
request must return one successful, unambiguous catalog without a continuation
cursor. A mixed read and proposal batch defers the proposal to the next model round
so its provenance describes results already delivered to that model.

Use an OpenAI-compatible configuration of `Raxol.Agent.Backend.HTTP` or
a framework backend that accepts Agent function tool definitions and returns
framework tool calls. The hosted entry point refuses built-in Anthropic,
Kimi, Ollama and Lumo configurations before model invocation.

The turn timeout bounds the initial proposal, including its connection
setup. The live HTTP transport checks the turn and session after the TLS dial
and before sending the request. A request already handed to the provider may
have an unknown outcome and remains subject to Broker reconciliation.
An ASK that has already parked starts the existing, separate human
approval window.

The frozen Robinhood catalog
has no dedicated news read. News returned inside a supported external
result, such as a filing exhibit, inherits that read’s source. A proposal
after an external read requires Broker review or is denied by policy.
The quote read exposes validated tickers and numeric last prices. The
journal records a generated turn ID and ordered read IDs such as
`get_sec_filing:1`. Repeated successful reads get distinct IDs.

For dashboard metering, start `Raxol.Broker.AgentTurn.Meter` under the host’s
supervision and supply the same process as `:meter` to the turn and the
dashboard options. Optional `:rates` maps billed model names to Agent
`BenchmarkProfile` input and output USD rates per million tokens. The
dashboard shows in-memory model token totals and estimated cost separately
from deterministic policy’s zero model cost. Each call represents one
framework backend completion attempt, including an unresolved in-progress
completion when its worker or host dies, even when the backend retries transport requests. Missing
token counts or prices appear as unknown. Inclusive prompt counts already
include cache hits, and separate cache counters add to the input total.
The two-rate profile leaves cost unknown when actual usage includes cached
tokens that need different rates.

## Equity proposals from an Agent turn

Opt in to the sensitive proposal Action when the host has an authenticated
Broker executor, the account bound to it, and a stable ID for the user's
logical order. Supply the same ID for retries, including across turns. Use a
fresh ID for a separately authorized order. For example, with `backend`,
`backend_opts`, `executor`, `account_number`, and `request_id` set by the host:

```elixir
alias Raxol.Agent.{Stream, ToolPolicy}
alias Raxol.Broker.Actions.ProposeEquity

Stream.react("Propose a regular-hours limit buy for 2 AAPL shares at $125.",
  backend: backend,
  backend_opts: backend_opts,
  actions: [ProposeEquity],
  context: %{
    tool_authorizer: ToolPolicy.allowlist(["broker_propose_equity"]),
    broker_proposal: %{
      executor: executor,
      account_number: account_number,
      intent_id: request_id
    }
  }
)
|> Stream.tool_results()
|> Enum.to_list()
```

Pass the same logical ID only for the original economic terms. The Broker
binds the normalized terms durably on first use, including if the first
attempt is refused or fails before submission. A different order requires
separate host authorization and a fresh ID. To authorize specific terms,
the host can enforce them in its tool authorizer.

| Order type | Sizing | Prices |
| --- | --- | --- |
| `market` | `quantity` for a buy or sell, or `dollar_amount` for a buy | Omit both |
| `limit` | Whole-share `quantity` | `limit_price` |
| `stop_market` | Whole-share `quantity` | `stop_price` |
| `stop_limit` | Whole-share `quantity` | `stop_price` and `limit_price` |

Every form specifies `symbol`, `side` and `type`. Omit fields outside the
selected form. Supply positive decimal strings of up to 24 bytes and up
to six fractional digits, using digits and an optional decimal point.

The Broker requires an armed session, a policy decision and a Robinhood
review confirming customer approval, matching terms and empty order checks.
A human Broker ASK requires a fresh upstream review after the operator starts
approval. The parked request, monotonic deadline and armed authorization are
checked through the final handoff. The write also requires the same MCP
transport and session that carried the qualifying review. The captured
Robinhood interface exposes
separate review and placement operations. An upstream setting may still
change between them. The placement reply is checked for an unexpected direct
order, which the operator can find in the journal as `unexpected_direct_order`.

Use `Stream.tool_results/1` before consuming the stream to receive only
tool-result events. The Action returns the following model-facing statuses.

| Status | Meaning |
| --- | --- |
| `broker_review_required` | The original Broker ASK is parked. Inspect `Executor.parked/2` or answer through the operator dashboard. |
| `robinhood_approval_pending` | A pending proposal was confirmed. The customer answers it in Robinhood. |
| `not_armed` | Broker placement authorization was unavailable. |
| `refused` | Broker or provider refused the attempt. |
| `customer_approval_unconfirmed` | Review did not establish a matching, clean proposal-only path. |
| `proposal_terms_conflict` | The ID already belongs to different terms. |
| `proposal_identity_conflict` | The identity belongs to an ordinary Broker intent. |
| `outcome_unknown` | Submission or its result could not be established. Inspect the journal and call `Executor.reconcile/2`. |
| `duplicate` | The existing journal fence prevented another submission. |
| `existing_order` | Evidence confirmed an order. |
| `robinhood_declined` or `robinhood_approval_expired` | Reconciliation confirmed that the proposal ended without an order. |

A matching replay of an unresolved attempt returns `duplicate`. A matching
replay of a confirmed order returns `existing_order` from the local journal,
including while disconnected after restart. Reconciled declines and expiries
also replay without another write.
Missing approval identity can leave an unknown attempt fenced and unresolved.

## Reconciliation

When the executor first connects, and every five minutes after
(`:reconcile_ms`), it checks every counted group whose outcome is open
(`Raxol.Broker.Journal.unresolved/1`) against Robinhood and journals a
`resolve` record for each it settles:

| Open outcome | Read | Resolution |
| --- | --- | --- |
| `:unknown` or `crash_outcome_unknown` | every page of `get_equity_orders` (agent-initiated, since its day), matched on the `ref_id` sent | `placed` keeps counting; `absent` stops counting and frees the intent, only when every page and row identity are unambiguous, the `placing` is at least two minutes old (`:reconcile_min_age_ms`), and the review did not ask for the owner's approval |
| `:pending_approval` | `get_trade_approvals` with the `approval_ids` from the place response, 100 per call | `approved` keeps counting; `declined` or `expired` releases the cap and frees ordinary intents; marked Agent proposals retain their fence; still pending stays open |

Marked proposals with unknown results use the same approval lookup when a
consistent approval ID was recorded. An unknown proposal without that ID
remains reserved for operator investigation.

An order made from an approved proposal carries the approval id, not the
`ref_id` sent, so an unknown order whose review asked for approval is never
taken for absent: it keeps counting toward the daily cap. Only the journal's
claimant, the executor, may write a `resolve` record.
`Raxol.Broker.Executor.reconcile/2` runs it on demand. A partial failure
returns `{:error, %{resolved: results, failures: failures}}` with only
durably recorded resolutions in `results`. Orders and approvals with
ambiguous identities keep their cap and duplicate reservations. Historical
unresolved groups whose placing records lack an account stay reserved
because the broker cannot prove which account to query.

## Kill switch and dead-man switch

```elixir
# In the broker's iex session (rerun: Mix.Task.run runs a task once per VM)
Mix.Task.rerun("raxol.broker.kill")
Mix.Task.rerun("raxol.broker.beat")
```

`Raxol.Broker.Halt.kill/1` (the task, or `K` then `y` on an operator's
dashboard) journals a disarm and an arming fence, stops the strategy runners,
then lists pending approvals before scanning open agent-initiated equity
orders (one listing per open state in lifecycle order, every page). It
cancels recognized open orders and declines recognized pending approvals
with up to 16 calls in flight, each bounded (10 s by default). A bounded rescan after
decline attempts looks for orders created while approvals were settling.
Incomplete listings and every write outcome are journaled. A timed-out
cancel is recorded as `unknown`; a fresh sweep can retry it if it is still
listed. The executor does not repeat acknowledged cancels or declines,
including after restart. Check the Robinhood app for final order status.

From another shell, `mix raxol.broker.kill --journal PATH` submits an empty,
owner-checked 0600 `halt.request` to a journal whose writer lock is held.
The marker blocks ordinary placement and arming immediately. The supervised
worker polls every 100 ms and waits for a ready executor with backoff.
Submission does not confirm any cancellation. Incomplete work keeps the
marker and the journal's arming fence. After checking the reported issue
and the app, rerun `Mix.Task.rerun("raxol.broker.kill")` in the owning IEx VM
for a fresh sweep. Only a durably complete sweep clears the fence.
Unsafe marker files must be repaired from the owner's shell. Without a
running executor, the CLI records disarm and an incomplete halt. The
`--bound` override applies to a kill run from the owning VM. An incomplete
in-process sweep exits with a Mix error. A cross-shell request can exit
successfully after marker submission while cleanup is still pending.

`Raxol.Broker.Heartbeat` is the dead-man switch: with no beat within the
policy's `dead_man_timeout` (24 hours by default, `:off` to disable) it
journals `dead_man_pause` and pauses every strategy, cancelling nothing;
the next beat journals `dead_man_resume` and resumes them. The pause is
the journal's, so it holds across a runner or heartbeat restart, and only
the heartbeat may write the resume. An operator's open dashboard beats
every second (a read-only one does not); `mix raxol.broker.inspect` and
`mix raxol.broker.beat` beat once. Start it with the `:heartbeat` option of
`Raxol.Broker.Supervisor`.

## Strategies

A strategy (`Raxol.Broker.Strategy`) is a pure state machine: `init/1`
takes its parameters, `update/2` takes a feed message and returns the
intents to send, and `symbols/1` names the symbols it wants quotes for. It
never calls a tool. `Raxol.Broker.Strategy.DipBuy` is the reference: when
a symbol's last price falls `dip` (default 2%) below the highest price seen
since its last buy, it emits one limit buy in whole shares, priced at that
last price, for at most `usd` dollars.

```sh
mix raxol.broker.strategy add dip_buy --symbol F --usd 25 --dip 0.02
mix raxol.broker.strategy list
mix raxol.broker.strategy stop dip_buy-F
```

Each added strategy runs in a `Raxol.Broker.Strategy.Runner` under
`Raxol.Broker.Strategy.Supervisor`. The runner journals every intent
(`emit` record) before handing it to the executor and marks it once the
executor answers (`dispatch` record). On restart, only pending emissions
from the current New York day and no older than `:max_age_ms` (default
`300_000`) are replayed, with the same intent id. Older, future-dated or
unreadable emit timestamps are journaled dispatched as `"expired"` and
never reach the executor. Configure `:max_age_ms` and a zero-arity UTC
`:clock` through `Strategy.Supervisor`. Idempotency still prevents duplicates.

Adding and stopping are journaled. With `:strategies` configured, the broker
restores every added strategy when it starts. Stopping terminates the runner,
and any intent already handed to the executor may still complete. The task
acts on the broker running in its own VM (`iex -S mix`) when there is one
and otherwise opens the journal itself;
the journal's writer lock refuses it while the broker runs in another
process.

## Quote feed

`Raxol.Broker.Feed` polls `get_equity_quotes` through the read-only session
for its subscribers' symbols and sends each runner `{:quote, symbol,
%{last: _, bid: _, ask: _}}`. Every poll takes a grant from the shared
`Raxol.Broker.Feed.Bucket` (at most 10 in any 60 seconds by default); a
`429` or `5xx` backs off with jittered doubling from 1 s up to 5 minutes.

```elixir
children = [
  {Raxol.Broker.Supervisor,
   executor: [policy: policy, account_number: account, session: session],
   client: [],
   feed: [interval: 15_000, bucket: [limit: 10, window: 60_000]],
   strategies: []}
]
```

### Offline disarmed setup

Run this in `iex -S mix` from the package on a fresh journal path. The
Fake uses an in-process session and a separate read client without loading
operator credentials.

```elixir
alias Raxol.Broker.{Executor, Journal, Mode, PolicyFile, Supervisor}
alias Raxol.Broker.MCP.Fake
fake = Fake.start(trade_approvals: true)
{:ok, policy} = PolicyFile.new(Decimal.new("25"), Decimal.new("100"))
path = Path.join(System.tmp_dir!(), "broker-fake-#{System.unique_integer([:positive])}")
{:ok, _broker} = Supervisor.start_link(
  journal: [path: path],
  executor: [session: Fake.session(fake), account_number: "FAKE-0001", policy: policy],
  client: Fake.client_opts(fake),
  feed: [interval: 15_000], strategies: [], heartbeat: []
)
:ok = Executor.await_port(Executor, 5_000)
:ok = Journal.verify(Journal)
:disarmed = Mode.current(Journal)
```

## Decision journal

`Raxol.Broker.Journal` is a hash-chained journal at `~/.raxol/broker/journal` (or
`$RAXOL_BROKER_JOURNAL`), with directories 0700 and files 0600. Each decision is a group: the
intent, a snapshot of the context, the verdicts, the review, any approval, `placing`, and one
terminal record. `placing` is the write-ahead point: the journal prices the order and refuses one
it cannot price. Every record is synced before the call returns.

On start the journal verifies its chain. A damaged journal answers every call with
`{:error, {:journal_damaged, offset}}`. A group left open by a crash closes as
`crash_before_verdict` (no `placing`) or `crash_outcome_unknown` (it keeps counting).

An order counts toward `today_notional/2` and `orders_last_minute/2` from its `placing` record
until a `:failed` response.

The chain has no key. It detects corruption and naive edits, but not someone who can rewrite the
whole directory. A damaged journal cannot be repaired. To
recover:

1. Stop the broker and move the directory aside as evidence
   (`mv ~/.raxol/broker/journal ~/.raxol/broker/journal.damaged-<date>`).
2. Run `mix raxol.broker.replay --date <today> --journal <archived path>` to find the first broken
   offset.
3. Don't trade for 24 hours. A new journal starts with empty counters, and the daily cap is a
   rolling 24-hour window.

```sh
mix raxol.broker.replay --date 2026-10-02 [--journal PATH] [--unredacted]
```

Prints every group opened that day (UTC) in journal order: intent, context,
each rule's verdict for each policy pass, review, approval, placing, order,
and outcome. Rules before a denying rule show `pass` (they allowed or asked)
and rules after it `not run`, because the policy stops at the first DENY.
Control characters in recorded text are printed escaped, never raw. The task
reads without taking the writer lock, so it works while the broker runs, and
refuses a journal whose chain does not verify. Replay masks recognized
account numbers by default; `--unredacted` shows them. Keep either replay
private: it can include raw provider responses, order or approval IDs,
exact amounts and other account details. Use the minimized evidence export
below for sharing.

### Redacted checkpoint evidence

```sh
scripts/evidence.sh --date 2026-10-02 [--journal PATH]
```

Run the normal compile/gate first. This entry point uses `mix run --no-start
--no-compile --no-deps-check` to keep Mix's task-discovery/compiler chatter out
of JSON stdout. Only this immutable reader sets `MIX_OS_CONCURRENCY_LOCK=0`,
so a running collector's Mix build lock cannot block it; do not use that
setting for compilation or dependency changes. The human-facing
`mix raxol.broker.evidence` task is also available, but first task discovery
may print compiler output before its document.

Prints one JSON document, without starting a client, reading credentials,
opening a writer or making financial reads. Damaged/unreadable journals refuse.
Groups with recorded UTC-day activity and linked fills retain their recorded
history, including later records; this is not a day-end snapshot.

The allowlist summarizes intent, policy phase/action, review, broker ASK,
placement, proposal/order, reconciliation and fill links. Identifiers receive
consistent export-local pseudonyms. Accounts, order/approval/reference IDs,
actors, symbols, amounts, balances, raw payloads, prompts and free text never
appear as originals; pseudonyms are not stable across exports.

Intent risk classes follow `Intent.kinds/0`, including refused option/advanced
requests. This classification neither exports their parameters nor enables
unsupported execution.

`journal_integrity: VERIFIED` certifies only the stored chain. Overall result,
live transport, current broker state and genuine cursor traversal remain
`UNVERIFIED`. Missing stages and unmatched fills stay unverified/unlinked.
A proposal is not an order, ASK approval is not Robinhood app approval, and
a recorded fill does not establish a completely filled order or flat inventory.

### Disarmed macOS handoff

`scripts/handoff.py` coordinates the owner-local launchd collector transition:

```sh
uv run --locked scripts/handoff.py /absolute/private/handoff.json 2026-11-23T15:15:00Z
```

This example deadline is not trading permission. Use the absolute expiry from
a fresh owner decision; the controller never arms or changes a policy.
The owner-only JSON config contains `collector_label`, `collector_plist`,
`notifier_label`, `notifier_plist`, `collector_status`, `ready_file`, and
`command` (an argument list beginning with an absolute executable).
Control directories must be 0700, files 0600, owner-held, without unsafe or
symlinked ancestors. Use a new ready-file path for every attempt.

The inline Python environment is hash-locked in `scripts/handoff.py.lock`;
`--locked` refuses dependency drift before touching services. The deadline
must be within thirty minutes. Optional bounded budgets are
`ready_timeout_seconds` (default 600), `drain_timeout_seconds` (60) and
`recovery_timeout_seconds` (300); none extends the consent deadline.

The web dependency graph also requires Phoenix 1.8.17 for
[EEF-CVE-2026-129344](https://osv.dev/vulnerability/EEF-CVE-2026-129344) and
[EEF-CVE-2026-128361](https://osv.dev/vulnerability/EEF-CVE-2026-128361).

The collector must advertise `handoff_protocol: 1` only after installing its
SIGUSR2 handler. The controller creates an owner-only `handoff-request.json`
containing the target OS PID, nonce and deadline. A signal alone grants nothing.
The handler calls `CollectorHandoff.quiesce(directory, root)`: it admits only
a read-only root's children, suspends restart/refresh processing, refuses an
armed or non-ready/unpersisted client, then stops the client and journal.
Use a directly owned root with no external automatic restart. After a
`:quiesced` result, call `CollectorHandoff.wait_for_unload(directory)`.
It keeps the caller alive until unload, but exits non-successfully if abandoned
past the original deadline plus eleven minutes (maximum recovery plus OS margin).
Only this already-drained caller can expire; no unstored token remains.

**Only a matching acknowledgement of stopped client and closed journal permits
`launchctl bootout`.** Its finite forced-kill fallback then has no unstored token
to lose; an infinite Mac shutdown timeout is unnecessary. The OS exit watch is
registered before the request, and replacement waits for actual old-PID exit
and a fresh deadline check. Legacy collectors without this protocol refuse.
That program must exec the broker VM (no daemonization), start disarmed with
no strategy restoration, and publish its ready JSON atomically. Its environment
receives `BROKER_HANDOFF_DEADLINE`, `BROKER_HANDOFF_NONCE`, and
`BROKER_HANDOFF_READY`. Readiness requires the matching nonce/OS PID, fresh
`observed_at`, `status: running`, `mode: disarmed`, `client_status: ready`,
`executor_started: true`, `executor_port_ready: true`,
`strategies_started: false`, `baseline_verified: true`, and
`credential_persistence_pending: false`. The worker must verify these facts,
including persisted credentials; a receipt is not a substitute for verification.
The controller preflights executable/log/temp paths before stopping services.
Its `.candidate` PID artifact permits cleanup of failed isolated rehearsals.
Failure JSON includes the phase and whether system state may have changed.
Cleanup failures set `cleanup_incomplete` on the original result/error instead
of replacing readiness or a live-candidate warning; failures retain the actual
`candidate_process_id`. These require owner cleanup, not another refresher.
If interruption makes process creation uncertain before its PID is returned,
`launch_outcome_unknown: true` refuses collector restoration and restores only
alerting. This can require owner intervention even after a failed spawn; it is
safer than overlapping refreshers. Signals cannot interrupt recovery a second time.

SIGTERM/SIGHUP run bounded recovery instead of abandoning it. Exit events are
retained even while waiting for acknowledgement; an unexpectedly exited managed
collector is restarted without forcing any surviving process. If startup exits
unsuccessfully, restore one read-only collector, wait through missing/intermediate
health until its report matches launchd, then restore the notifier. A refused or
failed recovery also restores this alert-only notifier so missing collection
is not silent. Recovery remains bounded even after consent expires.
If an old or candidate process survives its bound, **do not force-stop it,
delete locks or start another refresher**. Report an owner-action incident
instead. A successfully handed-off full runtime needs its own monitoring;
the collector-only notifier stays unloaded. No live handoff is authorized
merely by installing this tool.

macOS lifecycle regression: prebuild `MIX_ENV=test` with the chosen toolchain,
export its `MIX_BUILD_PATH` (and `RAXOL_PATH` only if using an override), then run
`python3 -m pytest scripts/test_handoff.py -q` with the locked runtime dependencies
and pytest available. Missing build/toolchain prerequisites skip explicitly.
The tests use disposable launchd jobs, isolated journals and the real MCP.Fake;
no live credentials. Child controllers and candidates are cleaned on failure too.

## Fake server

`Raxol.Broker.MCP.Fake` is Robinhood's MCP server running in process, for tests, dry runs and
backtests. It needs no account and opens no socket.

```elixir
fake =
  Raxol.Broker.MCP.Fake.start(
    quotes: %{"AAPL" => "125.00"},
    reject: ["GME"],
    order_states: ["queued", "confirmed", "filled"],
    faults: [{"place_equity_order", {:http, 429}}]
  )

children = [
  {Raxol.Broker.Supervisor,
   executor: [session: Raxol.Broker.MCP.Fake.session(fake), account_number: "FAKE-0001", policy: policy]}
]
```

`Fake.client_opts/2` gives a read-only session a synthetic credential that can never refresh, so a
dry run never reads your stored credential.

## Tool catalog

`Raxol.Broker.Tools.Catalog` classifies each tool in `priv/robinhood/tools_list.json` as `:read`,
`:review`, `:write` (an explicit allowlist) or `:unknown`. A tool missing from the capture, or a
review or write tool whose schema changed on the live server, is `:unknown` and refused. Read tools
are generated as typed functions (`Raxol.Broker.Tools.MarketData.get_equity_quotes/2`, and others).

To refresh the capture:

```elixir
{:ok, result} = Raxol.Broker.Tools.MarketData.get_equity_quotes(session, %{"symbols" => ["AAPL"]})
```

Option-order reads accept `state_group: "open" | "closed"` and
`updated_at_gte` (inclusive UTC timestamp/date) alongside the existing filters.
Use the open group to include orders with pending cancellation; `pending_cancelled`
is a result state, not a supported single-state filter. These are read filters,
not permission to place, cancel or otherwise execute option orders.

The reviewed history guide documents a 5,000-bar cap for explicit intervals.
The option place/review capability descriptions are vendor metadata, not a
broker execution adapter: their workflow guidance cannot bypass local review,
approval or mode gates, and option execution remains unsupported.

Description changes inside `inputSchema` still count as order-tool drift; do not
strip them to get past a refusal. The latest reviewed capture clarifies that
per-order buying power can be below the displayed account figure, and a sell
must fit `shares_available_for_sells`, not total position quantity. Its option
closing-order guidance does not authorize automatic cancellation or an option
adapter. The technical-indicator period guide allows 2–500 bars, or 1–500 for
momentum, roc, atr, keltner_channels and supertrend. These are vendor hints, not
new local validation. Generated readers are unchanged because property
descriptions are not rendered. No argument type, required field or annotation changed.

To refresh the capture from a signed-in account:

1. Capture, then list what the new capture changes for the order tools:

   ```sh
   mix raxol.broker.capture_tools
   git show HEAD:packages/raxol_broker/priv/robinhood/tools_list.json > /tmp/previous_tools_list.json
   mix run --no-start -e '
     alias Raxol.Broker.Tools.Catalog
     previous = "/tmp/previous_tools_list.json" |> File.read!() |> Jason.decode!() |> Map.fetch!("tools")
     session = Catalog.reconcile(previous)
     IO.inspect(Enum.frequencies(Map.values(Catalog.static())), label: "classes")
     changed = for {name, class} <- Catalog.static(), class in [:review, :write], session[name] != class, do: name
     IO.inspect(Enum.sort(changed), label: "new or changed order tools")
   '
   ```

   A tool on the second line is new, or its `inputSchema` or `annotations`
   changed. Live sessions were refusing a changed one as drifted, and
   committing the capture is what accepts it again. Read its new text against
   `Raxol.Broker.Executor.Review` and `Raxol.Broker.Executor.Place` first, and
   name it in the CHANGELOG.
2. Regenerate the read modules, and check which module each new function
   landed in. One in `MarketData` that is not market data needs a term in the
   families of `Raxol.Broker.Tools.Generator`.

   ```sh
   mix raxol.broker.gen.tools          # --check fails if the checked-in modules are stale
   ```

3. Update the pinned `:write` and `:review` lists in
   `test/raxol/broker/tools/catalog_test.exs`. Editing them is the sign-off
   that a new order tool is meant to be one.
4. Update the counts below from the `classes` line, and the CHANGELOG.

The checked-in capture contains 87 tools; see its provenance for the exact
capture timestamp. There are 57 reads, four reviews, 11 writes and 15 unknowns.
The reviews are `review_equity_order`, `review_option_order`,
`review_advanced_order` and `preview_crypto_order`. Writes are allowlisted equity,
option, crypto and advanced `place_*`/`cancel_*` tool-name shapes, alert create/update,
and `decline_trade_approval`. Classification is not an execution adapter: the
order/cancel adapters are equity-only. Unknown tools remain refused.

## Robinhood sign-in

```elixir
:ok = Raxol.Broker.Login.run()
{:ok, session} = Raxol.Broker.MCP.Client.start_link([])
{:ok, result} = Raxol.Broker.MCP.Client.call(session, "get_accounts", %{})
```

`Login.run/1` uses pinned endpoints, dynamic client registration, PKCE, and `state` and `iss`
checks on a `127.0.0.1` callback. `Raxol.Broker.CredentialStore` writes the credential as an
AES-256-GCM envelope to `~/.raxol/broker/robinhood.credential`. The key is kept in 1Password when
`op` is installed, otherwise in the macOS keychain. On any other system the store refuses to write.
Any process running as the same user can read the keychain item without a prompt: the keychain
protects copies of `~/.raxol` that leave the machine, not the running account.

`Raxol.Broker.MCP.Client` is the only path to the server. It refreshes the token before it expires,
and on a 401 refreshes once and retries once. It calls only tools that Robinhood marks read-only.
