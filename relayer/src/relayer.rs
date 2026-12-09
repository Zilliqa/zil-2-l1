use std::{fmt::Display, sync::Arc, time::Duration};

mod claim_format;
mod eip712;
mod funds;
mod groth16;
mod worker;

use alloy::{
    primitives::{Address, B256, Bytes, TxKind, U256, keccak256},
    providers::{DynProvider, Provider, ProviderBuilder},
    rpc::types::TransactionRequest,
    signers::{Signer, local::PrivateKeySigner},
    sol,
    sol_types::SolValue,
    transports::http::reqwest::Url,
};
use anyhow::{Context, bail, ensure};
use clap::Parser;
use jsonrpsee::{
    RpcModule,
    server::{
        BatchRequestConfig, Server, ServerConfig, ServerHandle,
        middleware::http::ProxyGetRequestLayer,
    },
    types::{ErrorObjectOwned, Params},
};
use pacekeeper::{common::Decision, fixed::FixedRateLimiter};
use tokio::{
    sync::mpsc::{self, Permit, Sender, error::TrySendError},
    time::{sleep, timeout},
};
use tower_http::cors::CorsLayer;
use tracing::{error, info, warn};

use crate::{
    claim_format::{ClaimFormat, Leaf, Rules},
    funds::Funds,
};

/// Maximum queued claims (one request per account a day, `RATE_LIMIT_WINDOW`). Claims wait in the queue while the escrow is
/// paused or gas is above the ceiling (and a batch for the balance it needs, if the account was drained); the bound keeps a flood of requests from growing the relayer's memory without
/// limit. Once the queue is full, requests are refused (-32000) until it drains, before they use the account's 24 h
/// allowance.
const QUEUE_CAPACITY: usize = 86_400;
/// One request per window, whatever becomes of it: the allowance is never given back, and a claim that fails is
/// resubmitted the next day. It is counted by account, and for a ZK claim by the proof's public inputs
/// (`ValidatedClaim::allowance`). With the Merkle check, it bounds the RPC calls the requests can cause to one claim's
/// worth per listed key, or per proof of one, per day.
const RATE_LIMIT_WINDOW: Duration = Duration::from_hours(24);
/// The on-chain check of a request is tried this often, a short pause apart, before an RPC error refuses the request.
const CHECK_ATTEMPTS: u32 = 3;
const CHECK_RETRY_PAUSE: Duration = Duration::from_millis(500);
const SHUTDOWN_DRAIN_TIMEOUT: Duration = Duration::from_secs(30);

/// The largest request body: a ZK claim with its leaf and Merkle proof (~22 hashes) is ~2.6 KB with its JSON, and
/// 4 KiB leaves room for proofs of up to ~40 hashes.
const MAX_RPC_BODY_BYTES: u32 = 4_096;
const MAX_RPC_CONNECTIONS: u32 = 1_024;

// JSON-RPC error codes.
const RPC_INVALID_PARAMS: i32 = -32602;
const RPC_INTERNAL_ERROR: i32 = -32603;
/// The relayer cannot take the claim now: its balance does not pay for it (also `/ready`'s error), or the queue is full
/// or closed.
const RPC_UNAVAILABLE: i32 = -32000;
/// Rate limited: one request per account per 24 hours.
const RPC_RATE_LIMITED: i32 = -32002;

#[derive(Debug, Parser)]
#[command(about = "Relays authorized claims to L1Escrow")]
struct Args {
    /// The smallest entitlement (wei) the relayer sponsors, 1000 ZIL by default; smaller ones are claimed directly.
    /// The claim's leaf amount is checked first, locally; then what the claimant can claim now, on-chain.
    #[arg(
        long,
        env = "MIN_ENTITLEMENT",
        default_value = "1000000000000000000000"
    )]
    min_entitlement: U256,

    /// The gas ceiling in wei, the batches' maxFeePerGas; claims wait while the base fee is above it. Each claim the
    /// relayer holds reserves 480,000 gas at it from the balance (see the README's Funding).
    #[arg(long, env = "MAX_FEE_PER_GAS")]
    max_fee_per_gas: u128,

    /// The tip in wei, capped at the ceiling.
    #[arg(
        long,
        env = "MAX_PRIORITY_FEE_PER_GAS",
        default_value_t = 1_000_000_000
    )]
    max_priority_fee_per_gas: u128,

    /// Claims per transaction (through Multicall3).
    #[arg(long, env = "BATCH_SIZE", default_value_t = 20)]
    batch_size: usize,

    /// Multicall3's address; without code there, every claim goes out alone.
    #[arg(long, env = "MULTICALL", default_value_t = worker::MULTICALL3)]
    multicall: Address,

    /// Seconds between checks of the pause, the base fee and the relayer's balance (at least 1).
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
}

sol! {
    /// What the relayer reads from the escrow: its root and settings at startup (instead of being told, so they cannot
    /// differ), and what a claimant can claim now.
    #[sol(rpc)]
    interface IL1Escrow {
        function root() external view returns (bytes32);
        function DOMAIN() external view returns (uint256);
        function CLAIM_WINDOW() external view returns (uint64);
        function claimable(bytes32 accountKey, uint256 leafAmount, bytes32[] proof) external view returns (uint256);
        function proofPaid(uint256[4] pubSignals) external view returns (bool);
    }
}

struct ValidatedClaim {
    sender: Address,
    claimant: B256,
    calldata: Bytes,
    accepted_hash: B256,
    /// The leaf the claim carries.
    leaf: Leaf,
    /// What the request's allowance is counted by: the account's key, and for a ZK claim the hash of the proof's
    /// public inputs. A paid proof is public: counted by account, anyone could send it again and use up the
    /// allowance of the holder's new proof.
    allowance: B256,
    /// A ZK claim's public inputs, by which the escrow records a paid proof.
    proof_inputs: Option<[U256; 4]>,
}

#[derive(Clone)]
struct Relayer {
    limiter: Arc<FixedRateLimiter<B256>>,
    upstream: DynProvider,
    rules: Rules,
    queue: Sender<ValidatedClaim>,
    funds: Funds,
}

impl Relayer {
    /// What the claimant can claim now, read on-chain (corrections count), and whether a ZK claim's proof has been
    /// paid before; an RPC error is retried (`CHECK_ATTEMPTS`).
    async fn claimable_now(&self, claim: &ValidatedClaim) -> anyhow::Result<(U256, bool)> {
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

    async fn read_claimable(&self, claim: &ValidatedClaim) -> anyhow::Result<(U256, bool)> {
        let escrow = IL1Escrow::new(self.rules.escrow, &self.upstream);
        let amount = escrow
            .claimable(claim.claimant, claim.leaf.amount, claim.leaf.proof.clone())
            .call()
            .await
            .context("failed to query what the claimant can claim")?;
        // a paid proof only matters once a correction gives its account something to claim again
        let proof_paid = match claim.proof_inputs {
            Some(inputs) if !amount.is_zero() => escrow
                .proofPaid(inputs)
                .call()
                .await
                .context("failed to query whether the proof has been paid")?,
            _ => false,
        };
        Ok((amount, proof_paid))
    }

    /// Consumes the request's rate-limit allowance (1 request per 24h window).
    fn acquire_rate_limit(&self, allowance: &B256) -> anyhow::Result<()> {
        if let Decision::Denied { retry_after } = self.limiter.try_acquire(allowance)? {
            bail!("Retry after {} seconds", retry_after.as_secs());
        }
        Ok(())
    }

    /// Reserves a place in the queue, without waiting: a full queue refuses the request.
    fn reserve_queue_slot(&self) -> anyhow::Result<Permit<'_, ValidatedClaim>> {
        self.queue.try_reserve().map_err(|err| match err {
            TrySendError::Full(()) => anyhow::anyhow!("the relayer's queue is full; retry later"),
            TrySendError::Closed(()) => anyhow::anyhow!("claim processing queue is closed"),
        })
    }

    /// Enqueues a validated claim into its reserved place and returns its hash.
    fn enqueue_claim(permit: Permit<'_, ValidatedClaim>, claim: ValidatedClaim) -> String {
        let sender = claim.sender;
        let accepted_hash = claim.accepted_hash;
        permit.send(claim);
        info!(%sender, %accepted_hash, "accepted claim into relayer queue");
        accepted_hash.to_string()
    }
}

/// Refuses an entitlement the relayer does not sponsor, and a proof the escrow has paid before: it would revert.
fn check_entitlement(amount: U256, proof_paid: bool, min_entitlement: U256) -> anyhow::Result<()> {
    ensure!(!amount.is_zero(), "nothing to claim");
    ensure!(
        !proof_paid,
        "this proof has been paid before: a correction is claimed with a new proof from the ZKP app, for another destination"
    );
    ensure!(
        amount >= min_entitlement,
        "entitlement {amount} wei is below the relayer's minimum {min_entitlement}; claim it directly"
    );
    Ok(())
}

/// Validates an incoming `zil_sendTransaction` request against calldata format,
/// address consistency, the leaf's Merkle proof and minimum, and cryptographic proof/signature. Everything here is
/// local: a request that fails it costs no RPC call.
fn validate_send_transaction(
    tx: TransactionRequest,
    rules: &Rules,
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
        leaf.proves(claimant, rules.root),
        "{from} is not in the migration list (a key added or raised by a correction only is claimed directly)"
    );
    ensure!(
        leaf.amount >= rules.min_entitlement,
        "entitlement {} wei is below the relayer's minimum {}; claim it directly",
        leaf.amount,
        rules.min_entitlement
    );

    format.validate_calldata(&calldata, rules)?;

    let proof_inputs = format.public_inputs(&calldata)?;
    // the escrow's key of a paid proof: keccak256(abi.encode(pubSignals))
    let allowance = proof_inputs.map_or(claimant, |inputs| keccak256(inputs.abi_encode()));
    let accepted_hash = keccak256(&calldata);
    Ok(ValidatedClaim {
        sender,
        claimant,
        calldata,
        accepted_hash,
        leaf,
        allowance,
        proof_inputs,
    })
}

async fn send_transaction(relayer: &Relayer, params: Params<'static>) -> RpcResult {
    // params must be a one-element array: [<TransactionRequest>]
    let (tx,) = params.parse::<(TransactionRequest,)>()?;

    let claim = validate_send_transaction(tx, &relayer.rules)
        .map_err(|e| rpc_error(RPC_INVALID_PARAMS, e))?;

    // before the rate limit, so neither a relayer that cannot pay for the claim nor a full queue uses the account's 24 h
    // allowance; a request refused later gives the claim's share of the balance back
    let reservation = relayer
        .funds
        .reserve()
        .map_err(|e| rpc_error(RPC_UNAVAILABLE, e))?;
    let permit = relayer
        .reserve_queue_slot()
        .map_err(|e| rpc_error(RPC_UNAVAILABLE, e))?;

    relayer
        .acquire_rate_limit(&claim.allowance)
        .map_err(|e| rpc_error(RPC_RATE_LIMITED, e))?;

    // from here the allowance is used, whatever becomes of the claim
    let (amount, proof_paid) = relayer
        .claimable_now(&claim)
        .await
        .map_err(|e| rpc_error(RPC_INTERNAL_ERROR, e))?;
    check_entitlement(amount, proof_paid, relayer.rules.min_entitlement)
        .map_err(|e| rpc_error(RPC_INTERNAL_ERROR, e))?;

    reservation.keep();
    Ok(Relayer::enqueue_claim(permit, claim))
}

type RpcResult = Result<String, ErrorObjectOwned>;

fn rpc_error(code: i32, err: impl Display) -> ErrorObjectOwned {
    ErrorObjectOwned::owned(code, err.to_string(), None::<()>)
}

/// Serves JSON-RPC over HTTP (`zil_sendTransaction`, on any path), `GET /health` (200 while it serves: the liveness
/// probe, which must not restart a relayer that only waits for funds) and `GET /ready` (200 while the relayer can take
/// a claim, i.e. its balance pays for the claims it holds and one more, else 500: the readiness probe, the gateway's
/// health check and the app's check).
async fn start_server(relayer: Relayer, listen: &str) -> anyhow::Result<ServerHandle> {
    let mut module = RpcModule::new(relayer);
    module.register_async_method("zil_sendTransaction", |params, relayer, _| async move {
        send_transaction(&relayer, params).await
    })?;
    module.register_method("system_health", |_, _, _| "ok")?;
    module.register_method("system_ready", |_, relayer, _| {
        if relayer.funds.is_ready() {
            Ok("ok")
        } else {
            Err(rpc_error(
                RPC_UNAVAILABLE,
                "the relayer cannot pay for more claims now: its balance does not cover the claims it holds and one more at the gas ceiling",
            ))
        }
    })?;

    let config = ServerConfig::builder()
        .http_only()
        .max_response_body_size(MAX_RPC_BODY_BYTES)
        .max_request_body_size(MAX_RPC_BODY_BYTES)
        .max_connections(MAX_RPC_CONNECTIONS)
        .max_subscriptions_per_connection(0)
        .set_batch_request_config(BatchRequestConfig::Disabled)
        .build();
    let http_middleware = tower::ServiceBuilder::new()
        .layer(CorsLayer::permissive())
        .layer(ProxyGetRequestLayer::new([
            ("/health", "system_health"),
            ("/ready", "system_ready"),
        ])?);

    let server = Server::builder()
        .set_config(config)
        .set_http_middleware(http_middleware)
        .build(listen)
        .await
        .with_context(|| format!("failed to bind server on {listen}"))?;

    Ok(server.start(module))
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
    let root = escrow
        .root()
        .call()
        .await
        .context("failed to read the escrow's root")?;
    ensure!(
        !root.is_zero(),
        "the escrow has no root yet: start the relayer once claims open"
    );
    let limiter = Arc::new(FixedRateLimiter::<B256>::new(1, RATE_LIMIT_WINDOW)?);
    let rules = Rules {
        root,
        min_entitlement: args.min_entitlement,
        chain_id,
        escrow: args.escrow_address,
        claim_window: escrow
            .CLAIM_WINDOW()
            .call()
            .await
            .context("failed to read the escrow's CLAIM_WINDOW")?,
        zk_domain: escrow
            .DOMAIN()
            .call()
            .await
            .context("failed to read the escrow's DOMAIN")?,
    };

    let (queue, receiver) = mpsc::channel(QUEUE_CAPACITY);
    let has_multicall = upstream
        .get_code_at(args.multicall)
        .await
        .context("failed to read Multicall3's code")?
        .len()
        > 0;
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
    let funds = Funds::new(upstream.clone(), signer.address(), args.max_fee_per_gas).await?;
    let _poller = funds.spawn_poller(config.poll);
    let mut worker = worker::spawn_worker(
        receiver,
        upstream.clone(),
        chain_id,
        args.escrow_address,
        signer.clone(),
        config,
        funds.clone(),
    );

    info!(
        chain_id,
        escrow = %args.escrow_address,
        relayer = %signer.address(),
        claim_window = rules.claim_window,
        zk_domain = %rules.zk_domain,
        min_entitlement = %args.min_entitlement,
        root = %rules.root,
        balance_per_claim = %funds.per_claim(),
        ready = funds.is_ready(),
        "relayer initialized"
    );

    let relayer = Relayer {
        limiter,
        upstream,
        rules,
        queue,
        funds,
    };

    let handle = start_server(relayer.clone(), &args.listen).await?;
    info!(listen = %args.listen, "relayer JSON-RPC server listening");

    tokio::select! {
        _ = shutdown_signal() => {}
        result = &mut worker => {
            match result {
                Ok(()) => warn!("claim worker exited unexpectedly"),
                Err(err) => error!(error = %err, "claim worker panicked"),
            }
        }
        _ = handle.clone().stopped() => warn!("JSON-RPC server exited unexpectedly"),
    }

    // Shutdown the server
    let _ = handle.stop();
    handle.stopped().await;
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
    use alloy::primitives::U256;

    use super::check_entitlement;
    use crate::claim_format::ClaimFormat;

    #[test]
    fn sponsors_an_entitlement_at_the_minimum_whose_proof_has_not_been_paid() {
        let minimum = U256::from(1_000u64);
        let refusal = |amount: u64, proof_paid| check_entitlement(U256::from(amount), proof_paid, minimum).unwrap_err().to_string();
        assert!(check_entitlement(minimum, false, minimum).is_ok());
        assert_eq!(refusal(0, false), "nothing to claim");
        assert!(refusal(999, false).contains("below the relayer's minimum"));
        // a correction of a legacy account that has claimed: its paid proof is refused, whatever the amount
        assert!(refusal(1_000, true).contains("this proof has been paid"));
        assert!(refusal(999, true).contains("this proof has been paid"));
    }

    #[test]
    fn claim_format_rejects_short_or_unknown_selector() {
        assert!(ClaimFormat::from_calldata(&[0x01, 0x02]).is_err());
        assert!(ClaimFormat::from_calldata(&[0xff, 0xff, 0xff, 0xff]).is_err());
    }
}
