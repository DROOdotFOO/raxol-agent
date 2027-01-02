# Changelog

All notable changes to `raxol_earn` are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.2.0] - unreleased

First release. Elixir/OTP-native Agent Commerce Protocol seller and buyer for
the Virtuals marketplace, on the v2 hook/event model. Published from the
package formerly named `raxol_acp`; neither name has been on Hex before, so
0.2.0 is the first public version and there is no 0.1.x upgrade path.

### Added

- The Privy signer sidecar and the BEAM authenticate each other on every
  request (`SignerSidecar.Envelope`): signed requests with a 30s window and
  replay protection, and responses bound to the request and the sidecar's
  wallet. Its URL must be loopback unless `RAXOL_ACP_SIDECAR_ALLOW_REMOTE=1`.
- The ACP SSE transport folds CR and CRLF line endings, and drops an event
  larger than `:max_sse_buffer_bytes` instead of closing the stream.

- `ProviderAdapter.JSONRPC.new/1` derives the address under
  `Secret.with_revealed/2` and raises `ArgumentError` "private_key is not a
  valid secp256k1 key" for a key the curve refuses (was a `MatchError`).
- `mix raxol_earn.order` keeps `ORDER_XOCHI_TOKEN` and the RPC URLs wrapped
  in its run config, which a `FunctionClauseError` in the task would print.
- `ProviderAdapter.SCA.new/1` keeps `wallet_opts`' string `:bundler_url`
  and `:paymaster_url` wrapped (they embed the bundler's API key) and
  reveals them per call; a `{:system, var}` value is passed on as is.
- `Xochi.SolverAgent` hides its provider and Xochi config from
  `:sys.get_status` and crash reports (`format_status/1`).
- The console bench runs a buyer-supplied agent package without credentials
  in its environment (`Raxol.Agent.ChildEnv`): raxol's own secrets,
  `RAXOL_ACP_AGENT_PRIVATE_KEY` and `XOCHI_AUTH_TOKEN` included, plus every
  credential-named variable and RPC URL; it used to inherit the node's whole
  environment.
- `Raxol.Earn.Auth` keeps its bearer JWT out of `Inspect` and
  `:sys.get_status`; the provider adapters keep RPC URLs
  `Raxol.Agent.Secret`-wrapped; the solver, settler and seller queue wrap the
  Xochi member token. `Raxol.Earn.Secret` delegates to `Raxol.Agent.Secret`
  (deprecated).
- Requires `raxol_payments ~> 0.4`, `raxol_agent ~> 3.2` and `raxol_core ~> 2.9`.
- **Job session**: `Raxol.Earn.JobSession` plus
  `JobSession.{Registry, Supervisor, Status, Provider, HandlerSeam, Client, Tools}`.
  One supervised process per active job, registered by `{chain_id, job_id}`.
  A pure state machine over `:open -> :budget_set -> :funded -> :submitted ->
  :completed`, plus `:rejected` and `:expired`, with a chronological entry log,
  subscriber notifications, and a `[:raxol, :earn, :job_session, :transition]`
  telemetry event. `JobSession.Provider` is the seller-side driver: it invokes
  the offering handler, writes the on-chain hook call, then mirrors status via
  `apply_event/3`. The write is the commit point on purpose: a failed write
  leaves the session untouched.
- **Offerings**: `use Raxol.Earn.Offering` plus `Offering.{Handler, Registry}`,
  which registers a Job Offering on Virtuals. `mix earn.register_offering`
  emits the marketplace document.
- **On-chain writes**: `Raxol.Earn.HookClient` against `AgenticCommerceV3`
  through an injected `Raxol.Earn.ProviderAdapter`: `SCA` (sponsored
  ERC-4337 UserOps), `JSONRPC` (EOA, nonces serialized through `NonceServer`),
  `Privy` (signer sidecar), or `Mock`. `Raxol.Earn.Onchain.{RPC, Transaction, RLP}`
  are the EIP-1559 wire layer; ABIs are vendored under `priv/abi/` and verified
  Base addresses live in `Raxol.Earn.Chain`.
- **Relay deposit broadcaster**: `Raxol.Earn.Relay.OnchainBroadcaster`
  implements `Raxol.Payments.Relay.Broadcaster` with an ERC-20 `transfer` to
  the deposit address through a `ProviderAdapter`. A missing provider or a bad
  amount is `{:error, {:not_sent, reason}}`, so `ExecuteRelayTransfer`
  releases the spend; a provider error may follow submission and is returned
  as is, which leaves the deposit in doubt.
- **SCA wallet**: `Raxol.Earn.Wallet.SCA`, an ERC-4337 v0.7 / Alchemy Modular
  Account v2 stack (UserOp, bundler, paymaster, counterfactual CREATE2
  provisioning, session keys), self-deploying on the first transaction.
- **Seller runtime**: `Raxol.Earn.Seller.{Runtime, Queue, Supervisor, Resync}`
  with `Backend.{InMemory, WebSocket}`; the WebSocket backend speaks Socket.IO
  v4 / Engine.IO over `Mint.WebSocket`.
- **Buyer runtime**: `Raxol.Earn.Buyer.{Planner, Queue, Runtime, Resync,
  Supervisor}`. `Planner.buy/1` reserves budget, writes `createJob`, resolves
  the job id through the `JobIdResolver` seam (`Receipt` or `Mock`), and drives
  fund -> evaluate -> complete. Opt-in via `buyer_enabled: true`; the spend
  gate fails closed in production with no policy.
- **Crash recovery**: `JobSession.Provider` pins the encoded deliverable and
  its keccak in a `Raxol.Payments.Checkpoint` store before signing, and
  `Seller.Resync` drains `get_active_jobs` on boot and reconnect to re-drive
  interrupted jobs through the queue's idempotent dispatch. The guarantee is
  exactly-once-effective, at-least-once-attempted: one deliverable hash can
  exist per job, and a sign-then-crash replay resubmits that same hash, which
  the contract's phase guard reverts. Enable with `require_checkpoint: true`.
- **Xochi transfer offering** (`Raxol.Earn.Xochi.TransferOffering`): a pure
  storefront for cross-chain stablecoin transfers. The buyer quotes and signs
  the Xochi intent itself and puts the signed bundle in the job requirement;
  `Xochi.Settler` relays it on delivery. raxol never signs for or holds the
  transfer funds; the ACP budget is only the storefront fee (`:fee_bps`).
- **Launch liquidity gate**: `handle_request/2` accepts a job only for a
  corridor it can settle now, so a customer is refused before escrow rather
  than after a failed settlement. Backed by the live capability matrix,
  `:destination_caps`, `:closed_origins`, and a rolling aggregate reservation
  in `Xochi.CapacityLedger` (opt-in via `capacity_gate_enabled: true`).
  `mix raxol_earn.derive_caps` derives the config from the solver's on-chain
  balances; `Xochi.CapacityRefresher` keeps it current.
- **Console agent offering** (`Raxol.Earn.Console.AgentOffering`,
  `custom_console_agent`): sells a validated, deployment-ready Virtuals Console
  agent package as a plain job (`requiredFunds: false`). The deliverable is a
  `soul.md` + `tasks.json` package for Hermes or OpenClaw, statically validated
  and by default bench-validated on the real open-source runtime with the
  transcript shipped as evidence.
- **`Raxol.Earn.Auth`**: mints the Virtuals API JWT at boot from an EIP-712
  signature over the same provider adapter, so there is no separate API
  credential to manage.
- **Operator tasks**: `mix earn.register_offering`, `mix raxol_earn.order`,
  `mix raxol_earn.rebalance`, `mix raxol_earn.derive_caps`, and
  `mix raxol_earn.bench` (drives synthetic jobs through the seller stack).
- **Money-path telemetry** (ADR-0036) across the hook client, settlement, and
  spend-reporting paths.

### Changed

- Requires `raxol_mcp ~> 2.9 and >= 2.9.2` (was `~> 2.8`), still `runtime: false`. raxol_mcp 2.9.2
  lets a tool's error struct supply its own result text
  (`Raxol.MCP.ErrorText`), answers an oversized POST body on the SSE
  transport with 413, and has the stdio transport refuse a line over
  `:max_line_bytes` (default 8_000_000) with one JSON-RPC error.
  The lock moves `raxol`, `raxol_core`, `raxol_mcp` and `raxol_terminal` to
  2.9.2, and `raxol_liveview`, `raxol_plugin` and `raxol_sensor` to 2.9.0,
  which `raxol` 2.9.2 requires.
- **The v1 memo model is retired.** `ContractClient` / `ACPSimple` and the
  `:acp_version` switch are gone; the v2 hook/event model
  (`JobSession` + `HookClient` -> `AgenticCommerceV3`) is the only runtime.
  See `MIGRATION_V2.md`.
- **The corridor gate never fills a non-USD stablecoin.** EURC, EURe and ZCHF
  are now registered for scaling (ADR-0040), and they stay unfillable on both
  paths: under `Capabilities.fallback/0`, and when Xochi's live capability
  matrix lists them (it lists EURe), including with the stablecoin corridor
  allowlist off. They reject as `{:unsupported_src_token, _, _}` /
  `{:unsupported_dst_token, _, _}`.
- **The Xochi settler polls only an intent it owns.** The atomically acquired
  dispatch checkpoint fingerprints the exact signed bundle and binds its intent
  to the executing principal and API origin. A 409 or completed/claimed 400 is
  a clean rejection for this writer: it never polls that intent or presents a
  token left by another writer.
- The owner read token (xochi#563) is sent only in the request header. It never
  enters the deliverable, error, or replay checkpoint: a `Secret`-wrapped value
  lives in a separate private record keyed by API origin, executing principal,
  and intent id. Terminal results are committed before token deletion and remain
  replayable for 24 hours; read tokens expire after one hour. Failed, expired,
  and refunded results delete their token as well.
- Once execute submission starts, reset, malformed response, and 5xx outcomes
  remain in doubt and are polled under the owned signed intent id. A 404 at or
  after the signed deadline resolves that ambiguity as never dispatched and
  releases the state. Invalid configuration and transport setup failures proven
  to happen before send delete the dispatch checkpoint immediately.
- A completed anonymous view with no settlement transaction hash fails with
  `{:error, {:settlement_tx_hash_unavailable, intent_id}}`. An anonymous
  (`legs_withheld`) answer remains non-terminal and retains the token for a
  later owner-view poll.

### Security

- Requires `decimal ~> 3.1.2 or ~> 3.2 and >= 3.2.1` (was `~> 3.1 and >=
  3.1.2`): the same range without 3.2.0, the one release with CVE-2026-137152
  (`Decimal.parse/1` raises `SystemLimitError` and burns CPU on a long run of
  fraction zeros).
- Requires `decimal >= 3.1.2` (was `~> 3.0`) for CVE-2026-97853: below 3.1.2,
  `Decimal.round/3` allocates in proportion to its `places` argument.
- Requires `decimal ~> 3.0` (was `~> 2.0`) for EEF-CVE-2026-32686 (unbounded
  exponent DoS). Decimal 3 defaults to the decimal128 context: precision 34
  (was 28), `emax: 6_144` / `emin: -6_143` with over/underflow signalled, and
  string parses reject more than 34 digits or an exponent past 6_144.

### Notes

- Pre-alpha. The public surface is unstable inside 0.x.
- Requires `raxol_payments` for wallet signing and Xochi settlement.
  `raxol_mcp` is a compile-time-only dependency for widget-tree-derived
  offering manifests.
- Going live is an operator procedure, not a library call: see `RUNBOOK.md`
  for the Base Sepolia dry-run and the mainnet promotion.
