# ZIL Claim Relayer

A small JSON-RPC sidecar that accepts *authorized* claims to `L1Escrow` (`../contracts/src/L1Escrow_v1.sol`) from claimants, validates them locally, and relays them as signed transactions to an Ethereum node, paying their gas. Every claim carries its leaf amount and Merkle proof. Claims wait while the escrow is paused or the base fee is above the gas ceiling, and go out in batches through Multicall3.

## Pipeline

For each incoming `zil_sendTransaction` request:

1. **Parse & validate shape** (`validate_send_transaction`) — `from`/`to` must be present and must match the `(from, to)` accounts encoded in the calldata. The 4-byte selector is parsed into a `ClaimFormat` (EIP-712 or Groth16, each with the account's leaf).
2. **Eligibility, locally** — the claim's leaf must prove `keccak256(from)` against the escrow's root (read once at startup; the relayer refuses to start before the root is set) with an amount of at least `--min-entitlement`; the amount checked is the leaf's, not a correction's. A key that is not in the list fails here, before any RPC call; so does a key added by a correction only, which is claimed directly.
3. **Cryptographic validation** — the signature or zero-knowledge proof must be valid and bound to the escrow: the EIP-712 domain (name `L1Escrow`, `chain_id`, escrow address) and a deadline within the escrow's `CLAIM_WINDOW`, or the ZK proof's `domain` equal to the escrow's `DOMAIN`. The relayer reads both from the escrow at startup. Steps 1–3 run off the async runtime (`spawn_blocking`), at most one fewer at once than the threads the machine has (at least one), leaving a core for the rest of the relayer; a request that finds them all busy is refused (error -32009) before any check.
4. **Queue place** — a place in the queue is reserved without waiting; a full queue refuses the request (error -32009) before step 5, so the account's allowance is not used.
5. **Rate limit** (`acquire_rate_limit`) — one request per account (its key, `keccak256(from)`; a ZK claim's source account) per 24 hours (error -32009), held in memory. From here the request has used the allowance, and it stays used whatever becomes of the claim: refused in step 6, paid, or dropped by the worker (a revert in simulation, an RPC error, a transaction that failed, reverted or was not mined in time). A claim that fails is resubmitted the next day. With step 2, requests can cause at most one claim's worth of RPC calls per listed account per day.
6. **Entitlement check** (`check_entitlement`) — what the account can claim now, read on-chain (`claimable(key, leafAmount, proof)`, which counts corrections), must be at least `--min-entitlement`; smaller entitlements are claimed directly. A ZK claim whose proof the escrow has paid before (`proofPaid(pubSignals)`) is refused, because it would revert: a correction of a legacy account that has claimed is claimed with a new proof, for another destination. So is a claim of an account the guardian has frozen (`frozenUntil(key)` in the future), which would revert too; the refusal says until when (`claim is frozen until <unix seconds>`). These refusals are error -32602. An RPC error is retried twice, half a second apart, before the request is refused.
7. **Enqueue** (`enqueue_claim`) — the claim goes into its reserved place in the bounded channel (capacity: 86,400; claims wait in it while the worker fills, holds or sends a batch); the RPC returns `keccak256(data)` as the acceptance hash.

The worker (`worker::spawn_worker`):

1. **Batches** — the first claim in the queue and those that arrive within 12 hours of it (the batch timeout), up to `--batch-size` accounts: the batch is complete once it holds `--batch-size` accounts or the 12 hours are over, so a claim may wait up to 12 hours for others to join it (none without Multicall3, where every batch is a single claim). The batch is held in memory: a relayer restarted meanwhile loses it, and its claimants retry the next day. One claim per account, a later claim of an account replacing its earlier one (which would pass its own simulation but revert inside the batch); claims that arrive once the batch is complete are left for the next.
2. **Waits** — while the relayer's balance does not pay for the batch at the ceiling (400k gas a claim, a conservative ZK claim, plus 20%: the node refuses a transaction its sender's balance does not cover at its `maxFeePerGas`, whatever the base fee), the latest base fee is above `--max-fee-per-gas` (the ceiling), or the escrow is paused (`paused()`), the batch waits. They are read in that order every `--gas-poll-secs`, a round stopping at the first that holds the batch back (the balance changes with every batch and the base fee with every block, while a pause is rare), and the relayer logs when each starts and stops holding claims back, as it reads it (a check behind one that holds is read again once that one clears). If one of them cannot be read, the batch is dropped (its claimants retry the next day).
3. **Simulates** each claim with `eth_estimateGas`; a failure drops it.
4. **Sends** one type-2 transaction: the claim itself if it is alone, else Multicall3's `aggregate3` with `allowFailure`, so a claim that reverts does not sink the others. `maxFeePerGas` is the ceiling, the tip `--max-priority-fee-per-gas`. The gas limit is the sum of the claims' estimates plus 20%, so no claim runs out of gas inside the batch.
5. **Waits for the receipt** (up to 30 minutes) and logs the transaction's status. It does not check each claim's outcome: a claimant whose claim failed checks their balance and retries the next day.

## JSON-RPC API

The server answers JSON-RPC over HTTP `POST` (on any path; the app uses `/rpc`) and `GET /health`, which is proxied to the `system_health` method and answers `"ok"`. It does not serve the claim app. Single claim method: `zil_sendTransaction`; besides it, `eth_chainId` (the upstream chain's ID, hex, read at startup: the claim app offers Gasless Submission only while it is the app's chain) and `web3_clientVersion` (`Zilliqa/<git describe>`, fixed at build time by `build.rs`; a Docker build takes it from the `GIT_VERSION` build argument; the app's landing page shows it). Batch requests are refused. It accepts an `eth_sendTransaction`-shaped object (`from`, `to`, `data`/`input`). Request bodies are capped at 4 KiB: a claim carries its leaf and Merkle proof (~22 hashes; the limit fits up to ~40).

Error codes:

| Code | Meaning |
|------|---------|
| `-32602` | Invalid params (bad shape, mismatched from/to, bad calldata, invalid deadline, a leaf that does not prove the key, a leaf amount below the minimum), or a claim refused on-chain (nothing to claim, a proof that has been paid before, an on-chain entitlement below the minimum, a frozen account) |
| `-32009` | Server busy: every check slot taken, the queue full or closed, or rate limited (one request per account per 24 hours) |
| `-32603` | Internal error (an upstream RPC error) |

## Configuration

All flags can also be supplied via environment variables.

| Flag | Env | Description |
|------|-----|-------------|
| `--jsonrpc` | `JSONRPC` | Upstream JSON-RPC endpoint |
| `--private-key` | `PRIVATE_KEY` | Key used to sign relayed transactions |
| `--escrow-address` | `ESCROW_ADDRESS` | The only escrow contract the relayer will call |
| `--listen` | `LISTEN` | Local bind address (default `127.0.0.1:8546`) |
| `--min-entitlement` | `MIN_ENTITLEMENT` | The smallest entitlement in wei the relayer sponsors (default `1000000000000000000000`, 1000 ZIL) |
| `--max-fee-per-gas` | `MAX_FEE_PER_GAS` | the gas ceiling in wei (default 2 gwei, from issue #18's mainnet measurement) |
| `--max-priority-fee-per-gas` | `MAX_PRIORITY_FEE_PER_GAS` | the tip in wei, capped at the ceiling (default 0.1 gwei) |
| `--batch-size` | `BATCH_SIZE` | claims per transaction (default 20); a batch waits up to 12 hours after its first claim to fill |
| `--multicall` | `MULTICALL` | Multicall3 (default `0xcA11bde05977b3631167028862bE2a173976CA11`); without code there every claim goes out alone |
| `--gas-poll-secs` | `GAS_POLL_SECS` | seconds between checks of the pause, the base fee and the balance while claims wait (default 12, at least 1) |

## Lifecycle

`run()` connects upstream, reads the chain ID and the escrow's root, `DOMAIN` and `CLAIM_WINDOW`, initializes the signer, the rate limiter and the worker, then starts the server. Nothing is persisted: a restart clears the rate limits and drops the queue. The escrow's `DOMAIN`, `CLAIM_WINDOW` and root are read only at startup, so restart the relayer after an upgrade of the escrow is executed.

It exits cleanly on SIGTERM / SIGHUP / SIGINT (or Ctrl-C on Windows). During shutdown, the RPC server stops accepting new connections, and the worker is given a **30-second graceful drain timeout** to process any already-queued claims before aborting.

## Testing

Core domain logic (Merkle proofs against the shared fixture, cryptographic extraction, request validation, batch collection and encoding) is isolated and tested in-memory:

```bash
cargo test
```

`../scripts/rehearse.sh` runs the relayer against a deployed `L1Escrow` on anvil (optionally a mainnet fork): claims that wait above the gas ceiling and while the escrow is paused, then go out in one batch, a second request of an account refused, and an entitlement below the minimum refused.
