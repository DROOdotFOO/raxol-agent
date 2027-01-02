# Changelog

All notable changes to `raxol_web3` are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - Unreleased

### Changed

- Requires `mint ~> 1.12 and >= 1.12.2` (was `~> 1.8`) for CVE-2026-144982
  (the default `partial_chain` handler skips the hostname check),
  CVE-2026-140329 (HTTP/2 CONTINUATION memory exhaustion), CVE-2026-134902,
  CVE-2026-142018, CVE-2026-143856, CVE-2026-144881 and CVE-2026-155482, and,
  when present, `hpax ~> 1.1 and >= 1.1.1` for CVE-2026-129527,
  CVE-2026-139970 and CVE-2026-144493. hpax arrives through mint; the
  optional entry only bounds the version a consumer resolves.
- Requires `decimal ~> 3.1.2 or ~> 3.2 and >= 3.2.1` (was `~> 3.1 and >=
  3.1.2`): the same range without 3.2.0, the one release with CVE-2026-137152
  (`Decimal.parse/1` raises `SystemLimitError` and burns CPU on a long run of
  fraction zeros).
- **Visible to MCP clients: an error result's text is the JSON alone; the
  `Error: ` prefix is gone.** `Raxol.Web3.MCP.Error` implements
  `Raxol.MCP.ErrorText` instead of `Inspect`, so `Raxol.MCP.Server` sends
  `{"code":...}` where it sent `Error: {"code":...}`. A client that stripped
  the prefix before decoding still works if it strips only when the prefix is
  there; one that requires it will fail. `inspect/1` of the struct is the
  default struct dump again. Requires `raxol_mcp ~> 2.9 and >= 2.9.2` (was
  `~> 2.8`), the first release with the protocol; the lock moves
  `raxol_core` and `raxol_mcp` to 2.9.2.
- **Visible to MCP clients: the thirteen `Raxol.Web3.MCP.Tools` tools answer
  JSON text instead of Elixir `inspect` output.** Tool names, argument
  schemas, annotations and the read-only guarantee are unchanged.
  - A result is a JSON object keyed by the contract's field names. `balance`,
    `value`, `fee` and `amount` are always decimal strings, and so is any
    other integer past 2^53. `web3_resolve_name` answers `{"account": ...}`
    and `web3_read_contract` answers `{"value": ...}`.
  - An error is `{"code", "detail", "hint"}`, the result's whole text.
    `code` and `detail` are the values the old text showed. `hint` is a fixed
    sentence that says what to do next.
  - `no_backend` lists the served chains under `"chains"`. A name where an
    account belongs gets a hint to call `web3_resolve_name` first; behind an
    `evm:` prefix, to drop the prefix and pass the name alone. A malformed EVM
    transaction hash is refused locally as `invalid_argument`.
  - `no_backend` on a deployment that serves no chains says so instead of
    pointing at an empty `"chains"`.
  - A backend answer that is not an object, or not the account or hex value
    the tool promises, is `decode_failed` / `"result"` instead of a non-object
    result.
- **Visible to MCP clients: the three `Raxol.Web3.MCP.FXTools` tools
  (`web3_fx_*`) answer the same way:** JSON text, and `{"code", "detail",
  "hint"}` for an error. Prices and rates are decimal strings with every digit
  the source gave. An `invalid_argument` hint for `symbol`, `corridor`,
  `sort`, `limit` or `offset` names the accepted values.
  `Raxol.Agent.Actions.FX` still answers Elixir terms.
- **Visible to MCP clients: when every source for a chain fails, the error
  is the first source's fault, not the last source's.** A bare HTTP status,
  an unclassified refusal or an answer only that source would give (such as a
  cursor another source minted) from a fallback no longer stands in for it,
  so a client is not told to check arguments or a cursor that were fine, and
  the tool's breaker counts the fault. An answer every source would give
  (`not_found`, a reference of the wrong family, a missing argument) still
  stands.
- **Visible to MCP clients: a page-two request goes to the source that
  minted its cursor, and a source whose base URL does not parse is skipped.**
  A cursor whose source is paused answers `breaker_open` ("Retry later"),
  where it answered `invalid_cursor`; a cursor no configured source minted is
  still `invalid_cursor`. A misconfigured first source no longer answers
  `blocked` on every read: the next source answers, the operator is warned at
  most once an hour per source, and a client that does see it gets a hint
  that names a misconfiguration rather than an outbound policy.
- **Visible to MCP clients: a `cursor` longer than 4096 bytes is refused as
  `invalid_cursor` / `malformed` before it is parsed.** The longest cursor any
  source mints is about 610 bytes.
- **Visible to MCP clients: a page whose source returns a paging token too long
  to carry fails as `decode_failed` / `"paging_token"`,** with a hint that
  blames the source, instead of handing out a cursor that page two would
  refuse. It counts against the tool's breaker, and the router tries the next
  source.
