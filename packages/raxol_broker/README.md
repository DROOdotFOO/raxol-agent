# Raxol Broker

A guarded order path from Raxol to Robinhood's agent MCP server: written
limits checked in code before and after Robinhood's own review, explicit
arming, a hash-chained journal of every decision, strategy runners, ASK
approvals in the terminal, LiveView and SSH, and kill and dead-man
switches. Equity orders only. The package is pre-alpha and has not yet
traded real money; a read-only session and the policy tooling work on
their own.

## Quick start

Limits come first: nothing stores a credential before the policy file
loads. Run these from your project, in this order.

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

5. Start the broker in `iex -S mix` (see "Quote feed" for the
   `Raxol.Broker.Supervisor` children) and open the dashboard with
   `Raxol.run(Raxol.Broker.Dashboard)`. Expect `mode: DISARMED` and the
   strategy `running`; its intents are journaled as dry run and nothing is
   sent.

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

- Review is mandatory. `Executor.Place` is the only module that names an order tool, and it
  requires an HMAC review receipt under a key held only in the executor process. This covers
  public API paths only: code in the same VM that deliberately writes the executor's private
  state (`Process.put`, `:sys.replace_state`) can bypass it.
- Any review warning, or a review it cannot read, turns allow into ask.
- Orders are idempotent per intent id, and each place call carries a `ref_id` derived from it. Give
  intents a stable `:id`.
- The executor fails closed: a journal error before `placing`, a review error or an unsupported
  order kind means no order. A place call that times out is journaled `:unknown` and keeps
  counting toward the caps.
- While the MCP session is down, the executor stays up, refuses with
  `{:error, :port_not_ready}` and reconnects with backoff.
- One executor per journal. A restart closes any group left open.
- Only equity orders and cancels are mapped. Other order kinds return
  `{:error, {:no_adapter, kind}}`.
- Disarmed intents are journaled as dry runs and stop before review. The executor
  checks arming again before placing, including cancels. Only human intents may cancel.
- A `mode: :dry_run` session must have `sandbox: true` and point outside
  `robinhood.com`. A `mode: :live` session can use the stored Robinhood credential.
- Review alerts from `data.order_checks` become warnings and require approval.
- The executor connects only when `get_accounts` identifies its configured account as the
  agentic account. Arming checks the pin again.
- A refresh grant refusal disarms the broker. After signing in again, arm it explicitly.

## Arming

```sh
mix raxol.broker.connect --account NUMBER   # policy file first, then sign-in, pin and drift report
mix raxol.broker.inspect --sample "buy F 1 @ 12.25"
mix raxol.broker.arm --account NUMBER       # checks, then type ARM
mix raxol.broker.disarm
```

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

Only an operator may answer or kill, and the operator is what the
approval's `by` and the kill's trigger record. The terminal's operator is
`terminal:<OS user>`. An SSH session's comes from the server's
`:tenant_opts` for the authenticated user. LiveView and headless sessions
are read-only: `Raxol.LiveView.TEALive` passes no per-user options, so
nothing ties a browser to a person.

```elixir
Raxol.run(Raxol.Broker.Dashboard)                                    # terminal, in the broker's VM
use Raxol.LiveView.TEALive, app_module: Raxol.Broker.Dashboard      # LiveView, read-only
Raxol.SSH.serve(Raxol.Broker.Dashboard,
  port: 2222,
  authorized_keys_dir: dir,
  tenant_opts: fn user -> {:ok, [dashboard: [operator: "ssh:" <> user]]} end
)
```

The dashboard reads the processes registered under their default names;
`config :raxol_broker, Raxol.Broker.Dashboard, executor: ..., journal: ...`
names others.

## Reconciliation

When the executor first connects, and every five minutes after
(`:reconcile_ms`), it checks every counted group whose outcome is open
(`Raxol.Broker.Journal.unresolved/1`) against Robinhood and journals a
`resolve` record for each it settles:

| Open outcome | Read | Resolution |
| --- | --- | --- |
| `:unknown` or `crash_outcome_unknown` | every page of `get_equity_orders` (agent-initiated, since its day), matched on the `ref_id` sent | `placed` keeps counting; `absent` stops counting and frees the intent, only when every page was read, the `placing` is at least two minutes old (`:reconcile_min_age_ms`), and the review did not ask for the owner's approval |
| `:pending_approval` | `get_trade_approvals` with the `approval_ids` from the place response, 100 per call | `approved` keeps counting; `declined` or `expired` releases the cap and frees the intent; still pending stays open |

An order made from an approved proposal carries the approval id, not the
`ref_id` sent, so an unknown order whose review asked for approval is never
taken for absent: it keeps counting toward the daily cap. Only the journal's
claimant, the executor, may write a `resolve` record.
`Raxol.Broker.Executor.reconcile/2` runs it on demand.

## Kill switch and dead-man switch

```elixir
# In the broker's iex session (rerun: Mix.Task.run runs a task once per VM)
Mix.Task.rerun("raxol.broker.kill")
Mix.Task.rerun("raxol.broker.beat")
```

`Raxol.Broker.Halt.kill/1` (the task, or `K` then `y` on an operator's
dashboard) disarms, stops every strategy runner, lists the account's open
agent-initiated equity orders (`get_equity_orders`, `agent_initiated:
true`, one listing per open state in lifecycle order, every page) and its
pending trade approvals (`get_trade_approvals`, every page), then cancels
each order and declines each approval through the executor, all in
parallel, each call bounded (10 s by default), and journals a `halt`
record naming the trigger and how each one ended. A cancel past the bound
is journaled `unknown` with `:timeout` and reported; nothing is retried,
but every kill uses its own intent ids, so running it again sends that
cancel again. A listing that fails is reported as incomplete, and the
orders that were read are still cancelled. `decline_trade_approval` is on
the catalog's write allowlist and is reachable only through
`Raxol.Broker.Executor.Place`. The baseline kill-to-all-cancelled latency
against the Fake is in `bench/kill_latency.md`.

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
executor answers (`dispatch` record). A runner that restarts re-sends each
intent it emitted and never saw answered, with the same intent id, so the
executor's idempotency check and the `ref_id` derived from that id keep it
to one order.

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
refuses a journal whose chain does not verify. Account numbers, wherever
they appear in recorded responses, print as `[account]` so a replay can be
shared; `--unredacted` prints them.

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

1. `mix raxol.broker.capture_tools`, then review every new or changed review or write tool against
   `Executor.Review` and `Executor.Place`.
2. `mix raxol.broker.gen.tools` (`--check` fails when the generated modules are stale).
3. Update the pinned `:write` and `:review` lists in `test/raxol/broker/tools/catalog_test.exs`,
   and the CHANGELOG.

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
