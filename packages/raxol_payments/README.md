# Raxol Payments

Payment rails for Raxol agents: x402 and MPP auto-pay, Permit2, Xochi cross-chain intents,
stealth addresses, ZKSAR attestations, Xochi Mandate delegation, and per-request, session and
lifetime spending limits. The design is in
[Agentic Commerce](https://github.com/DROOdotFOO/raxol-agent/blob/main/docs/features/AGENTIC_COMMERCE.md).

## Install

```elixir
{:raxol_payments, "~> 0.4"}
```

0.3 requires `raxol_agent` 3.0 and `raxol_core` 2.8.

## Quick start

```elixir
alias Raxol.Payments.{Router, SpendingPolicy, Req.AgentPlugin}

Router.select(cross_chain: true)  # => :xochi
Router.select(privacy: :stealth)  # => :xochi
Router.select()                   # => :x402

# A SpendingPolicy is required.
plugin = AgentPlugin.auto_pay(
  wallet: Raxol.Payments.Wallets.Env,
  ledger: ledger_pid,
  policy: SpendingPolicy.dev(),
  agent_id: :my_agent
)
```

## Modules

- `Protocol` with `Protocols.{X402, MPP, Xochi, Permit2}`: detection and signing.
- `Wallet` with `Wallets.Env` (refuses to load in production without opt-in) and `Wallets.Op`
  (1Password).
- `Router`: protocol selection from chain, privacy and trust score.
- `SpendingPolicy`, `Ledger`, `Actions.SpendGate`: atomic, fail-closed spending limits.
- `Zksar`, `Zksar.TrustScore`, `PrivacyTier`: attestation verification and the tier it unlocks.
- `Xochi.Stealth`: ERC-5564/6538 stealth addresses.
- `Mandate`, `Mandate.Store`, `Req.Mandate`: Xochi delegation envelopes.
- `Pxe.Client`: Aztec PXE JSON-RPC client.
- `Checkpoint.{ETS, ContextStore}`: crash recovery for cross-chain dispatch.

## Relay (Tron) funding

`Actions.Payments.ExecuteRelayTransfer` funds an EVM-to-Tron transfer in one of three ways:

- gasless: a signed Permit2 `gasless` block that the solver pulls. The solver serves it only with
  `RELAY_GASLESS_PULL_ENABLED=true`.
- broadcast: an on-chain transfer to `deposit_address` by the `:broadcaster` in context.
- external: the deposit address is returned for another wallet to fund.

## Examples

[`examples/`](https://github.com/DROOdotFOO/raxol-agent/blob/main/packages/raxol_payments/examples/README.md)
runs from `preflight.exs` (local echo server, no funds) to
`crosschain_stealth_payment.exs` (in-process Xochi simulation, no funds) to
`scripts/run_live_gates.sh` at the repository root (live settlement with real funds).

## Peer ramps

`Raxol.Payments.Ramps.discover/2` and `preview/4` accept a validated snake_case
`ramp/1` intent and trusted runtime context. The `payment_discover_ramps` and
`payment_preview_ramp` actions expose these through `context.ramps`; tool input
cannot set the provider, transport, browser readiness, or wallet configuration.
Amounts remain canonical atomic strings. The packaged canonical schema and
cross-runtime vectors are pinned in `test/fixtures/ramp/README.md`.

The initial adapter supports direct USD/Base USDC onramps. It queries Peer's
public Curator v3 best-by-platform API for each discovery and preview. Offers
apply to the exact requested amount; preview requotes and rejects changed prices,
fees, rails or requirements. HTTP Date must be within 30 seconds, Age must be
zero/absent, and quote expiry must be within five minutes. Missing/malformed/stale
responses fail closed, and no raw response or provider error reaches action
results. Fractional fiat cents are rejected without rounding.

Trusted runtime context requires `:user` and `:orchestrator` public addresses
(the orchestrator must be obtained from the reviewed Peer deployment), plus
`:interaction_ready` only after the user's browser extension, origin connection,
and required payment-account enrollment have been checked. The `:ready_rails` list
contains only the rail names for which those checks succeeded. None of these checks
are inferred from an LLM request. `:req_options` injects Req transport for tests.

Onramp recovery binds the finalized signal to the approved quote and a
five-minute approval window. The trusted runtime supplies the same private,
principal-scoped checkpoint store for preview, approval, and recovery. The
public actions expose the quote summary and the user wallet owns all signatures.
Approval also requires a spending `:policy`, `:ledger` and stable `:agent_id`
for per-request, session and lifetime limits. Keep the same ledger principal
when restarting an interrupted caller. The bundled ETS ledger loses its
accounting history when the ledger process or VM restarts.

See the [Peer and Xochi composition guide](https://github.com/DROOdotFOO/raxol-agent/blob/main/docs/ramp-composition.md)
for independent leg approvals and recovery.

A `SIGNALED` intent cannot establish whether a later payment, proof, or
submission widget stage ran when its response was lost. Such an operation
stays `in_doubt` with status-only recovery until independent evidence resolves
it. Recovery never re-executes the interrupted stage.

Run deterministic coverage with `mix test test/raxol/payments/ramp`. A network
check is excluded by default and requires an explicit opt-in:

```sh
PEER_USER_ADDRESS=0x... PEER_ORCHESTRATOR_ADDRESS=0x... \
PEER_INTERACTION_READY=true PEER_READY_RAILS=wise \
mix test --only live_peer test/raxol/payments/ramp/live_peer_test.exs
```

The current host's public probe returned HTTP 400. The positive fixture is
synthetic SDK-shaped data, not a successful live recording; live availability
must be demonstrated before release.
