//! The claim worker: claims wait in the queue while the escrow is paused or the base fee is above the gas ceiling,
//! then go out in batches through Multicall3 (`aggregate3` with `allowFailure`, so a claim that reverts does not sink
//! the others) as type-2 transactions whose `maxFeePerGas` is the ceiling.

use std::{collections::HashSet, sync::Arc, time::Duration};

use alloy::{
    consensus::{SignableTransaction, TxEip1559},
    eips::{BlockNumberOrTag, eip2718::Encodable2718},
    network::TxSigner,
    primitives::{Address, Bytes, Log, TxKind, U256, keccak256},
    providers::{DynProvider, Provider},
    rpc::types::TransactionRequest,
    signers::local::PrivateKeySigner,
    sol,
    sol_types::{SolCall, SolError},
    transports::TransportError,
};
use anyhow::Context as _;
use tokio::{sync::mpsc::Receiver, task::JoinHandle, time::sleep};
use tracing::{error, info, warn};

use crate::QueuedClaim;

/// Multicall3's address on Ethereum mainnet, Sepolia and most other chains.
pub const MULTICALL3: Address = alloy::primitives::address!("0xcA11bde05977b3631167028862bE2a173976CA11");

/// 20% safety buffer applied on top of upstream gas estimation.
const GAS_BUFFER_PERCENT: u64 = 120;
/// How long to wait for a batch's receipt; a transaction whose fee cap the base fee overtook may wait longer, and the
/// pending nonce keeps counting it.
const RECEIPT_TIMEOUT: Duration = Duration::from_secs(30 * 60);

sol! {
    struct Call3 {
        address target;
        bool allowFailure;
        bytes callData;
    }

    struct Result3 {
        bool success;
        bytes returnData;
    }

    function aggregate3(Call3[] calldata calls) external payable returns (Result3[] memory returnData);

    function paused() external view returns (bool);

    /// The reverts that are the relayer's delay or the escrow's state, not the claim's: L1Escrow's and OpenZeppelin
    /// Pausable's.
    error SignatureExpired();
    error EnforcedPause();
}

#[derive(Debug, Clone)]
pub struct BatchConfig {
    /// The gas ceiling: the transactions' maxFeePerGas; no claim goes out while the base fee is above it.
    pub max_fee_per_gas: u128,
    /// The tip, capped at the ceiling.
    pub max_priority_fee_per_gas: u128,
    /// Claims per transaction.
    pub batch_size: usize,
    /// Multicall3, if the chain has it; without it every claim goes out alone.
    pub multicall: Option<Address>,
    /// How often the pause and the base fee are checked while claims wait.
    pub poll: Duration,
}

/// The transaction of a batch: the claim itself if it is alone, else an `aggregate3` call. The batch is sent with
/// `allow_failure`; its gas is estimated without it, since an estimate of a batch that may fail settles on a limit at
/// which a claim runs out of gas inside it while the batch still succeeds.
pub fn batch_call(escrow: Address, multicall: Option<Address>, calldata: &[Bytes], allow_failure: bool) -> (Address, Bytes) {
    match (multicall, calldata) {
        (Some(multicall), [_, _, ..]) => {
            let calls = calldata
                .iter()
                .map(|data| Call3 { target: escrow, allowFailure: allow_failure, callData: data.clone() })
                .collect();
            (multicall, aggregate3Call { calls }.abi_encode().into())
        }
        _ => (escrow, calldata[0].clone()),
    }
}

pub fn spawn_worker(
    mut receiver: Receiver<QueuedClaim>,
    upstream: DynProvider,
    chain_id: u64,
    escrow: Address,
    signer: Arc<PrivateKeySigner>,
    config: BatchConfig,
) -> JoinHandle<()> {
    let batch_size = if config.multicall.is_some() { config.batch_size.max(1) } else { 1 };
    tokio::spawn(async move {
        while let Some(first) = receiver.recv().await {
            let mut batch = vec![first];
            if let Err(err) = wait_until_open(&upstream, escrow, &config).await {
                error!(error = ?err, "could not read the pause or the base fee; dropping the claim");
                continue;
            }
            // the claims that queued up meanwhile, e.g. while the base fee was above the ceiling, join the batch
            while batch.len() < batch_size {
                match receiver.try_recv() {
                    Ok(claim) => batch.push(claim),
                    Err(_) => break,
                }
            }
            // simulate after the wait: a claim may have been paid meanwhile, or its signature expired
            let mut ready = simulate(&upstream, escrow, signer.address(), batch).await;
            // a claim can still fail between its simulation and the batch's gas estimate (its account claimed
            // directly); the estimate then fails for the whole batch, so the claims are simulated again and only
            // the failing ones dropped
            while !ready.is_empty() {
                match estimate_batch(&upstream, escrow, signer.address(), &config, &ready).await {
                    Ok(gas_limit) => {
                        if let Err(err) = send_batch(&upstream, chain_id, escrow, &signer, &config, gas_limit, &mut ready).await {
                            error!(error = ?err, claims = ready.len(), "batch failed or unconfirmed; releasing its claims");
                        }
                        break;
                    }
                    Err(err) => {
                        let before = ready.len();
                        ready = simulate(&upstream, escrow, signer.address(), ready).await;
                        if ready.len() == before {
                            error!(error = ?err, claims = before, "batch gas estimate failed; dropping its claims");
                            break;
                        }
                    }
                }
            }
            // dropping `ready` releases its claimants and gives the unsettled ones their allowance back
        }
    })
}

/// Returns once the escrow is not paused and the latest block's base fee is at or below the ceiling, both read in the
/// same round, so a pause that starts while gas is high is waited out too.
async fn wait_until_open(upstream: &DynProvider, escrow: Address, config: &BatchConfig) -> anyhow::Result<()> {
    let (mut was_paused, mut was_high) = (false, false);
    loop {
        let reply = upstream
            .call(TransactionRequest::default().to(escrow).input(pausedCall {}.abi_encode().into()))
            .await
            .context("failed to read the escrow's paused()")?;
        let paused = pausedCall::abi_decode_returns(&reply).context("bad paused() reply")?;
        let block = upstream.get_block_by_number(BlockNumberOrTag::Latest).await?.context("no latest block")?;
        let base_fee = block.header.base_fee_per_gas.unwrap_or_default() as u128;
        let high = base_fee > config.max_fee_per_gas;

        if paused && !was_paused {
            warn!("escrow paused; claims wait in the queue");
        } else if !paused && was_paused {
            info!("escrow unpaused");
        }
        if high && !was_high {
            info!(base_fee, ceiling = config.max_fee_per_gas, "base fee above the gas ceiling; claims wait in the queue");
        } else if !high && was_high {
            info!(base_fee, ceiling = config.max_fee_per_gas, "base fee back under the gas ceiling");
        }
        if !paused && !high {
            return Ok(());
        }
        (was_paused, was_high) = (paused, high);
        sleep(config.poll).await;
    }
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

/// Simulates each claim with `eth_call`; returns those that succeed now and drops the others, settling those that
/// reverted for a reason of their own.
async fn simulate(upstream: &DynProvider, escrow: Address, from: Address, claims: Vec<QueuedClaim>) -> Vec<QueuedClaim> {
    let mut ready = Vec::with_capacity(claims.len());
    for mut queued in claims {
        let call = TransactionRequest::default().from(from).to(escrow).input(queued.claim.calldata.clone().into());
        match upstream.call(call).await {
            Ok(_) => ready.push(queued),
            Err(err) => {
                warn!(
                    sender = %queued.claim.sender,
                    accepted_hash = %queued.claim.accepted_hash,
                    error = %err,
                    "claim simulation failed; dropping claim"
                );
                settle_failed_simulation(&mut queued, &err);
            }
        }
    }
    ready
}

/// The accounts a mined batch paid: the escrow's `ClaimEvent` of a relayed claim (EIP-712 or ZK proof) carries the
/// claiming account as its second indexed field.
fn paid_accounts<'a>(logs: impl IntoIterator<Item = &'a Log>, escrow: Address) -> HashSet<Address> {
    let events = [
        keccak256("ClaimEvent(address,address,address,uint256)"),
        keccak256("ClaimEvent(address,address,uint256)"),
    ];
    logs.into_iter()
        .filter(|log| log.address == escrow)
        .filter_map(|log| match log.topics() {
            [event, _, account, ..] if events.contains(event) => Some(Address::from_word(*account)),
            _ => None,
        })
        .collect()
}

/// The batch's gas limit: estimated without `allowFailure` (see `batch_call`), plus the buffer; fails if any claim
/// of the batch reverts.
async fn estimate_batch(
    upstream: &DynProvider,
    escrow: Address,
    from: Address,
    config: &BatchConfig,
    claims: &[QueuedClaim],
) -> anyhow::Result<u64> {
    let calldata: Vec<Bytes> = claims.iter().map(|q| q.claim.calldata.clone()).collect();
    let (to, strict) = batch_call(escrow, config.multicall, &calldata, false);
    let estimate = TransactionRequest::default().from(from).to(to).input(strict.into());
    Ok(upstream.estimate_gas(estimate).await.context("failed to estimate batch gas")? * GAS_BUFFER_PERCENT / 100)
}

async fn send_batch(
    upstream: &DynProvider,
    chain_id: u64,
    escrow: Address,
    signer: &PrivateKeySigner,
    config: &BatchConfig,
    gas_limit: u64,
    claims: &mut [QueuedClaim],
) -> anyhow::Result<()> {
    let calldata: Vec<Bytes> = claims.iter().map(|q| q.claim.calldata.clone()).collect();
    let (to, input) = batch_call(escrow, config.multicall, &calldata, true);
    let nonce = upstream
        .get_transaction_count(signer.address())
        .pending()
        .await
        .context("failed to read relayer pending nonce")?;

    let mut tx = TxEip1559 {
        chain_id,
        nonce,
        gas_limit,
        max_fee_per_gas: config.max_fee_per_gas,
        max_priority_fee_per_gas: config.max_priority_fee_per_gas.min(config.max_fee_per_gas),
        to: TxKind::Call(to),
        value: U256::ZERO,
        access_list: Default::default(),
        input,
    };
    let signature = signer.sign_transaction(&mut tx).await.context("failed to sign batch transaction")?;
    let raw = tx.into_signed(signature).encoded_2718();
    let pending = upstream.send_raw_transaction(&raw).await.context("upstream rejected batch transaction")?;
    let tx_hash = *pending.tx_hash();
    info!(%tx_hash, nonce, claims = claims.len(), "submitted claim batch");

    let receipt = pending
        .with_timeout(Some(RECEIPT_TIMEOUT))
        .get_receipt()
        .await
        .with_context(|| format!("batch {tx_hash} not mined within 30 min; it may still mine (nonce {nonce})"))?;
    let accepted: Vec<String> = claims.iter().map(|q| q.claim.accepted_hash.to_string()).collect();
    // the escrow emits one ClaimEvent per claim paid; a claim that failed inside the batch emitted none, and stays
    // unsettled: its allowance is given back (if it failed for a reason of its own, a resubmission is refused then)
    let paid_accounts = paid_accounts(receipt.inner.logs().iter().map(|log| &log.inner), escrow);
    let mut paid = 0;
    for queued in claims.iter_mut().filter(|q| paid_accounts.contains(&q.claim.sender)) {
        queued.guard.settle();
        paid += 1;
    }
    if !receipt.status() {
        warn!(%tx_hash, claims = claims.len(), "the batch transaction reverted; its claimants can resubmit");
    } else if paid < claims.len() {
        warn!(%tx_hash, paid, claims = claims.len(), "some claims of the batch failed; their claimants can resubmit");
    }
    info!(
        %tx_hash,
        success = receipt.status(),
        paid,
        gas_used = receipt.gas_used,
        effective_gas_price = receipt.effective_gas_price,
        accepted = ?accepted,
        "claim batch mined"
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_single_claim_goes_to_the_escrow_and_several_through_multicall() {
        let escrow = Address::repeat_byte(0xe5);
        let a = Bytes::from(vec![1, 2, 3]);
        let b = Bytes::from(vec![4, 5]);

        assert_eq!(batch_call(escrow, Some(MULTICALL3), &[a.clone()], true), (escrow, a.clone()));
        assert_eq!(batch_call(escrow, None, &[a.clone()], true), (escrow, a.clone()));

        let (to, data) = batch_call(escrow, Some(MULTICALL3), &[a.clone(), b.clone()], true);
        assert_eq!(to, MULTICALL3);
        let decoded = aggregate3Call::abi_decode(&data).unwrap();
        assert_eq!(decoded.calls.len(), 2);
        assert!(decoded.calls.iter().all(|c| c.target == escrow && c.allowFailure));
        let (_, strict) = batch_call(escrow, Some(MULTICALL3), &[a.clone(), b.clone()], false);
        assert!(aggregate3Call::abi_decode(&strict).unwrap().calls.iter().all(|c| !c.allowFailure));
        assert_eq!((decoded.calls[0].callData.clone(), decoded.calls[1].callData.clone()), (a, b));
    }

    #[test]
    fn the_paid_accounts_are_the_escrows_claim_events() {
        let (escrow, multicall) = (Address::repeat_byte(0xe5), MULTICALL3);
        let (relayer, zk, signed, recipient) =
            (Address::repeat_byte(1), Address::repeat_byte(2), Address::repeat_byte(3), Address::repeat_byte(4));
        let event = |address: Address, signature: &str, topics: &[Address]| {
            let mut all = vec![keccak256(signature)];
            all.extend(topics.iter().map(|a| a.into_word()));
            Log::new_unchecked(address, all, Bytes::from(vec![0; 32]))
        };
        let logs = [
            event(escrow, "ClaimEvent(address,address,address,uint256)", &[relayer, zk, recipient]),
            event(escrow, "ClaimEvent(address,address,uint256)", &[relayer, signed]),
            // a direct claim's event names no other account; the token's Transfer and another contract's event count not
            event(escrow, "ClaimEvent(address,uint256)", &[relayer]),
            event(Address::repeat_byte(0x70), "Transfer(address,address,uint256)", &[escrow, recipient]),
            event(multicall, "ClaimEvent(address,address,uint256)", &[relayer, Address::repeat_byte(9)]),
        ];
        assert_eq!(paid_accounts(&logs, escrow), HashSet::from([zk, signed]));
    }

    mod allowance {
        use alloy::{
            hex,
            transports::{TransportError, TransportErrorKind},
        };
        use pacekeeper::{common::Decision, fixed::FixedRateLimiter};
        use serde_json::{Value, json};

        use super::super::*;
        use alloy::primitives::B256;
        use crate::{RATE_LIMIT_WINDOW, ValidatedClaim, claim_format::Leaf, pending::{PendingClaims, PendingGuard}};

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
}
