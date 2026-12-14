# Safenet Sentinel Engine

The sentinel engine is the transaction-verification service behind a Safenet sentinel. The sentinel sends every proposed Safe transaction to its configured engine, maps the returned verdict to a vote (or no vote), and handles all bond and onchain activity itself.

The reference implementation lives in [`crates/sentinel-engine`](../crates/sentinel-engine). An operator can run it as-is or replace it with another implementation of the same HTTP contract.

## Reference Implementation Status

> [!WARNING]
>
> The Safenet Sentinel Engine is an experimental reference implementation and is not currently maintained in full alignment with the latest [Safenet Arbitration Charter](https://charter.safenet-gov.eth.limo/).
>
> Some security checks may produce verdicts that differ from the Charter or established Security Council rulings. The Charter and applicable Council rulings take precedence over the reference implementation.
>
> Sentinel operators are responsible for ensuring their security assessments comply with the current Charter and should not rely on the reference engine as an authoritative interpretation of its rules.

## Responsibilities and Trust Boundary

An engine evaluates transactions. It does not participate in the SentinelOracle protocol directly:

- It has no private signing key.
- It holds no bond.
- It makes no onchain writes.

Those are the engine's deployment invariants; being stateless is not. The reference implementation does not need a database, but a custom engine may persist threat intelligence, simulation results, or other state in one.

The engine's verdict describes the **transaction**. Approving and denying describe the **sentinel's vote**, and that vote is what the sentinel's bond is staked on:

| Engine verdict | Sentinel action |
| --- | --- |
| `secure` | Cast an approving vote. |
| `insecure` with a rule citation | Cast a denying vote carrying that citation. |
| `abstain` | Do not vote. |

`secure` and `insecure` responses may carry an optional free-text `context` (for example a rationale or precedent references). The sentinel reveals it onchain as part of the vote's `reason`:

| Verdict | Reveal `reason` without `context` | Reveal `reason` with `context` |
| --- | --- | --- |
| `secure` | `""` | `"<context>"` |
| `insecure` | `"R-4.6"` | `"R-4.6\n<context>"` |

The first line of a denial's `reason` is always the rule ID. `context` must be a non-empty string of at most 1024 UTF-8 bytes; a sentinel treats a longer one as an invalid response and casts no vote, and treats an empty one as absent. The reference engine does not set `context` yet.

An `abstain` response is successful and deliberate. It must not be interpreted as either a secure or insecure transaction.

## API Contract

[`crates/sentinel-engine/openapi.yaml`](../crates/sentinel-engine/openapi.yaml) is the authoritative interface contract. It defines the `POST /v1/security-check` request and response bodies, wire formats, and the optional `x-request-id`, `x-request-timeout` and `x-proposal-timestamp` headers. Operators implementing their own engine should validate against and remain compatible with that document.

The request body's `block` field is the block, on the chain the transaction executes on, that RPC-derived checks evaluate against: either a block number or `latest`. The sentinel always sends `latest` — it only follows the consensus chain, so any block number it knows of belongs to the wrong chain — and the checks that need a concrete block resolve `latest` against the engine's own RPC. A block number lets a historical transaction be replayed against the block range it actually happened near (e.g. a `sentinel-test-vectors` vector supplying its own block) instead of however far the chain has moved on since — the caller is responsible for supplying a block _before_ the transaction being checked, since a query reaching up to the transaction's own block would see that transaction's own effects as if they were prior evidence.

The optional `x-proposal-timestamp` header carries the timestamp, in seconds since the Unix epoch, of the consensus-chain block the transaction was proposed in. The Safenet sentinel always sends it, falling back to the block's header when the node omits the `blockTimestamp` field from its `eth_getLogs` response. The header nevertheless stays optional in the engine's interface contract, since other callers may not supply it, so a check relying on it must abstain when it is absent.

Rule citations are intentionally open-ended: the Charter can gain rules without requiring the sentinel to know a closed enum of every possible citation.

The API currently specifies no authentication or rate limiting. A sentinel and its engine are expected to be co-deployed on the same host, in the same pod, or on a private network. Do not expose the reference API publicly without adding appropriate access controls at the deployment boundary.

## Configuration

Configure the reference engine by writing a TOML configuration file — see [`crates/sentinel-engine/src/config.rs`](../crates/sentinel-engine/src/config.rs) for the full schema, and copy [`sentinel-engine.sample.toml`](../crates/sentinel-engine/sentinel-engine.sample.toml) as an example to start from. The engine reads `sentinel-engine.toml` by default; pass a different path with `--config-file`.

```sh
cp crates/sentinel-engine/sentinel-engine.sample.toml sentinel-engine.toml
```

```toml
# RPC used by checks that read onchain state.
rpc = "https://rpc.gnosischain.com"

# Optional; defaults to 127.0.0.1:5473. Bind to 0.0.0.0 when another
# container must reach the engine over a container network.
bind_address = "127.0.0.1:5473"

[engine]
# Required, but may be empty.
blocklist = []

# Number of recent blocks searched for prior interactions by the address-
# poisoning check, counting back from the request's `block` field.
address_poisoning_lookback_blocks = 50000

# Optional; unset by default, which issues the whole lookback window above
# as a single eth_getLogs call. Many RPC providers cap how wide a single
# call's block range can be (Infura, for example, rejects a call spanning
# more than 10,000 blocks) — set this to that provider's own limit and the
# lookback window is split into consecutive calls no wider than it. This is
# a toBlock-fromBlock span, not a block count: if a provider instead
# documents its cap as an inclusive block count N, set this to N - 1.
# address_poisoning_max_block_range = 10000

[observability]
# Optional; defaults to "info".
log_filter = "info"

# Optional; defaults to an ephemeral port on loopback.
# metrics_address = "0.0.0.0:3556"
```

| Setting | Required | Description |
| --- | --- | --- |
| `rpc` | Yes | RPC endpoint used by checks that query chain state. May reference environment variables as `${NAME}` (`$$` for a literal `$`). |
| `bind_address` | No | HTTP listen address; defaults to `127.0.0.1:5473`. |
| `engine.blocklist` | Yes | Destinations treated as known malicious by the blocklist check. |
| `engine.address_poisoning_lookback_blocks` | Yes | Recent block range inspected for an established interaction. |
| `engine.address_poisoning_max_block_range` | No | Widest `eth_getLogs` block span the RPC allows per call; unset issues the lookback as one call. |
| `observability.log_filter` | No | `tracing` filter; defaults to `info`. |
| `observability.metrics_address` | No | Prometheus listener; defaults to an ephemeral loopback port. |

The reference engine has one RPC endpoint. Configure it for the same chain as the transactions it receives. The address-poisoning check, and the refund check that delegates to it, are the only checks backed by RPC-derived state; they abstain on a `chainId` mismatch between a transaction and the configured RPC. Other checks make no onchain calls and so have nothing to validate against the RPC's chain.

## Running the Reference Engine

From a repository checkout:

```sh
cargo run --package sentinel-engine -- --config-file sentinel-engine.toml
```

Or build the release binary first:

```sh
cargo build --release --package sentinel-engine
./target/release/sentinel-engine --config-file sentinel-engine.toml
```

The provided OCI image uses the engine binary as its entrypoint. For example, create a private network shared with the sentinel, set `bind_address = "0.0.0.0:5473"` in the engine config, and run:

```sh
docker network create safenet-sentinel
docker run --name safenet-sentinel-engine \
    --network safenet-sentinel \
    --volume "$(pwd)/sentinel-engine.toml:/usr/src/app/sentinel-engine.toml:ro" \
    ghcr.io/safe-research/safenet-sentinel-engine:main \
    --config-file=sentinel-engine.toml
```

Configure the paired sentinel with the engine's base URL. The sentinel appends the versioned API path itself:

```toml
[sentinel]
engine = "http://safenet-sentinel-engine:5473"
```

Use `http://127.0.0.1:5473` instead when both processes share a network namespace or run directly on the same host.

The repository's [devnet](./devnet.md) demonstrates the container topology: `carol` and `dave` each run with a dedicated engine in the same Podman pod.

## Verdict Composition

The reference engine does not return the first check's non-`abstain` verdict. Ordering checks that way would make the engine's answer a function of checker order rather than of the transaction, and would let a `secure` from a check that only looked at _part_ of a transaction stand in for the whole thing — for example, a check that recognizes a nested `execTransaction` call has said nothing about whether the outer transaction's gas refund is reasonable.

Instead, the reference engine composes verdicts from two internal concepts that do not appear on the wire:

- **Aspect** — a part of a single call a check can vouch for: `To` (the destination), `Value` (native currency leaving the Safe), `Data` (the calldata and the effects it encodes), and `Operation` (`CALL` versus `DELEGATECALL`). `Refund` is a fifth aspect, but it belongs to the proposal as a whole rather than to any one call — see [Batched (MultiSend) transactions](#batched-multisend-transactions) below. `chainId`, `safe` and `nonce` are deliberately not aspects: they identify which proposal is being assessed rather than describing what it does.
- **Coverage** — a claim of aspects per call, indexed parallel to the proposal's calls, plus one flag for the proposal's own refund leg. Each check's affirming path returns the coverage it vouches for, not a bare `secure` — naming, for a batch, exactly which call indices it examined. A deny-only check (one with no affirming path at all) has no coverage to claim.

The engine's fold works as follows: any check's denial is the engine's verdict immediately — denials are never masked by a later affirmation. Otherwise, the engine unions the coverage claimed by every affirming check. It answers `secure` only when that union contains every aspect every call actually requires a voucher for (plus the refund leg, where required), and `abstain` otherwise.

Not every aspect is required for every call. An aspect a call cannot actually exercise is trivially covered and dropped from the requirement — a `value` of zero (or a `DELEGATECALL`, which takes no value argument) needs no `Value` voucher, a `gasPrice` of zero needs no `Refund` voucher (`Safe.sol` only calls `handlePayment` `if (gasPrice > 0)`), and empty `data` needs no `Data` voucher. `To` and `Operation` are always required.

**What a `To` claim does and does not assert.** `To` coverage means "no rule in scope forbids this destination." It does not mean "this destination is trustworthy." The reference engine's `BaseChecker` supplies `To` (and `Operation`) coverage for every call it does not deny, on the strength of that restriction rather than a positive statement about the destination — the destination has been checked against every Charter `to`-restriction currently enforced (a self-call confined to an allow-listed settings function; a delegatecall confined to a known migration, signing-library, `CreateCall` or MultiSend contract) and given the blocklist check its chance to deny. A destination-reputation check that makes `To` a positive statement is a possible future addition, not something the current engine does.

The consequence for an operator: **an engine answering `secure` is asserting that it examined every aspect every call in the transaction has** — not merely that some check liked part of it and nothing else objected. An `abstain` from the reference engine most often means some aspect (frequently `Refund`, on a relayed transaction none of the affirming checks look at) had no voucher, not that a check actively distrusted the transaction. This is also why implementing a custom engine's own composition rule matters as much as implementing its individual checks: a custom engine that returns the first non-`abstain` verdict from its own checks reintroduces the exact ordering-dependence problem described above.

### Batched (MultiSend) transactions

A MultiSend batch is a single Safe transaction whose `data` packs many calls together. Before any check runs, the engine parses the proposed transaction into a `Proposal`: the transaction itself (identity and refund fields), plus its `calls` — one entry for an ordinary transaction, or one entry per packed sub-call, in execution order, for a recognized batch. Every check evaluates `calls` directly instead of re-deriving a batch for itself, and coverage is claimed per call for exactly this reason: a check that vouches for two calls of a three-call batch has said nothing about the third, and the engine can now tell that apart from a check that had an opinion about the batch as a whole.

**What gets flattened, and why: same-authority expansion.** The engine only ever expands a `DELEGATECALL` to a known MultiSend deployment carrying a well-formed `multiSend(bytes)` payload. In that case, and only in that case, each packed sub-call executes in the Safe's own storage context with the Safe as `msg.sender` — so it is as much the Safe's own action as the top-level call would be, and every Charter rule applies to it directly. Everything else stays one opaque call evaluated as-is:

- A plain `CALL` to a MultiSend contract makes the MultiSend contract the sender of the sub-calls, not the Safe — under this model it is just an ordinary call to an unrelated contract.
- A nested `execTransaction` executes as the _child_ Safe, against the child's own funds and under the child's own guard. It stays opaque regardless of what its inner call does, because flattening it would apply this Safe's rules to another Safe's action.
- `execTransactionFromModule` and `CreateCall` likewise stay opaque.
- A delegatecall to a known MultiSend deployment carrying a malformed payload, or to a contract outside the Charter's delegatecall allow-list, is denied as an unrecognized delegatecall rather than flattened.

**Recursion is bounded.** A MultiSend deployment that itself allows delegatecalls can carry a sub-call that is itself a further batch. The engine flattens depth-first — so `calls` stays in execution order, which matters to checks whose verdict depends on call order — up to a fixed recursion depth. A batch nested deeper than that bound cannot be turned into a usable `Proposal` at all; the engine abstains without running any check, rather than guessing.

**Per-call coverage does not certify cross-call interaction.** A batch's effect is not simply the union of its calls' effects: two `approve` calls to the same token do not sum, because `approve` sets rather than increments; execution order can matter (funding a stake before approving it versus after); and a call can re-enter the Safe and change what a later call in the same batch does. Coverage guarantees only that every field of every call was examined by some check — it says nothing about whether cross-call interactions were analyzed. A check with an exactness requirement (an exact two-call shape, a specific pair of operations) must keep enforcing that itself; the engine's per-call coverage is a necessary condition for `secure`, not a sufficient one.

## Implementing a Custom Engine

A custom engine may use different checks, external services, simulations, or persistent storage. It must preserve the [OpenAPI contract](../crates/sentinel-engine/openapi.yaml) and the trust boundary above: it assesses transactions but does not hold the sentinel key, put up bonds, or write to the SentinelOracle. This keeps transaction-verification compromise separate from custody and onchain participation.
