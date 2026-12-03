# Composing Peer and Xochi legs

`Raxol.Payments.Ramp.Composition` coordinates the existing `Ramps` and Xochi
execute/poll APIs. The host supplies a trusted plan, a principal-scoped durable
checkpoint store, and independent `peer_context`, `peer_approval`, and
`xochi_context` maps. Never put Peer credentials, identity, payment handles,
proof/session material, provider order handles or raw responses in these maps.

Call `Composition.create(id, plan, context)` with these plan fields:

- `direction`: `"onramp"` or `"offramp"`.
- `peer_operation`: the operation ID from the Peer preview. Onramp previews use
  the widget-facing operation ID issued by the Peer adapter. Offramp previews generate
  a maker operation ID locally.
- `recipient`: connected wallet address and Peer intent recipient.
- `atomic`, `decimals`: canonical positive atomic string and registered source
  decimals for the independent Xochi route.
- `peer_atomic`: Base USDC amount from the Peer preview (`receive` for onramp,
  `pay` for offramp).
- `route`: existing Xochi parameters `from_chain_id`, `to_chain_id`, `from_token`,
  `to_token`, `settlement`, and optional `recipient_address`,
  `recipient_meta_address`, `min_to_amount`, `slippage_bps`.

The Peer context contains the single-leg `Ramp.Preview` and `Ramp.Intent`,
spending policy and trusted runtime dependencies. Set
`peer_approval: %{quote_id: preview.quote_id, command: command}`. The command
includes `expected_revision: "0"` and a unique `idempotency_key` for initial
approval. Offramp also requires `approved: true`. The Xochi context contains its
wallet, configuration, policy, ledger, principal and confirmation callback. A
strict allowlist selects Xochi dependencies; Peer context is never merged in.
Atomic values are converted exactly with Decimal for the existing action's
human-decimal input. Signing, quote binding, spending limits, delivery floors,
and read-token ownership remain enforced by the existing actions.
Use stable agent identities and the [payments package's durable ledger
setup](../packages/raxol_payments/README.md#durable-peer-spending-limits) in
production. Both built-in legs reserve against the original ledger before
their first wallet or provider handoff. A new review requires new consent.
Correct a refused ledger configuration before approving again. Built-in Xochi
execution requires the built-in poll action for indexed settlement accounting.
Use its trusted transport configuration to replace transport, or supply
paired custom execute and poll adapters. An unsupported adapter pair is
refused before consent.

Call `Composition.advance(id, leg, action, context)` with `:peer` or `:xochi`
and `:approve`, `:resume`, or `:status`. Each first dispatch requires separate
explicit consent. Xochi confirmation receives the exact source amount and
`"xochi"`; the host must show the stored route terms with that prompt. Its
spending policy independently prices and authorizes the spend. Peer resume
uses its existing action reference and revision command in `peer_context`.

Onramp routing cannot even quote until Peer is completed and its payout released.
The route cannot spend more than the preview's confirmed Base USDC amount.
Offramp routes must deliver public canonical Base USDC to the same wallet, with
a minimum covering the Peer deposit. Peer starts only after an owner-view poll
confirms public settlement on Base; a completion label alone is insufficient.

`Composition.status/2` reads without dispatching. Overall state is derived from
leg states and never stored. Independent references and sanitized receipts are
retained. Completed legs cannot be executed again; the following leg always
requires another call and approval.

An in-doubt Xochi leg only polls its original intent, recovering a lost public
reference from its existing dispatch checkpoint if necessary. A clean execute
failure, confirmed refund, or authoritative non-acceptance after the signed
deadline allows a new `:approve` after the original attempt's reservation is
accounted for. The new attempt has a fresh key, quote and consent. The
built-in action can report spendable delivery before terminal accounting.
The sibling may use those funds while `xochi.accounting_pending` is true.
Continue explicit Xochi `:status` until the original attempt's terminal
receipt clears that flag. A delivered leg cannot be reapproved. Ordinary
provider expiry keeps the debit and does not authorize another attempt.
The `xochi.delivery` facts remain available alongside later status.
A missing-intent response after verified delivery leaves accounting pending
on the original charge until the provider supplies authoritative terminal evidence.
A historical completion with unverified delivery cannot start a ready Peer
sibling. Run explicit Xochi `:status` again until the owner view confirms
the planned chain and settlement type. For attempts that predate reservation
indexing, status needs the original owner binding and matching dispatch
checkpoint. If either is missing or expired, `:delivery_verification_required`
remains in effect and the operation needs independent reconciliation.
The verification call preserves the historical accounting outcome and
already-started sibling status remains available.
For a completed onramp, explicit Peer `:status` can retry reservation-index
retirement while keeping the confirmed outcome and charge.

The built-in path retains owner, dispatch, and available read evidence through
ordinary checkpoint sweeps. If the provider accepted a request whose response
was lost before its read token was recorded, recovery depends on the
provider's available owner view.
Previous attempts remain in `xochi_history`. If Xochi confirmation was
interrupted before the child call, a new approval can request fresh consent
immediately. For an interrupted built-in handoff, use
`Composition.advance(id, leg, :status, context)` to check the persisted child
state. When it proves no dispatch was possible, the leg returns to `:ready`.
Ambiguous failures stay in doubt.
Peer resume delegates to its existing recovery API without repeating Xochi.
For onramp, explicit Peer `:status` clears an indexed debit when the checkpoint
proves that the widget never started. It returns the leg to `:ready` when the
unexpired approval has validated quote terms and recorded consent. If the
quote expires or requires fresh terms, the built-in leg moves to
`:replacement_required` once the child proves that the widget never started.

Obtain a new V3 exact-fiat preview and verify its net USDC. If the amount and
wallet match the saved plan, update `peer_context` and `peer_approval`, call
`retry_peer/3` with the new operation, then separately approve the replacement.
Completed sibling legs and the previous Peer attempt remain in the composition.
If the net USDC differs, the saved plan cannot accept the replacement. After the
old onramp leg reaches `:replacement_required`, build a fresh plan with the new
preview and net USDC, create a composition with a new ID, and obtain fresh
approval. Check the route amount against the new preview before approving.

If a maker operation proves its deposit was never submitted, a renewed quote
can retain the same operation. Put the fresh preview in `peer_context`, then
set `peer_context.action_ref` to `"recover_peer"` and include the new
`quote_id`, current revision, fresh idempotency key and `approved: true` in
`peer_context.command` for a separately approved `:resume`.
If registration was interrupted before the first wallet handoff, first run
explicit Peer `:status` to restore `:ready`. Renew the same operation, update
`peer_context.preview` and `peer_approval`, then call `:approve` with
revision `"0"`, a fresh idempotency key and `approved: true`.
After confirmed terminal Peer failure, obtain a fresh preview/public reference
for the same amount and wallet, update `peer_context` and `peer_approval`, call
`Composition.retry_peer(id, new_operation, context)`, then separately approve
that Peer leg. The prerequisite and previous `peer_history` receipts remain.

Keep original preview/intent terms available for recovery. Retain active child
checkpoints for the full recovery period. An expired or lost store cannot
establish that a leg was undispatched. Production requires durable
principal-scoped stores and shared locks across nodes. ETS unit tests protect
process interruption only. No live mainnet payment is part of the unit suite.
