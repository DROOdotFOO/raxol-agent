# Raxol Payments

Payment rails for Raxol agents: x402 and MPP auto-pay, Permit2, Xochi cross-chain intents,
stealth addresses, ZKSAR attestations, Xochi Mandate delegation, and per-request, session and
lifetime spending limits. The design is in
[Agentic Commerce](https://github.com/DROOdotFOO/raxol-agent/blob/main/docs/features/AGENTIC_COMMERCE.md).

## Install

```elixir
{:raxol_payments, "~> 0.3.0"}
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

## Wallet funding previews

Wallet funding previews require a source checkout of `main`. Hex release 0.3.0
does not include this feature.

Call `Raxol.Payments.preview_wallet_funding/3` with `:trustware` for the
optional Trustware REST estimate or `:xochi` for the public Xochi comparison
preview. Both take a `Raxol.Payments.FundingPreview.Request` with the exact
source and destination chain IDs, token identifiers, wallet addresses and
source amount in atomic units. The Xochi comparison takes integer chain IDs,
EVM-form addresses, a positive canonical uint256 amount string, and 1–500 bps
slippage (100 by default). The Worker ingress accepts up to 5000 bps. This
comparison uses the pinned Riddler solver's 500 bps ceiling. Trustware
receives slippage as a percentage with a provider-dependent ceiling and a
documented default of 1% when omitted.

The trusted transport receives Req options for one POST. It owns HTTPS, base
URL, credentials, exception and logging policy, and must honor the supplied
path and retry and redirect flags. Use a provider-scoped plain Req client.
Trustware uses `https://api.trustware.io` with a server-held `X-API-Key`
and screens both addresses. Xochi's public preview uses `https://api.xochi.fi`.

The result carries expected and minimum output in atomic units and term evidence.
`:response_echo` means the provider returned a matching term. `:request_only`
means the term comes from the request alone. The minimum is provider-reported
and indicative. Slippage is a request control.
Xochi expiry must be after the observation time. In `preview_wallet_funding/4`,
`observed_at:` overrides the observation time and labels the result as a replay.
The supplied transport still runs. Trustware has
unknown freshness and supplies no documented expiry. Xochi can report a
structured decline, including a provider-reported minimum input in USD or an
observed maximum order size on a `no_liquidity` decline. These size hints
describe that observation. The adapter sends one request with the original amount.
Trustware rejections preserve the HTTP status.

Trustware itemized fees retain their own chain and token metadata. Xochi's
`fee_denomination` applies only to its itemized breakdown and reflects the
Worker's assertion. The validated `fees` projection requires complete
itemization, a known denomination and a total at least as large as the four
token components combined. The provider minimum can account for the difference.
`advisory_fees` holds standalone Xochi fee fields and valid observations from
partial or unknown-unit breakdowns. A total below the component sum drops the
breakdown while the payout preview remains usable. Keep reported output, aggregate
fees, line items and cost indicators separate for comparison. Their inclusion
can overlap, so adding them can double-count costs.

The [focused tests](test/raxol/payments/funding_preview_test.exs) show the typed
request and in-process Req transport for both providers. They replay the
[synthetic corridor fixture](test/fixtures/funding_preview/synthetic.json)
and a separate
[published documentation example](test/fixtures/funding_preview/published_trustware.json).
The pinned Xochi origin-registry check found no collectible Arbitrum ARB origin.
The Xochi ARB refusal in the test is a separate mock.
The command assumes cached locked dependencies and Linux user/network
namespace support.

```sh
cd packages/raxol_payments
mkdir -p _build/funding-preview-tmp
unshare -Urn env TMPDIR="$PWD/_build/funding-preview-tmp" ERL_FLAGS="+S 6" HEX_OFFLINE=1 \
  mix test test/raxol/payments/funding_preview_test.exs
```

Riddler must supply independent evidence of an admitted route, liquidity at the
requested size, a safe pool and a supported Xochi ramp pair before the caller
can rely on the corridor. Verified wallet delivery is a separate step. Any
later trade needs a fresh Xochi quote and authorization.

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

Peer ramps require a source checkout of `main`. Hex release 0.3.0
does not include this feature.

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
zero/absent, and the provider quote expiry must be in the future. Offers and
previews expire at the earlier of the provider expiry and five minutes after the
fresh local observation. Deadlines are expressed in UTC and truncated beyond
microsecond precision. A fresh requote has its own observation window. An
existing preview keeps its original deadline on approval or replay. Missing,
malformed or stale responses fail closed, and no raw response or provider error
reaches action results. Fractional fiat cents are rejected without rounding.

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
Approval requires a spending `:policy`, a `:ledger`, and the same stable
`:agent_id` and authenticated `:user` on retries. The trusted `:on_confirm`
callback asks for consent even below the policy threshold. Onramp checks the
fiat amount as USD-equivalent USDC against the policy for the `peer` domain,
so a domain allowlist must admit `peer`. The ledger reserves once before initial
signaling. Session spend uses a rolling time window. Lifetime spend uses all
restored history for the same agent.

First widget handoff requires a validated V3 exact-fiat preview. The adapter
checks that the gross signal amount equals the floor of the wire fiat amount
times 10^18 divided by the quoted conversion rate. Exact-token and historical
quotes remain available for inspection. The payable fiat for exact-token quotes
cannot be bound before the widget starts.

`Ramps.run/3` and `Ramps.status/2` can return `{:error, :fresh_quote_required}`
for an inspection-only preview or a historical approval that never dispatched.
Obtain a new exact-fiat preview, verify the expected net USDC and the deadline,
and obtain fresh consent for the new operation. Already-started operations
continue through status reconciliation.

`Ramps.status/2` releases an indexed debit when the checkpoint proves the
widget was never called. For a current, validated pre-dispatch approval it
returns `{:error, :approval_required}`, and repeating the exact `Ramps.run/3`
approval can reuse that consent. On expiry it returns `{:error, :quote_expired}`
and closes the old approval. Obtain a fresh preview and consent. An uncertain
widget call requires status reconciliation. Completion keeps the debit and
retires its release reference.

### Durable Peer spending limits

Production Peer approvals and built-in composed Xochi spends require a
provisioned ledger journal. Provision a new private directory with
`Raxol.Payments.Ledger.provision(path, historical_debits)`. Use an empty list
only for accounts with no earlier spend. Existing accounts require
authoritative historical debit entries, including any unresolved spend
conservatively carried forward. Reconcile ambiguous legacy debits before
migration. Quotes and checkpoints cannot reconstruct an old unindexed debit.

Pin the returned identity in application config as
`config :raxol_payments, :peer_ledger_id, identity`. Start the supervised
`Raxol.Payments.Ledger` with `journal: {path, identity}` and use the same path,
identity and account keys after restart. The journal stores debits and indexed
releases before acknowledging them. Missing, unreadable or mismatched history
blocks production admission. Keep the journal on private persistent storage
with a single VM writer and retain durable, principal-scoped checkpoints for
active operations. Restore damaged or lost storage only from authoritative
history. The default development ledger is in-memory and its totals last only
as long as that ledger process.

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
