# ZIL Claim Relayer

A small JSON-RPC sidecar that accepts *authorized* claims to `L1Escrow` (`../contracts/src/L1Escrow_v1.sol`) from claimants, validates them locally, and relays them as signed transactions to an Ethereum node, paying their gas. Every claim carries its leaf amount and Merkle proof. Claims wait while the escrow is paused or the base fee is above the gas ceiling, and go out in batches through Multicall3.

## Pipeline

For each incoming `zil_sendTransaction` request:

1. **Parse & validate shape** (`validate_send_transaction`) — `from`/`to` must be present and must match the `(from, to)` accounts encoded in the calldata. The 4-byte selector is parsed into a `ClaimFormat` (EIP-712 or Groth16, each with the account's leaf).
2. **Eligibility, locally** — the claim's leaf must prove `keccak256(from)` against the escrow's root (read once at startup; the relayer refuses to start before the root is set) with an amount of at least `--min-entitlement`; the amount checked is the leaf's, not a correction's. A key that is not in the list fails here, before any RPC call; so does a key added by a correction only, which is claimed directly.
3. **Cryptographic validation** — the signature or zero-knowledge proof must be valid and bound to the escrow: the EIP-712 domain (name `L1Escrow`, `chain_id`, escrow address) and a deadline within the escrow's `CLAIM_WINDOW`, or the ZK proof's `domain` equal to the escrow's `DOMAIN`. The relayer reads both from the escrow at startup.
4. **One pending claim per account** (`acquire_pending`) — a second claim of the same account is refused while the first is queued or in flight (error -32003). The account is released when its claim is mined, dropped or fails.
5. **Queue place** — a place in the queue is reserved without waiting; a full queue refuses the request (error -32000) before step 6, so the account's allowance is not used.
6. **Rate limit** (`acquire_rate_limit`) — one request per account per 24 hours (error -32002), held in memory. The request uses the account's allowance, which stays used if step 7 fails or refuses, and once the queued claim is settled: paid, or refused for a reason of its own (a revert in simulation, such as a claim paid meanwhile). A queued claim the relayer drops for a reason of its own gives the allowance back, so the account can resubmit at once: an RPC error in the worker, a transaction that failed, reverted or was not mined in time, a paused escrow, or an EIP-712 signature that expired in the queue although it had at least a day left when accepted (`MIN_REFUNDED_LIFETIME`). With step 2, requests can cause at most one claim's worth of RPC calls per listed account per day, plus one more for each claim the relayer drops; a requeue by expiry needs a signature with at least a day left.
7. **Entitlement check** (`check_entitlement`) — what the account can claim now, read on-chain (`claimable(key, leafAmount, proof)`, which counts corrections), must be at least `--min-entitlement`; smaller entitlements are claimed directly. An RPC error is retried twice, half a second apart, before the request is refused.
8. **Enqueue** (`enqueue_claim`) — the claim goes into its reserved place in the bounded channel (capacity: 86,400, at most one claim per account; claims wait in it while the escrow is paused or gas is above the ceiling); the RPC returns `keccak256(data)` as the acceptance hash.

The worker (`worker::spawn_worker`):

1. **Waits** — while the escrow is paused (`paused()`) or the latest base fee is above `--max-fee-per-gas` (the ceiling), claims stay in the queue; both are read every `--gas-poll-secs`.
2. **Batches** — up to `--batch-size` queued claims, including those that arrived during the wait.
3. **Simulates** each claim; a failure drops it.
4. **Sends** one type-2 transaction: the claim itself if it is alone, else Multicall3's `aggregate3` with `allowFailure`, so a claim that reverts does not sink the others. `maxFeePerGas` is the ceiling, the tip `--max-priority-fee-per-gas`. The gas is estimated for the batch *without* `allowFailure`: an estimate that allows failures settles on a limit at which a claim runs out of gas inside a batch that still succeeds.
5. **Waits for the receipt** (up to 30 minutes) and logs how many claims it paid (the escrow's `ClaimEvent`s, which name each claiming account); the paid claims settle, and the batch's accounts are then released.

## JSON-RPC API

The server answers JSON-RPC over HTTP `POST` (on any path; the app uses `/rpc`) and `GET /health`, which is proxied to the `system_health` method and answers `"ok"`. It does not serve the claim app. Single claim method: `zil_sendTransaction`; batch requests are refused. It accepts an `eth_sendTransaction`-shaped object (`from`, `to`, `data`/`input`). Request bodies are capped at 4 KiB: a claim carries its leaf and Merkle proof (~22 hashes; the limit fits up to ~40).

Error codes:

| Code | Meaning |
|------|---------|
| `-32602` | Invalid params (bad shape, mismatched from/to, bad calldata, invalid deadline, a leaf that does not prove the key, or a leaf amount below the minimum) |
| `-32002` | Rate limited: one request per account per 24 hours |
| `-32003` | A claim of this account is already pending |
| `-32603` | Internal error (e.g., nothing to claim, an on-chain entitlement below the minimum, or an upstream RPC error) |
| `-32000` | Queue full or closed |

## Configuration

All flags can also be supplied via environment variables.

| Flag | Env | Description |
|------|-----|-------------|
| `--jsonrpc` | `JSONRPC` | Upstream JSON-RPC endpoint |
| `--private-key` | `PRIVATE_KEY` | Key used to sign relayed transactions |
| `--escrow-address` | `ESCROW_ADDRESS` | The only escrow contract the relayer will call |
| `--listen` | `LISTEN` | Local bind address (default `127.0.0.1:8546`) |
| `--min-entitlement` | `MIN_ENTITLEMENT` | The smallest entitlement in wei the relayer sponsors (default `1000000000000000000000`, 1000 ZIL) |
| `--max-fee-per-gas` | `MAX_FEE_PER_GAS` | the gas ceiling in wei; required |
| `--max-priority-fee-per-gas` | `MAX_PRIORITY_FEE_PER_GAS` | the tip in wei, capped at the ceiling (default 1 gwei) |
| `--batch-size` | `BATCH_SIZE` | claims per transaction (default 20) |
| `--multicall` | `MULTICALL` | Multicall3 (default `0xcA11bde05977b3631167028862bE2a173976CA11`); without code there every claim goes out alone |
| `--gas-poll-secs` | `GAS_POLL_SECS` | seconds between checks of the pause and the base fee while claims wait (default 12, at least 1) |

## Lifecycle

`run()` connects upstream, reads the chain ID and the escrow's root, `DOMAIN` and `CLAIM_WINDOW`, initializes the signer, the rate limiter and the worker, then starts the server. Nothing is persisted: a restart clears the rate limits and the pending accounts and drops the queue. The escrow's `DOMAIN`, `CLAIM_WINDOW` and root are read only at startup, so restart the relayer after an upgrade of the escrow is executed.

It exits cleanly on SIGTERM / SIGHUP / SIGINT (or Ctrl-C on Windows). During shutdown, the RPC server stops accepting new connections, and the worker is given a **30-second graceful drain timeout** to process any already-queued claims before aborting.

## Testing

Core domain logic (Merkle proofs against the shared fixture, cryptographic extraction, request validation, pending accounts, batch encoding) is isolated and tested in-memory:

```bash
cargo test
```

`../scripts/rehearse.sh` runs the relayer against a deployed `L1Escrow` on anvil (optionally a mainnet fork): claims that wait above the gas ceiling and while the escrow is paused, then go out in one batch, a second pending claim refused, and an entitlement below the minimum refused.
