//! The claim worker: claims wait in the queue while the escrow is paused or the base fee is above the gas ceiling,
//! then each is simulated and those that pass go out in one batch through Multicall3 (`aggregate3` with
//! `allowFailure`, so a claim that reverts does not sink the others) as a type-2 transaction whose `maxFeePerGas` is
//! the ceiling. The claims' outcomes are not checked: a claimant whose claim failed retries the next day.

use std::{sync::Arc, time::Duration};

use alloy::{
    consensus::{SignableTransaction, TxEip1559},
    eips::{BlockNumberOrTag, eip2718::Encodable2718},
    network::TxSigner,
    primitives::{Address, Bytes, TxKind, U256},
    providers::{DynProvider, Provider},
    rpc::types::TransactionRequest,
    signers::local::PrivateKeySigner,
    sol,
    sol_types::SolCall,
};
use anyhow::Context as _;
use tokio::{sync::mpsc::Receiver, task::JoinHandle, time::sleep};
use tracing::{error, info, warn};

use crate::QueuedClaim;

/// Multicall3's address on Ethereum mainnet, Sepolia and most other chains.
pub const MULTICALL3: Address =
    alloy::primitives::address!("0xcA11bde05977b3631167028862bE2a173976CA11");

/// 20% safety buffer applied on top of the claims' summed gas estimates.
const GAS_BUFFER_PERCENT: u64 = 120;
/// How long to wait for a batch's receipt; a transaction whose fee cap the base fee overtook may wait longer, and the
/// pending nonce keeps counting it.
const RECEIPT_TIMEOUT: Duration = Duration::from_mins(30);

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

/// The transaction of a batch: the claim itself if it is alone, else an `aggregate3` call with `allowFailure`.
pub fn batch_call(
    escrow: Address,
    multicall: Option<Address>,
    calldata: &[Bytes],
) -> (Address, Bytes) {
    match (multicall, calldata) {
        (Some(multicall), [_, _, ..]) => {
            let calls = calldata
                .iter()
                .map(|data| Call3 {
                    target: escrow,
                    allowFailure: true,
                    callData: data.clone(),
                })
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
    let batch_size = if config.multicall.is_some() {
        config.batch_size.max(1)
    } else {
        0
    };
    tokio::spawn(async move {
        while let Some(first) = receiver.recv().await {
            if let Err(err) = wait_until_open(&upstream, escrow, &config).await {
                error!(error = ?err, "could not read the pause or the base fee; dropping the claim");
                continue;
            }
            // the claims that queued up meanwhile, e.g. while the base fee was above the ceiling, join the batch
            let mut batch = vec![first];
            while batch.len() < batch_size {
                match receiver.try_recv() {
                    Ok(claim) => batch.push(claim),
                    Err(_) => break,
                }
            }
            // simulate after the wait: a claim may have been paid meanwhile, or its signature expired
            let (ready, gas) = simulate(&upstream, escrow, signer.address(), batch).await;
            if ready.is_empty() {
                continue;
            }
            let gas_limit = gas * GAS_BUFFER_PERCENT / 100;
            if let Err(err) = send_batch(
                &upstream, chain_id, escrow, &signer, &config, gas_limit, &ready,
            )
            .await
            {
                error!(error = ?err, claims = ready.len(), "batch failed or unconfirmed; releasing its claims");
            }
            // dropping `ready` releases its claimants
        }
    })
}

/// Returns once the escrow is not paused and the latest block's base fee is at or below the ceiling, both read in the
/// same round, so a pause that starts while gas is high is waited out too.
async fn wait_until_open(
    upstream: &DynProvider,
    escrow: Address,
    config: &BatchConfig,
) -> anyhow::Result<()> {
    let (mut was_paused, mut was_high) = (false, false);
    loop {
        let reply = upstream
            .call(
                TransactionRequest::default()
                    .to(escrow)
                    .input(pausedCall {}.abi_encode().into()),
            )
            .await
            .context("failed to read the escrow's paused()")?;
        let paused = pausedCall::abi_decode_returns(&reply).context("bad paused() reply")?;
        let block = upstream
            .get_block_by_number(BlockNumberOrTag::Latest)
            .await?
            .context("no latest block")?;
        let base_fee = block.header.base_fee_per_gas.unwrap_or_default() as u128;
        let high = base_fee > config.max_fee_per_gas;

        if paused && !was_paused {
            warn!("escrow paused; claims wait in the queue");
        } else if !paused && was_paused {
            info!("escrow unpaused");
        }
        if high && !was_high {
            info!(
                base_fee,
                ceiling = config.max_fee_per_gas,
                "base fee above the gas ceiling; claims wait in the queue"
            );
        } else if !high && was_high {
            info!(
                base_fee,
                ceiling = config.max_fee_per_gas,
                "base fee back under the gas ceiling"
            );
        }
        if !paused && !high {
            return Ok(());
        }
        (was_paused, was_high) = (paused, high);
        sleep(config.poll).await;
    }
}

/// Simulates each claim with `eth_estimateGas`; returns those that succeed now, with the sum of their estimates (a
/// limit under which none of them runs out of gas inside the batch), and drops the others.
async fn simulate(
    upstream: &DynProvider,
    escrow: Address,
    from: Address,
    claims: Vec<QueuedClaim>,
) -> (Vec<QueuedClaim>, u64) {
    let (mut ready, mut gas) = (Vec::with_capacity(claims.len()), 0);
    for queued in claims {
        let call = TransactionRequest::default()
            .from(from)
            .to(escrow)
            .input(queued.claim.calldata.clone().into());
        match upstream.estimate_gas(call).await {
            Ok(estimate) => {
                gas += estimate;
                ready.push(queued);
            }
            Err(err) => {
                warn!(
                    sender = %queued.claim.sender,
                    accepted_hash = %queued.claim.accepted_hash,
                    error = %err,
                    "claim simulation failed; dropping claim"
                );
            }
        }
    }
    (ready, gas)
}

async fn send_batch(
    upstream: &DynProvider,
    chain_id: u64,
    escrow: Address,
    signer: &PrivateKeySigner,
    config: &BatchConfig,
    gas_limit: u64,
    claims: &[QueuedClaim],
) -> anyhow::Result<()> {
    let calldata: Vec<Bytes> = claims.iter().map(|q| q.claim.calldata.clone()).collect();
    let (to, input) = batch_call(escrow, config.multicall, &calldata);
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
    let signature = signer
        .sign_transaction(&mut tx)
        .await
        .context("failed to sign batch transaction")?;
    let raw = tx.into_signed(signature).encoded_2718();
    let pending = upstream
        .send_raw_transaction(&raw)
        .await
        .context("upstream rejected batch transaction")?;
    let tx_hash = *pending.tx_hash();
    info!(%tx_hash, nonce, claims = claims.len(), "submitted claim batch");

    let receipt = pending
        .with_timeout(Some(RECEIPT_TIMEOUT))
        .get_receipt()
        .await
        .with_context(|| {
            format!("batch {tx_hash} not mined within 30 min; it may still mine (nonce {nonce})")
        })?;
    let accepted: Vec<String> = claims
        .iter()
        .map(|q| q.claim.accepted_hash.to_string())
        .collect();
    info!(
        %tx_hash,
        success = receipt.status(),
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

        assert_eq!(
            batch_call(escrow, Some(MULTICALL3), &[a.clone()]),
            (escrow, a.clone())
        );
        assert_eq!(batch_call(escrow, None, &[a.clone()]), (escrow, a.clone()));

        let (to, data) = batch_call(escrow, Some(MULTICALL3), &[a.clone(), b.clone()]);
        assert_eq!(to, MULTICALL3);
        let decoded = aggregate3Call::abi_decode(&data).unwrap();
        assert_eq!(decoded.calls.len(), 2);
        assert!(
            decoded
                .calls
                .iter()
                .all(|c| c.target == escrow && c.allowFailure)
        );
        assert_eq!(
            (
                decoded.calls[0].callData.clone(),
                decoded.calls[1].callData.clone()
            ),
            (a, b)
        );
    }
}
