# Plan: Optional context on Sentinel rulings

Component: `crates/sentinel-engine` (HTTP wire contract `openapi.yaml` and the `Verdict` wire type) `crates/sentinel` (engine client, verdict store, reveal reason) and `explorer` (vote reason display). Companion change in [`safenet-utils/governance/apps/safenet-arbitration`](https://github.com/safe-research/safenet-utils/tree/main/governance/apps/safenet-arbitration). No contract or ABI change.

PR strategy: stacked

---

## Overview

A sentinel engine can only answer with a verdict and, for `insecure`, a Charter rule ID. The sentinel reveals that onchain as the `reason` of `SentinelOracle.reveal`: `""` for an approval, the bare rule ID (e.g. `R-4.6`) for a denial. An arbitrator reviewing a disputed vote gets the rule but not the sentinel's rationale or the precedent it relied on, so they have to reconstruct it or ask the operator.

This epic adds an optional free-text `context` to both `secure` and `insecure` engine responses and carries it, unchanged, into the onchain reveal. Rule IDs stay a separate structured field, still validated exactly as today. A response without `context` produces a reveal byte-identical to today's.

The work lands as six stacked PRs, plus one companion PR in `safenet-utils`:

1. The wire contract: `openapi.yaml`, the engine's `Verdict` type and `docs/sentinel-engine.md` gain the optional `context` field. The reference engine never sets it.
2. A behavior-preserving sentinel refactor: `CheckOutcome` carries an optional context, always `None`.
3. The sentinel's engine client parses and bounds `context`, and the verdict store persists it.
4. The explorer splits a revealed `reason` into rule and context and displays them separately.
5. The sentinel encodes the context into the reveal `reason`, with tests that show it appears onchain and that context-free reveals are unchanged.
6. Remove this spec.

Companion (separate repository, not part of the stack): the `safenet-arbitration` app parses the same format, so it keeps linking the cited Charter rule and displays the context next to it.

---

## Architecture Decision

### Where context is dropped today

| Hop | Code | What happens to context |
| --- | --- | --- |
| Engine response | `crates/sentinel-engine/src/engine/mod.rs` `Verdict`, `openapi.yaml` `Secure`/`Insecure` | No field for it. `Secure` carries nothing, `Insecure` only `rule`. |
| Sentinel client | `crates/sentinel/src/engine.rs` `Response` → `CheckOutcome` | `Response` has no `deny_unknown_fields`, so an extra field is silently dropped. `CheckOutcome::Approved` carries nothing, `Denied(RuleId)` only the rule. |
| Verdict store | `crates/sentinel/src/verdicts.rs` `engine_verdicts(request_id, block, rule)` | Persists only `rule`. This store is what the sentinel reveals from after a restart or reorg, so context missing here would make the reveal differ from the commitment. |
| Reveal reason | `crates/sentinel/src/service.rs` `handle_engine_check` | `Approved → ""`, `Denied(rule) → rule.to_string()`. |
| Contract | `SentinelOracle.reveal(requestId, approve, salt, string reason)` → `Revealed(..., string reason)` | Already free-form, no length or format check. No change needed. |
| Explorer | `explorer/src/lib/oracle/votes.ts`, `SentinelVoteList.tsx` | Shows `reason` as plain text in a `<span>`. A newline collapses to a space, so `"R-4.6\n<context>"` would render as one run-on line. |
| Arbitration app | `safenet-utils` `governance/apps/safenet-arbitration/src/lib/links.ts` `charterReasonLink`, `components/VoteDetails.tsx` `VoteReason` | Looks up the whole trimmed `reason` as a rule ID. `"R-4.6\n<context>"` would miss the lookup, link to the whole Charter instead of R-4.6, and use the full text as the link label. |

So the reveal path needs changes beyond the engine: in the sentinel (the client, the verdict store and the reason encoding) and in both apps that display reveals. The contract already carries an arbitrary string end to end.

### Reveal `reason` encoding

| Verdict    | Without context (unchanged) | With context         |
| ---------- | --------------------------- | -------------------- |
| `secure`   | `""`                        | `"<context>"`        |
| `insecure` | `"R-4.6"`                   | `"R-4.6\n<context>"` |

The first line of a denial is always the rule ID, so anything parsing it today keeps working, and every existing submission without context reveals exactly what it did before.

### Parsing a revealed `reason`

Both apps parse a reveal with the same rule, so a reason from any sentinel version displays sensibly:

- **Denial:** if the first line is exactly a rule ID (`^R-[0-9]+\.[0-9]+$`), it is the rule and everything after the first `\n` is the context. Otherwise, for example a hand-written reveal or one from an older custom sentinel, the whole reason is shown as free text, as today.
- **Approval:** the whole reason is the context.

Context is untrusted text from a third-party engine. It is rendered as plain text with line breaks kept (`white-space: pre-wrap`), never as HTML or Markdown, and URLs in it are not turned into links.

### Bounding context

Context ends up in reveal calldata and in the `Revealed` event, both paid for by the sentinel, and the reveal is sent with a fixed 250k gas limit. The sentinel accepts `context` only if it is a non-empty string of at most **1024 UTF-8 bytes**. A longer one makes the whole response invalid, so it resolves to `CheckOutcome::Unknown` and no vote is cast, the same as a malformed rule ID today. An empty string is treated as absent, so the reveal can't end in a stray `\n`. `openapi.yaml` documents the limit as `maxLength`, and `docs/sentinel-engine.md` documents it in bytes.

### Persisting context with the verdict

The commitment hash binds the exact `reason`, so the context is part of the verdict and must be recorded in the reorg-resistant verdict store together with the rule. The store gains a nullable `context TEXT` column. Existing databases are migrated in place: the column is added if it is missing. `NULL` means no context, which is exactly what rows written by older versions were committed with.

### Reference engine scope

The reference `sentinel-engine` only gains wire support: its `Verdict` type can carry `context` (skipped when `None`), but no check sets it yet. Letting checks explain their own denials (e.g. through `Assessment::Insecure`) is follow-up work and out of scope here. Custom engines can supply context as soon as phase 5 lands.

### Alternatives Considered

- **New contract field** (a separate `string context` on `reveal`, the commitment hash and `Revealed`). Rejected: it changes the ABI, the commit hash, the bindings and the explorer, and needs a redeploy, while `reason` is already a free-form string documented as "why this sentinel voted the way it did".
- **JSON in `reason`** (`{"rule":"R-4.6","context":"..."}`). Rejected: two formats would coexist onchain (bare rule IDs from older sentinels and from context-free responses), and it adds escaping for no reader that needs it.
- **Truncating oversized context** instead of rejecting it. Rejected: silently cutting text can change what it says, for example dropping the end of a precedent reference. A misbehaving engine should be visible, not papered over.
- **Rule ID on `secure`**. Not added: the task keeps rule IDs as they are, and an approval cites no rule.

---

## Tech Specs

### Wire contract (`openapi.yaml`, version `0.2.0` → `0.3.0`)

```yaml
Secure:
  required: [verdict]
  properties:
    verdict: { const: secure }
    context: { $ref: "#/components/schemas/RulingContext" }
Insecure:
  required: [verdict, rule]
  properties:
    verdict: { const: insecure }
    rule: { $ref: "#/components/schemas/RuleId" }
    context: { $ref: "#/components/schemas/RulingContext" }
RulingContext:
  type: string
  minLength: 1
  maxLength: 1024 # documented as UTF-8 bytes
  description: >-
    Optional free-text explanation of the ruling (e.g. rationale or precedent references), revealed onchain alongside the vote.
```

Example: `{"verdict":"insecure","rule":"R-4.6","context":"Target is in the shared blocklist since 2026-11-02, see precedent #12."}`

### Engine (`crates/sentinel-engine`)

```rust
pub enum Verdict {
    Secure {
        #[serde(skip_serializing_if = "Option::is_none")]
        context: Option<String>,
    },
    Insecure {
        rule: RuleId,
        #[serde(skip_serializing_if = "Option::is_none")]
        context: Option<String>,
    },
    Abstain,
}
```

The engine's verdict fold produces `context: None`. Serialized responses are unchanged.

### Sentinel (`crates/sentinel`)

- `CheckOutcome::Approved { context: Option<RulingContext> }`, `CheckOutcome::Denied { rule: RuleId, context: Option<RulingContext> }`. `RulingContext` is a validated newtype (non-empty, ≤ 1024 bytes) with a `Deserialize` impl that rejects anything else. `CheckOutcome` stops being `Copy`.
- `engine.rs` `Response` mirrors the new wire fields. An empty `context` deserializes as `None`. An oversized one fails deserialization, so the outcome is `Unknown`.
- `verdicts.rs`: a `context TEXT` column with an in-place migration (`PRAGMA table_info` check, then `ALTER TABLE ... ADD COLUMN`). Stored and decoded together with `rule`.
- `service.rs`: a single function `fn reveal_reason(outcome) -> Option<(bool, String)>` (or equivalent) implementing the encoding table above, used where `(approve, reason)` is derived today.

### Tests

- Engine API tests: responses without context serialize exactly as before.
- Sentinel client tests: `secure` and `insecure` with context parse. Without context, they parse as today. Empty context becomes `None`. Context at exactly 1024 bytes is accepted, 1025 bytes gives `Unknown`. Existing rule-ID tests (unknown-but-well-formed accepted, malformed → `Unknown`) are kept.
- Verdict store tests: context round-trips. A database created with the old schema migrates, and its rows decode with no context.
- Service tests: the `Reveal` action carries `"R-x.y\n<context>"` / `"<context>"`, and the existing `""` / `"R-x.y"` cases are unchanged.
- Hashing parity: a `hashing.rs` / `SentinelOracle.t.sol` parity vector whose reason contains a newline and multi-byte UTF-8.
- Solidity: revealing a rule ID plus 1024-byte context succeeds well within 250k gas and `Revealed` emits it verbatim.
- Integration (`scripts/run_sentinel_integration_test.sh`): assert the onchain `Revealed` reasons of the existing scenario, `""` for sentinel A and `"R-4.6"` for sentinel B. This locks in that context-free submissions are unchanged end to end.

---

## Implementation Phases

### Phase 1 — Wire contract for ruling context

**Depends on:** none. **Parallel:** no (stacked).

- `crates/sentinel-engine/openapi.yaml`: `RulingContext` schema, optional `context` on `Secure` and `Insecure`, examples, version bump.
- `crates/sentinel-engine/src/engine/mod.rs`: `Verdict::Secure { context }` and `Verdict::Insecure { rule, context }`, both `None` from the fold. Update every match site.
- `docs/sentinel-engine.md`: the verdict→vote table describes context, the reveal encoding and the 1024-byte bound.
- Tests: serialization of responses without context is unchanged.

### Phase 2 — Refactor: `CheckOutcome` carries optional context

**Depends on:** 1 (stacked order only, not technically). **Parallel:** no (stacked).

Behavior-preserving. In `crates/sentinel`, introduce `RulingContext` (validated newtype) and reshape `CheckOutcome` to `Approved { context }` / `Denied { rule, context }`. Every construction site passes `None`, and every match site ignores the context. Touches `engine.rs`, `verdicts.rs`, `effect.rs`, `service.rs` (mostly test fixtures) and `metrics.rs` if it matches on the outcome. No wire, store or reveal change.

### Phase 3 — Sentinel: parse, bound and persist context

**Depends on:** 1, 2. **Parallel:** no (stacked).

- `engine.rs`: `Response` gains `context`. It is validated through `RulingContext`, empty becomes `None`, and oversized gives `Unknown`. Client tests listed above.
- `verdicts.rs`: `context` column and migration, stored and decoded with the rule. Store tests listed above.
- The reveal reason still ignores context, so onchain behavior is unchanged in this PR.

### Phase 4 — Explorer: show rule and context separately

**Depends on:** 1 (the documented format). **Parallel:** no (stacked). Explorer-only, so it could be reviewed in parallel with 2 and 3.

- `explorer/src/lib/oracle/votes.ts`: a `parseVoteReason(approved, reason) -> { rule?: string; context?: string }` helper implementing [Parsing a revealed `reason`](#parsing-a-revealed-reason). `SentinelVote` carries the parsed parts.
- `explorer/src/components/transaction/SentinelVoteList.tsx`: the popover shows the rule and, below it, the context as plain text with line breaks kept.
- Tests: `votes.test.ts` covers the parser (bare rule, rule plus context, multi-line context, approval with context, legacy free text, empty). `SentinelVoteList.test.tsx` covers rendering.

### Phase 5 — Sentinel: reveal context onchain

**Depends on:** 3, 4, and the companion `safenet-arbitration` PR being merged, so both apps understand the format before any sentinel can reveal it. **Parallel:** no (stacked).

- `service.rs`: `reveal_reason` encoding, wired into `handle_engine_check`. Service tests listed above.
- `hashing.rs` and `contracts/test/SentinelOracle.t.sol`: a parity vector with newline and UTF-8 context. Replace the stale `"destination is not blocklisted"` vector with a realistic `"R-4.6\n..."` reason.
- `contracts/test/SentinelOracle.t.sol`: a max-size reveal gas and event test.
- `scripts/run_sentinel_integration_test.sh`: assert the `Revealed` reasons (`""`, `"R-4.6"`) for the existing scenario.
- `docs/sentinel-handbook.md`: a short note on what a sentinel reveals as its `reason` (the rule ID and any engine-supplied context), linking to the encoding in `docs/sentinel-engine.md`.

### Companion — `safenet-arbitration`: show rule and context separately

**Repository:** `safe-research/safenet-utils`, outside this stack. **Depends on:** 1 (the documented format). Can be written and reviewed in parallel with phases 2–4, and must be merged before phase 5.

- `governance/apps/safenet-arbitration/src/lib/links.ts`: `charterReasonLink` looks up only the parsed rule, not the whole reason.
- `governance/apps/safenet-arbitration/src/components/VoteDetails.tsx`: `VoteReason` links the rule as today and shows the context next to it as plain text with line breaks kept.
- Tests: `links.test.ts` and the `revealedLog` mock cover reasons with context.

### Phase 6 — Remove this spec

**Depends on:** 5 and the companion PR. Deletes `epics/2026_12_14_sentinel_ruling_context.md` after checking that every phase above landed.

---

## Open Questions and Assumptions

No open questions remain. The items below are decisions and assumptions.

- **Decision: no end-to-end test with a context-supplying engine.** The reference engine never emits context, and the integration test runs the reference engine. Onchain appearance is covered link by link instead: the client parses it (phase 3), the store persists it (phase 3), the reveal action carries it (phase 5), and the contract emits it verbatim within the gas limit (phase 5). The integration test covers the context-free path end to end. A stub engine in the integration script would close the gap, but it would add a new tool dependency to the script.
- **Assumption:** the explorer and the `safenet-arbitration` app are the only readers of `reason`. Both are updated in this epic.
- **Assumption:** 1024 bytes is enough for a rationale plus precedent references (or a link or IPFS CID to longer material). The limit lives in one constant and in `openapi.yaml`, so it is cheap to change.
- **Assumption:** `RuleId` validation is unchanged. The engine's closed `RuleId` enum and the sentinel's open `R-<n>.<n>` parser keep their current behavior.
