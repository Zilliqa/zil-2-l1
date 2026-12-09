# ZIL Claim Relayer

A small JSON-RPC sidecar that accepts *authorized* claims to `L1Escrow` (`../contracts/src/L1Escrow_v1.sol`) from claimants, validates them locally, and relays them as signed transactions to an Ethereum node, paying their gas. Every claim carries its leaf amount and Merkle proof. Claims wait while the escrow is paused or the base fee is above the gas ceiling, and go out in batches through Multicall3; the relayer takes a claim only while its balance pays for every claim it holds and that one.

## Pipeline

For each incoming `zil_sendTransaction` request:

1. **Parse & validate shape** (`validate_send_transaction`) — `from`/`to` must be present and must match the `(from, to)` accounts encoded in the calldata. The 4-byte selector is parsed into a `ClaimFormat` (EIP-712 or Groth16, each with the account's leaf).
2. **Eligibility, locally** — the claim's leaf must prove `keccak256(from)` against the escrow's root (read once at startup; the relayer refuses to start before the root is set) with an amount of at least `--min-entitlement`; the amount checked is the leaf's, not a correction's. A key that is not in the list fails here, before any RPC call; so does a key added by a correction only, which is claimed directly.
3. **Cryptographic validation** — the signature or zero-knowledge proof must be valid and bound to the escrow: the EIP-712 domain (name `L1Escrow`, `chain_id`, escrow address) and a deadline within the escrow's `CLAIM_WINDOW`, or the ZK proof's `domain` equal to the escrow's `DOMAIN`. The relayer reads both from the escrow at startup.
4. **Funds and queue place** — the claim reserves its share of the relayer's balance: a relayer whose balance does not pay for the claims it holds and this one (see [Funding](#funding)) refuses the request (error -32000). Then a place in the queue is reserved without waiting, and a full queue refuses the request (error -32000). Both come before step 5, so the account's allowance is not used; a request refused later gives the share back.
5. **Rate limit** (`acquire_rate_limit`) — one request per account per 24 hours (error -32002), held in memory. A ZK claim's allowance is counted by its proof's public inputs instead: a paid proof is public, and anyone sending it again would otherwise use up the allowance of the holder's new proof. From here the request has used the allowance, and it stays used whatever becomes of the claim: refused in step 6, paid, or dropped by the worker (a revert in simulation, an RPC error, a transaction that failed, reverted or was not mined in time). A claim that fails is resubmitted the next day. With step 2, requests can cause at most one claim's worth of RPC calls per listed account, or per proof of one, per day.
6. **Entitlement check** (`check_entitlement`) — what the account can claim now, read on-chain (`claimable(key, leafAmount, proof)`, which counts corrections), must be at least `--min-entitlement`; smaller entitlements are claimed directly. A ZK claim whose proof the escrow has paid before (`proofPaid(pubSignals)`) is refused, because it would revert: a correction of a legacy account that has claimed is claimed with a new proof, for another destination. An RPC error is retried twice, half a second apart, before the request is refused.
7. **Enqueue** (`enqueue_claim`) — the claim goes into its reserved place in the bounded channel (capacity: 86,400; claims wait in it while the escrow is paused or gas is above the ceiling); the RPC returns `keccak256(data)` as the acceptance hash.

The worker (`worker::spawn_worker`):

1. **Waits** — while the escrow is paused (`paused()`) or the latest base fee is above `--max-fee-per-gas` (the ceiling), claims stay in the queue; both are read every `--gas-poll-secs`. A batch also waits until the balance pays for it at the ceiling, which only happens if the account was drained from outside.
2. **Batches** — up to `--batch-size` accounts' queued claims, including those that arrived during the wait; one claim per account, a later claim of an account replacing its earlier one (which would pass its own simulation but revert inside the batch).
3. **Simulates** each claim with `eth_estimateGas`; a failure drops it.
4. **Sends** one type-2 transaction: the claim itself if it is alone, else Multicall3's `aggregate3` with `allowFailure`, so a claim that reverts does not sink the others. `maxFeePerGas` is the ceiling, the tip `--max-priority-fee-per-gas`. The gas limit is the sum of the claims' estimates plus 20%, so no claim runs out of gas inside the batch.
5. **Waits for the receipt** (up to 30 minutes) and logs the transaction's status. It does not check each claim's outcome: a claimant whose claim failed checks their balance and retries the next day.

## JSON-RPC API

The server answers JSON-RPC over HTTP `POST` (on any path; the app uses `/rpc`), `GET /health` and `GET /ready`. `/health` (the `system_health` method) answers `"ok"` while the server runs: the liveness probe, which must not restart a relayer that waits for funds and drop its queue. `/ready` (`system_ready`) answers `"ok"` while the relayer can take a claim, i.e. its balance pays for the claims it holds and one more, and fails with status 500 and the reason otherwise: the app offers Gasless Submission only while it answers, and the readiness probe and the gateway's health check take the relayer out of service until then. It does not serve the claim app. Single claim method: `zil_sendTransaction`; batch requests are refused. It accepts an `eth_sendTransaction`-shaped object (`from`, `to`, `data`/`input`). Request bodies are capped at 4 KiB: a claim carries its leaf and Merkle proof (~22 hashes; the limit fits up to ~40).

Error codes:

| Code | Meaning |
|------|---------|
| `-32602` | Invalid params (bad shape, mismatched from/to, bad calldata, invalid deadline, a leaf that does not prove the key, or a leaf amount below the minimum) |
| `-32002` | Rate limited: one request per account, or per proof for a ZK claim, per 24 hours |
| `-32603` | Internal error (e.g., nothing to claim, a proof that has been paid before, an on-chain entitlement below the minimum, or an upstream RPC error) |
| `-32000` | The relayer's balance does not pay for the claims it holds and this one, or the queue is full or closed |

## Configuration

All flags can also be supplied via environment variables.

| Flag | Env | Description |
|------|-----|-------------|
| `--jsonrpc` | `JSONRPC` | Upstream JSON-RPC endpoint |
| `--private-key` | `PRIVATE_KEY` | Key used to sign relayed transactions |
| `--escrow-address` | `ESCROW_ADDRESS` | The only escrow contract the relayer will call |
| `--listen` | `LISTEN` | Local bind address (default `127.0.0.1:8546`) |
| `--min-entitlement` | `MIN_ENTITLEMENT` | The smallest entitlement in wei the relayer sponsors (default `1000000000000000000000`, 1000 ZIL) |
| `--max-fee-per-gas` | `MAX_FEE_PER_GAS` | the gas ceiling in wei; required. Each claim held reserves 480,000 gas at it from the balance ([Funding](#funding)) |
| `--max-priority-fee-per-gas` | `MAX_PRIORITY_FEE_PER_GAS` | the tip in wei, capped at the ceiling (default 1 gwei) |
| `--batch-size` | `BATCH_SIZE` | claims per transaction (default 20) |
| `--multicall` | `MULTICALL` | Multicall3 (default `0xcA11bde05977b3631167028862bE2a173976CA11`); without code there every claim goes out alone |
| `--gas-poll-secs` | `GAS_POLL_SECS` | seconds between checks of the pause, the base fee and the balance (default 12, at least 1) |

## Funding

The node refuses a transaction whose gas limit times its `maxFeePerGas` is more than the sender's balance, whatever the base fee, so the relayer counts each claim at its most: `--max-fee-per-gas` × 480,000 wei, a ZK claim of at most 400,000 gas (`../scripts/rehearse.sh` checks its estimate) plus the worker's 20% buffer (0.00096 ETH at a 2 gwei ceiling; the startup log prints it as `balance_per_claim`). It takes a claim only while its balance pays for every claim it holds (accepted, not yet mined or dropped) and that one: 0.0192 ETH takes 20 claims at 2 gwei, and more as the batches are mined, since they cost the actual gas at the actual price, which is less. A held claim reserves about 5 times what it costs when gas is low (a batch pays the base fee when it is sent plus the tip, and a claim in a batch uses about 100,000–350,000 gas), so the balance limits how many claims can wait while gas is above the ceiling: at 2 gwei, 1 ETH holds about 1,040. Otherwise requests are refused and `/ready` fails, until a batch is mined or the account is topped up; the relayer logs the change both ways and resumes by itself.

## Lifecycle

`run()` connects upstream, reads the chain ID and the escrow's root, `DOMAIN` and `CLAIM_WINDOW`, initializes the signer, the rate limiter and the worker, then starts the server. Nothing is persisted: a restart clears the rate limits and drops the queue. The escrow's `DOMAIN`, `CLAIM_WINDOW` and root are read only at startup, so restart the relayer after an upgrade of the escrow is executed.

It exits cleanly on SIGTERM / SIGHUP / SIGINT (or Ctrl-C on Windows). During shutdown, the RPC server stops accepting new connections, and the worker is given a **30-second graceful drain timeout** to process any already-queued claims before aborting.

## Testing

Core domain logic (Merkle proofs against the shared fixture, cryptographic extraction, request validation, batch collection and encoding) is isolated and tested in-memory:

```bash
cargo test
```

`../scripts/rehearse.sh` runs the relayer against a deployed `L1Escrow` on anvil (optionally a mainnet fork): without funds `/ready` fails (`/health` does not) and a request is refused without using its allowance; with one claim's worth the first request is taken and the next refused; claims wait above the gas ceiling, while the escrow is paused and, after the account is drained, for the balance their batch needs, then go out in one batch; a second request of an account is refused, and so is an entitlement below the minimum.
