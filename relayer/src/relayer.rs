use std::{
    fmt::Display,
    path::PathBuf,
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

mod claim_format;
mod eip712;
mod groth16;
mod pending;
mod worker;

use alloy::{
    primitives::{Address, B256, Bytes, TxKind, U256, keccak256},
    providers::{DynProvider, Provider, ProviderBuilder},
    rpc::types::TransactionRequest,
    signers::{Signer, local::PrivateKeySigner},
    sol,
    sol_types::SolError,
    transports::{TransportError, http::reqwest::Url},
};
use anyhow::{Context, bail, ensure};
use axum::{
    Json, Router,
    extract::{DefaultBodyLimit, State},
    routing::{get, post},
};
use clap::Parser;
use http::HeaderValue;
use pacekeeper::{common::Decision, fixed::FixedRateLimiter};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::{
    net::TcpListener,
    sync::mpsc::{self, Permit, Sender, error::TrySendError},
    task::JoinHandle,
    time::{sleep, timeout},
};
use tower::limit::GlobalConcurrencyLimitLayer;
use tower_http::{cors::CorsLayer, services::ServeDir, set_header::SetResponseHeaderLayer};
use tracing::{error, info, warn};

use crate::{
    claim_format::{ClaimFormat, Leaf, Rules},
    pending::{PendingClaims, PendingGuard},
};

/// Maximum queued claims. Claims wait in the queue while the escrow is paused or gas is above the ceiling; once it is
/// full, requests are refused (-32000) until it drains, before they use the account's 24 h allowance.
const QUEUE_CAPACITY: usize = 86_400;
/// One request per claimant per window: with the Merkle check, it bounds the RPC
/// calls the requests can cause to one per listed key per day. A claim the relayer drops for a reason of its own gives
/// the allowance back (`PendingGuard`).
const RATE_LIMIT_WINDOW: Duration = Duration::from_secs(24 * 60 * 60);
/// An EIP-712 claim whose signature expires in the queue gets its allowance back only if it had at least this long
/// left when accepted: below the app's 6-day signatures, so a claim that expires in
/// a long queue gets it back, while a claim requeued by short deadlines expires at most every 50 minutes.
const MIN_REFUNDED_LIFETIME: Duration = Duration::from_secs(50 * 60);
/// The on-chain check of a request is tried this often, a short pause apart, before an RPC error refuses the request;
/// the allowance then stays used, so an upstream that keeps failing cannot be called again and again.
const CHECK_ATTEMPTS: u32 = 3;
const CHECK_RETRY_PAUSE: Duration = Duration::from_millis(500);
const SHUTDOWN_DRAIN_TIMEOUT: Duration = Duration::from_secs(30);

/// The largest request body: a ZK claim with its leaf and Merkle proof (~22 hashes) is ~2.6 KB with its JSON, and
/// 4 KiB leaves room for proofs of up to ~40 hashes.
const MAX_RPC_BODY_BYTES: usize = 4_096;
const MAX_RPC_CONNECTIONS: usize = 1_024;

// JSON-RPC error codes.
const RPC_INVALID_PARAMS: i32 = -32602;
const RPC_INTERNAL_ERROR: i32 = -32603;
const RPC_QUEUE_CLOSED: i32 = -32000;
/// Rate limited: one request per account per 24 hours.
const RPC_RATE_LIMITED: i32 = -32002;
const RPC_CLAIM_PENDING: i32 = -32003;

#[derive(Debug, Parser)]
#[command(about = "Relays authorized claims to L1Escrow")]
struct Args {
    /// The smallest entitlement (wei) the relayer sponsors, 1000 ZIL by default; smaller ones are claimed directly.
    /// The claim's leaf amount is checked first, locally; then what the claimant can claim now, on-chain.
    #[arg(long, env = "MIN_ENTITLEMENT", default_value = "1000000000000000000000")]
    min_entitlement: U256,

    /// The gas ceiling in wei, the batches' maxFeePerGas; claims wait while the base fee is above it.
    #[arg(long, env = "MAX_FEE_PER_GAS")]
    max_fee_per_gas: u128,

    /// The tip in wei, capped at the ceiling.
    #[arg(long, env = "MAX_PRIORITY_FEE_PER_GAS", default_value_t = 1_000_000_000)]
    max_priority_fee_per_gas: u128,

    /// Claims per transaction (through Multicall3).
    #[arg(long, env = "BATCH_SIZE", default_value_t = 20)]
    batch_size: usize,

    /// Multicall3's address; without code there, every claim goes out alone.
    #[arg(long, env = "MULTICALL", default_value_t = worker::MULTICALL3)]
    multicall: Address,

    /// Seconds between checks of the pause and the base fee while claims wait (at least 1).
    #[arg(long, env = "GAS_POLL_SECS", default_value_t = 12, value_parser = clap::value_parser!(u64).range(1..))]
    gas_poll_secs: u64,

    /// Upstream Geth-compatible JSON-RPC endpoint.
    #[arg(long, env = "JSONRPC")]
    jsonrpc: Url,

    /// Private key used to sign transactions submitted upstream.
    #[arg(long, env = "PRIVATE_KEY", hide_env_values = true)]
    private_key: PrivateKeySigner,

    /// Address of the only escrow contract this relayer will call.
    #[arg(long, env = "ESCROW_ADDRESS")]
    escrow_address: Address,

    /// Local JSON-RPC listen address.
    #[arg(long, env = "LISTEN", default_value = "127.0.0.1:8546")]
    listen: String,

    /// Path to the claims app.
    #[arg(long, env = "FLUTTER_HTDOCS")]
    flutter_htdocs: PathBuf,
}

sol! {
    #[sol(rpc)]
    interface IClaimable {
        function claimable(bytes32 accountKey, uint256 leafAmount, bytes32[] proof) external view returns (uint256);
    }

    /// The escrow's root and settings; the relayer reads them instead of being told, so they cannot differ.
    #[sol(rpc)]
    interface IL1Escrow {
        function root() external view returns (bytes32);
        function DOMAIN() external view returns (uint256);
        function CLAIM_WINDOW() external view returns (uint64);
    }

    /// The reverts that are the relayer's delay or the escrow's state, not the claim's: L1Escrow's and OpenZeppelin
    /// Pausable's.
    error SignatureExpired();
    error EnforcedPause();
}

/// The migration list a claim's leaf must be in, checked locally before any RPC call.
#[derive(Clone, Copy)]
struct MigrationList {
    root: B256,
    min_entitlement: U256,
}

struct ValidatedClaim {
    sender: Address,
    claimant: B256,
    calldata: Bytes,
    accepted_hash: B256,
    /// The leaf the claim carries.
    leaf: Leaf,
    /// An EIP-712 claim with at least `MIN_REFUNDED_LIFETIME` left when accepted.
    long_lived: bool,
}

/// A claim in the queue; it holds its claimant's key, and the account's allowance until settled, while the worker
/// handles it.
struct QueuedClaim {
    claim: ValidatedClaim,
    guard: PendingGuard,
}

/// After a failed simulation: settles the claim (its allowance stays used) if it reverted for a reason of its own,
/// e.g. nothing left to claim. It stays unsettled, so dropping it gives the allowance back, if the RPC failed, the
/// escrow is paused, or its signature expired in the queue although it was long-lived when accepted.
fn settle_failed_simulation(queued: &mut QueuedClaim, err: &TransportError) {
    // a node's revert: code 3 (geth and its kin) or a message that says so, in any case
    let Some(payload) = err
        .as_error_resp()
        .filter(|payload| payload.code == 3 || payload.message.to_lowercase().contains("revert"))
    else {
        return;
    };
    let selector = payload.as_revert_data().and_then(|data| data.get(..4).map(|s| [s[0], s[1], s[2], s[3]]));
    let relayers_reason = selector == Some(EnforcedPause::SELECTOR)
        || (selector == Some(SignatureExpired::SELECTOR) && queued.claim.long_lived);
    if !relayers_reason {
        queued.guard.settle();
    }
}

#[derive(Clone)]
struct Relayer {
    pending: PendingClaims,
    limiter: Arc<FixedRateLimiter<B256>>,
    upstream: DynProvider,
    rules: Rules,
    min_entitlement: U256,
    queue: Sender<QueuedClaim>,
    list: MigrationList,
}

impl Relayer {
    /// Validates an incoming `zil_sendTransaction` request before reserving its claimant or enqueueing it.
    fn validate_request(&self, tx: TransactionRequest) -> anyhow::Result<ValidatedClaim> {
        validate_send_transaction(tx, &self.rules, &self.list)
    }

    /// What the claimant can claim now, read on-chain (corrections count); an RPC error is retried
    /// (`CHECK_ATTEMPTS`).
    async fn claimable_now(&self, claim: &ValidatedClaim) -> anyhow::Result<U256> {
        let mut attempt = 1;
        loop {
            match self.read_claimable(claim).await {
                Err(err) if attempt < CHECK_ATTEMPTS => {
                    warn!(sender = %claim.sender, attempt, error = %err, "on-chain check failed; retrying");
                    attempt += 1;
                    sleep(CHECK_RETRY_PAUSE).await;
                }
                result => return result,
            }
        }
    }

    async fn read_claimable(&self, claim: &ValidatedClaim) -> anyhow::Result<U256> {
        IClaimable::new(self.rules.escrow, &self.upstream)
            .claimable(claim.claimant, claim.leaf.amount, claim.leaf.proof.clone())
            .call()
            .await
            .context("failed to query what the claimant can claim")
    }

    /// Refuses an entitlement the relayer does not sponsor.
    fn check_entitlement(&self, amount: U256) -> anyhow::Result<()> {
        ensure!(!amount.is_zero(), "nothing to claim");
        ensure!(
            amount >= self.min_entitlement,
            "entitlement {amount} wei is below the relayer's minimum {}; claim it directly",
            self.min_entitlement
        );
        Ok(())
    }

    /// Consumes the claimant's rate-limit allowance (1 request per 24h window).
    fn acquire_rate_limit(&self, claimant: &B256) -> anyhow::Result<()> {
        if let Decision::Denied { retry_after } = self.limiter.try_acquire(claimant)? {
            bail!("Retry after {} seconds", retry_after.as_secs());
        }
        Ok(())
    }

    /// Reserves the claimant: one pending claim per key.
    fn acquire_pending(&self, claimant: B256) -> anyhow::Result<PendingGuard> {
        PendingGuard::new(&self.pending, claimant)
            .context("a claim of this account is already pending")
    }

    /// Reserves a place in the queue, without waiting: a full queue refuses the request.
    fn reserve_queue_slot(&self) -> anyhow::Result<Permit<'_, QueuedClaim>> {
        self.queue.try_reserve().map_err(|err| match err {
            TrySendError::Full(()) => anyhow::anyhow!("the relayer's queue is full; retry later"),
            TrySendError::Closed(()) => anyhow::anyhow!("claim processing queue is closed"),
        })
    }

    /// Enqueues a validated claim into its reserved place and returns its hash.
    fn enqueue_claim(permit: Permit<'_, QueuedClaim>, claim: ValidatedClaim, guard: PendingGuard) -> String {
        let sender = claim.sender;
        let accepted_hash = claim.accepted_hash;
        permit.send(QueuedClaim { claim, guard });
        info!(%sender, %accepted_hash, "accepted claim into relayer queue");
        accepted_hash.to_string()
    }
}

/// Validates an incoming `zil_sendTransaction` request against calldata format,
/// address consistency, the leaf's Merkle proof and minimum, and cryptographic proof/signature. Everything here is
/// local: a request that fails it costs no RPC call.
fn validate_send_transaction(
    tx: TransactionRequest,
    rules: &Rules,
    list: &MigrationList,
) -> anyhow::Result<ValidatedClaim> {
    let sender = tx
        .from
        .context("zil_sendTransaction requires a `from` address")?;

    let receiver = match tx.to {
        Some(TxKind::Call(addr)) => addr,
        _ => bail!("zil_sendTransaction requires a valid `to` address"),
    };

    let calldata = match tx.input.into_input() {
        Some(bytes) if !bytes.is_empty() => bytes,
        _ => bail!("zil_sendTransaction requires non-empty calldata"),
    };

    let format = ClaimFormat::from_calldata(&calldata)?;
    let (from, to) = format.extract_accounts(&calldata)?;
    ensure!(
        sender == from && receiver == to,
        "transaction from/to addresses do not match claim calldata"
    );

    let claimant = keccak256(from);
    let leaf = format.extract_leaf(&calldata)?;
    ensure!(
        leaf.proves(claimant, list.root),
        "{from} is not in the migration list (a key added or raised by a correction only is claimed directly)"
    );
    ensure!(
        leaf.amount >= list.min_entitlement,
        "entitlement {} wei is below the relayer's minimum {}; claim it directly",
        leaf.amount,
        list.min_entitlement
    );

    format.validate_calldata(&calldata, rules)?;

    let now = SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs();
    let long_lived = format
        .deadline(&calldata)?
        .is_some_and(|deadline| deadline >= now.saturating_add(MIN_REFUNDED_LIFETIME.as_secs()));
    let accepted_hash = keccak256(&calldata);
    Ok(ValidatedClaim {
        sender,
        claimant,
        calldata,
        accepted_hash,
        leaf,
        long_lived,
    })
}

async fn rpc(State(relayer): State<Arc<Relayer>>, Json(req): Json<RpcRequest>) -> Json<Value> {
    let result = match req.method.as_str() {
        "zil_sendTransaction" => send_transaction(&relayer, req.params).await,
        _ => Err(rpc_error(-32601, "method not found")),
    };

    Json(match result {
        Ok(result) => json!({ "jsonrpc": "2.0", "id": req.id, "result": result }),
        Err((code, message)) => json!({
            "jsonrpc": "2.0",
            "id": req.id,
            "error": { "code": code, "message": message }
        }),
    })
}

async fn send_transaction(relayer: &Relayer, params: Value) -> RpcResult {
    // params must be a one-element array: [<TransactionRequest>]
    let (tx,) = serde_json::from_value::<(TransactionRequest,)>(params)
        .map_err(|e| rpc_error(RPC_INVALID_PARAMS, e))?;

    let claim = relayer
        .validate_request(tx)
        .map_err(|e| rpc_error(RPC_INVALID_PARAMS, e))?;

    let mut guard = relayer
        .acquire_pending(claim.claimant)
        .map_err(|e| rpc_error(RPC_CLAIM_PENDING, e))?;

    // before the rate limit, so a full queue does not use the account's 24 h allowance
    let permit = relayer
        .reserve_queue_slot()
        .map_err(|e| rpc_error(RPC_QUEUE_CLOSED, e))?;

    relayer
        .acquire_rate_limit(&claim.claimant)
        .map_err(|e| rpc_error(RPC_RATE_LIMITED, e))?;

    // an RPC error that outlasts the retries keeps the allowance used: requests cannot keep a failing upstream busy
    let amount = relayer
        .claimable_now(&claim)
        .await
        .map_err(|e| rpc_error(RPC_INTERNAL_ERROR, e))?;
    // from here the claim holds the account's allowance: a refusal settles it, a drop by the relayer gives it back
    guard.hold_allowance(relayer.limiter.clone());
    if let Err(e) = relayer.check_entitlement(amount) {
        guard.settle();
        return Err(rpc_error(RPC_INTERNAL_ERROR, e));
    }

    Ok(Value::String(Relayer::enqueue_claim(permit, claim, guard)))
}

type RpcResult = Result<Value, (i32, String)>;

fn rpc_error(code: i32, err: impl Display) -> (i32, String) {
    (code, err.to_string())
}

#[derive(Deserialize)]
struct RpcRequest {
    method: String,
    #[serde(default)]
    params: Value,
    #[serde(default)]
    id: Value,
}

/// Serves `GET /health`, static files from `htdocs`, and `POST /` JSON-RPC (`zil_sendTransaction`).
async fn start_server(
    relayer: Relayer,
    listen: &str,
    htdocs: &PathBuf,
) -> anyhow::Result<JoinHandle<anyhow::Result<()>>> {
    let app = Router::new()
        .route("/health", get(|| async { "ok" }))
        // POST / -> JSON-RPC, GET / -> index.html
        .route("/rpc", post(rpc))
        .fallback_service(ServeDir::new(htdocs))
        .with_state(Arc::new(relayer))
        .layer(DefaultBodyLimit::max(MAX_RPC_BODY_BYTES))
        .layer(GlobalConcurrencyLimitLayer::new(MAX_RPC_CONNECTIONS))
        .layer(SetResponseHeaderLayer::overriding(
            http::header::CACHE_CONTROL,
            HeaderValue::from_static("no-store"),
        ))
        .layer(CorsLayer::permissive());

    let listener = TcpListener::bind(listen)
        .await
        .with_context(|| format!("failed to bind server on {listen}"))?;

    Ok(tokio::spawn(async move {
        axum::serve(listener, app).await?;
        Ok(())
    }))
}

#[cfg(unix)]
async fn shutdown_signal() {
    use tokio::signal::unix::{SignalKind, signal};

    let mut sigterm = signal(SignalKind::terminate()).expect("failed to install SIGTERM handler");
    let mut sighup = signal(SignalKind::hangup()).expect("failed to install SIGHUP handler");

    tokio::select! {
        _ = sigterm.recv() => info!("received SIGTERM, starting graceful shutdown"),
        _ = sighup.recv() => info!("received SIGHUP, starting graceful shutdown"),
        _ = tokio::signal::ctrl_c() => info!("received SIGINT, starting graceful shutdown"),
    }
}

#[cfg(not(unix))]
async fn shutdown_signal() {
    let _ = tokio::signal::ctrl_c().await;
    info!("received Ctrl-C, starting graceful shutdown");
}

async fn run(args: Args) -> anyhow::Result<()> {
    let rpc_url = args.jsonrpc;
    let upstream = ProviderBuilder::new().connect_http(rpc_url).erased();

    let chain_id = upstream
        .get_chain_id()
        .await
        .context("failed to query chain_id from upstream RPC")?;

    let signer = Arc::new(args.private_key.with_chain_id(Some(chain_id)));
    // the root is fixed once set: read once, so checking a claim's leaf needs no RPC call
    let escrow = IL1Escrow::new(args.escrow_address, &upstream);
    let root = escrow.root().call().await.context("failed to read the escrow's root")?;
    ensure!(!root.is_zero(), "the escrow has no root yet: start the relayer once claims open");
    let list = MigrationList { root, min_entitlement: args.min_entitlement };
    let limiter = Arc::new(FixedRateLimiter::<B256>::new(1, RATE_LIMIT_WINDOW)?);
    let rules = Rules {
        chain_id,
        escrow: args.escrow_address,
        claim_window: escrow.CLAIM_WINDOW().call().await.context("failed to read the escrow's CLAIM_WINDOW")?,
        zk_domain: escrow.DOMAIN().call().await.context("failed to read the escrow's DOMAIN")?,
    };

    let (queue, receiver) = mpsc::channel(QUEUE_CAPACITY);
    let has_multicall = upstream.get_code_at(args.multicall).await.context("failed to read Multicall3's code")?.len() > 0;
    if !has_multicall {
        warn!(multicall = %args.multicall, "no Multicall3 on this chain: every claim goes out alone");
    }
    let config = worker::BatchConfig {
        max_fee_per_gas: args.max_fee_per_gas,
        max_priority_fee_per_gas: args.max_priority_fee_per_gas,
        batch_size: args.batch_size,
        multicall: has_multicall.then_some(args.multicall),
        poll: Duration::from_secs(args.gas_poll_secs),
    };
    info!(?config, "batching");
    let mut worker = worker::spawn_worker(receiver, upstream.clone(), chain_id, args.escrow_address, signer.clone(), config);

    info!(
        chain_id,
        escrow = %args.escrow_address,
        relayer = %signer.address(),
        claim_window = rules.claim_window,
        zk_domain = %rules.zk_domain,
        min_entitlement = %args.min_entitlement,
        root = %list.root,
        "relayer initialized"
    );

    let relayer = Relayer {
        pending: PendingClaims::default(),
        limiter,
        upstream,
        rules,
        min_entitlement: args.min_entitlement,
        queue,
        list,
    };

    let mut handle = start_server(relayer.clone(), &args.listen, &args.flutter_htdocs).await?;
    info!(listen = %args.listen, "relayer JSON-RPC server listening");

    tokio::select! {
        _ = shutdown_signal() => {}
        result = &mut worker => {
            match result {
                Ok(()) => warn!("claim worker exited unexpectedly"),
                Err(err) => error!(error = %err, "claim worker panicked"),
            }
        }
        result = &mut handle => {
            match result {
                Ok(Ok(())) => warn!("JSON-RPC server exited unexpectedly"),
                Ok(Err(err)) => error!(error = %err, "JSON-RPC server failed"),
                Err(err) => error!(error = %err, "JSON-RPC server task panicked"),
            }
        }
    }

    // Shutdown the server
    handle.abort();
    // Drop the remaining queue sender so the worker drains pending claims and exits.
    drop(relayer);
    if timeout(SHUTDOWN_DRAIN_TIMEOUT, &mut worker).await.is_err() {
        warn!("timed out draining claim queue; aborting worker");
        worker.abort();
        let _ = worker.await;
    }

    Ok(())
}

fn main() -> anyhow::Result<()> {
    let args = Args::parse();

    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info")),
        )
        .init();

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .thread_name("relayer")
        .build()
        .context("failed to build Tokio runtime")?;

    runtime.block_on(run(args))
}

#[cfg(test)]
mod tests {
    use crate::claim_format::ClaimFormat;

    mod allowance {
        use alloy::{
            hex,
            transports::{TransportError, TransportErrorKind},
        };
        use pacekeeper::{common::Decision, fixed::FixedRateLimiter};

        use super::super::*;

        const CLAIMANT: B256 = B256::repeat_byte(1);

        /// A node's error reply, as JSON.
        fn error_reply(reply: Value) -> TransportError {
            TransportError::ErrorResp(serde_json::from_value(reply).unwrap())
        }

        fn revert(data: Option<String>) -> TransportError {
            match data {
                Some(data) => error_reply(json!({"code": 3, "message": "execution reverted", "data": data})),
                None => error_reply(json!({"code": 3, "message": "execution reverted"})),
            }
        }

        fn reverts_with(selector: [u8; 4]) -> TransportError {
            revert(Some(hex::encode_prefixed(selector)))
        }

        /// Whether dropping a queued claim after its simulation failed with `err` gives its allowance back.
        fn given_back(long_lived: bool, err: TransportError) -> bool {
            let limiter = Arc::new(FixedRateLimiter::<B256>::new(1, RATE_LIMIT_WINDOW).unwrap());
            let mut guard = PendingGuard::new(&PendingClaims::default(), CLAIMANT).unwrap();
            assert!(matches!(limiter.try_acquire(&CLAIMANT).unwrap(), Decision::Allowed { .. }));
            guard.hold_allowance(limiter.clone());
            let claim = ValidatedClaim {
                sender: Address::ZERO,
                claimant: CLAIMANT,
                calldata: Bytes::new(),
                accepted_hash: B256::ZERO,
                leaf: Leaf::default(),
                long_lived,
            };
            let mut queued = QueuedClaim { claim, guard };
            settle_failed_simulation(&mut queued, &err);
            drop(queued);
            matches!(limiter.try_acquire(&CLAIMANT).unwrap(), Decision::Allowed { .. })
        }

        #[test]
        fn the_claims_own_reverts_keep_the_allowance_used() {
            // NothingToClaim(): paid meanwhile, e.g. claimed directly
            assert!(!given_back(true, revert(Some("0x969bf728".into()))));
            // a revert without data
            assert!(!given_back(true, revert(None)));
            // a revert another node words differently
            assert!(!given_back(true, error_reply(json!({"code": -32000, "message": "Reverted", "data": "0x969bf728"}))));
            assert!(!given_back(true, error_reply(json!({"code": 3, "message": "execution failed", "data": "0x969bf728"}))));
            // a signature that was short-lived when accepted
            assert!(!given_back(false, reverts_with(SignatureExpired::SELECTOR)));
        }

        #[test]
        fn the_relayers_reasons_give_the_allowance_back() {
            assert!(given_back(true, reverts_with(SignatureExpired::SELECTOR)));
            assert!(given_back(false, reverts_with(EnforcedPause::SELECTOR)));
            assert!(given_back(true, TransportErrorKind::backend_gone()));
            assert!(given_back(true, error_reply(json!({"code": -32005, "message": "limit exceeded"}))));
        }
    }

    #[test]
    fn claim_format_rejects_short_or_unknown_selector() {
        assert!(ClaimFormat::from_calldata(&[0x01, 0x02]).is_err());
        assert!(ClaimFormat::from_calldata(&[0xff, 0xff, 0xff, 0xff]).is_err());
    }
}
