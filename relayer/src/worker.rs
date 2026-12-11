//! The claim worker: claims wait in the queue while the escrow is paused, the base fee is above the gas ceiling or
//! the relayer's balance does not pay for the waiting batch at the ceiling (the node refuses a transaction that the
//! sender's balance does not cover at its `maxFeePerGas`); then each is simulated, and those that pass go out in one
//! batch through Multicall3 (`aggregate3` with `allowFailure`, so a claim that reverts does not sink the others) as a
//! type-2 transaction whose `maxFeePerGas` is the ceiling. The claims' outcomes are not checked: a claimant whose
//! claim failed retries the next day.

use std::{collections::HashMap, sync::Arc, time::Duration};

use alloy::{
    consensus::{SignableTransaction, TxEip1559},
    eips::{BlockNumberOrTag, eip2718::Encodable2718},
    network::TxSigner,
    primitives::{Address, B256, Bytes, TxKind, U256},
    providers::{DynProvider, Provider},
    rpc::types::TransactionRequest,
    signers::local::PrivateKeySigner,
    sol,
    sol_types::SolCall,
};
use anyhow::Context as _;
use tokio::{sync::mpsc::Receiver, task::JoinHandle, time::sleep};
use tracing::{error, info, warn};

use crate::ValidatedClaim;

/// Multicall3's address on Ethereum mainnet, Sepolia and most other chains.
pub const MULTICALL3: Address =
    alloy::primitives::address!("0xcA11bde05977b3631167028862bE2a173976CA11");

/// 20% safety buffer applied on top of the claims' summed gas estimates.
const GAS_BUFFER_PERCENT: u64 = 120;
/// How long to wait for a batch's receipt; a transaction whose fee cap the base fee overtook may wait longer, and the
/// pending nonce keeps counting it.
const RECEIPT_TIMEOUT: Duration = Duration::from_mins(30);
/// A conservative estimate of the dearest claim's gas, a ZK claim's (`eth_estimateGas`, intrinsic gas and calldata
/// included): the Groth16 verification and the claim take up to ~301k gas in the contract tests, and the 21k
/// intrinsic gas and a full Merkle proof's calldata and hashing add some 45k more.
const MAX_CLAIM_GAS: u64 = 400_000;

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
    /// The most claims per transaction; a batch holds those queued when its wait ends, up to this.
    pub batch_size: usize,
    /// Multicall3, if the chain has it; without it every claim goes out alone.
    pub multicall: Option<Address>,
    /// How often the relayer's balance, the base fee and the pause are checked while claims wait.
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
    mut receiver: Receiver<ValidatedClaim>,
    upstream: DynProvider,
    chain_id: u64,
    escrow: Address,
    signer: Arc<PrivateKeySigner>,
    config: BatchConfig,
) -> JoinHandle<()> {
    // without Multicall3, every claim goes out alone
    let batch_size = config.multicall.map_or(1, |_| config.batch_size.max(1));
    tokio::spawn(async move {
        'claims: while let Some(first) = receiver.recv().await {
            // the batch's size: the first claim and those queued behind it, up to batch_size
            let mut size = queued_batch_size(&receiver, batch_size);
            loop {
                if let Err(err) = wait_for_funds_and_open(
                    &upstream,
                    escrow,
                    signer.address(),
                    reserve(size, config.max_fee_per_gas),
                    &config,
                )
                .await
                {
                    error!(error = ?err, "could not read the balance, the base fee or the pause; dropping the claim");
                    continue 'claims;
                }
                // the claims that queued up during the wait join the batch once the balance pays for them too
                let grown = queued_batch_size(&receiver, batch_size);
                if grown <= size {
                    break;
                }
                size = grown;
            }
            let batch = collect_batch(first, &mut receiver, size);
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
        }
    })
}

/// The size of the batch that `first`, just received, would start now: it and the claims queued behind it, up to
/// `batch_size`.
fn queued_batch_size(receiver: &Receiver<ValidatedClaim>, batch_size: usize) -> usize {
    receiver.len().strict_add(1).min(batch_size)
}

/// What a batch of `size` claims can cost: each claim as dear as a ZK claim, with the same buffer as a batch's gas
/// limit, at the ceiling.
fn reserve(size: usize, max_fee_per_gas: u128) -> U256 {
    U256::from(MAX_CLAIM_GAS * size as u64 * GAS_BUFFER_PERCENT / 100) * U256::from(max_fee_per_gas)
}

/// The batch: `first` and the claims queued behind it, up to `batch_size` accounts (the size the balance was checked
/// for). One claim per account: a later claim of an account replaces its earlier one, which would
/// pass its own simulation but revert inside the batch once the other is paid.
fn collect_batch(
    first: ValidatedClaim,
    receiver: &mut Receiver<ValidatedClaim>,
    batch_size: usize,
) -> Vec<ValidatedClaim> {
    let mut batch = HashMap::<B256, ValidatedClaim>::from([(first.claimant, first)]);
    while batch.len() < batch_size {
        let Ok(claim) = receiver.try_recv() else {
            break;
        };
        if let Some(earlier) = batch.insert(claim.claimant, claim) {
            info!(
                sender = %earlier.sender,
                accepted_hash = %earlier.accepted_hash,
                "a later claim of the account replaces this one in the batch"
            );
        }
    }
    batch.into_values().collect()
}

/// Returns once the relayer's balance covers `reserve` (the waiting batch at the ceiling: the node refuses a
/// transaction its sender's balance does not cover at its `maxFeePerGas`), the latest block's base fee is at or below
/// the ceiling and the escrow is not paused, reading them every `poll` in that order: the balance changes with every
/// batch and the base fee with every block, while a pause is rare, so a round stops at the first that fails and saves
/// the later reads.
async fn wait_for_funds_and_open(
    upstream: &DynProvider,
    escrow: Address,
    relayer: Address,
    reserve: U256,
    config: &BatchConfig,
) -> anyhow::Result<()> {
    let (mut was_short, mut was_high, mut was_paused) = (false, false, false);
    loop {
        let balance = upstream
            .get_balance(relayer)
            .await
            .context("failed to read the relayer's balance")?;
        let short = balance < reserve;
        if short && !was_short {
            warn!(%relayer, %balance, %reserve, "the balance does not pay for the batch at the gas ceiling; claims wait until it is topped up");
        } else if !short && was_short {
            info!(%balance, %reserve, "the balance pays for the batch again");
        }
        was_short = short;
        if short {
            sleep(config.poll).await;
            continue;
        }

        let block = upstream
            .get_block_by_number(BlockNumberOrTag::Latest)
            .await?
            .context("no latest block")?;
        let base_fee = block.header.base_fee_per_gas.unwrap_or_default() as u128;
        let high = base_fee > config.max_fee_per_gas;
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
        was_high = high;
        if high {
            sleep(config.poll).await;
            continue;
        }

        let reply = upstream
            .call(
                TransactionRequest::default()
                    .to(escrow)
                    .input(pausedCall {}.abi_encode().into()),
            )
            .await
            .context("failed to read the escrow's paused()")?;
        let paused = pausedCall::abi_decode_returns(&reply).context("bad paused() reply")?;
        if paused && !was_paused {
            warn!("escrow paused; claims wait in the queue");
        } else if !paused && was_paused {
            info!("escrow unpaused");
        }
        was_paused = paused;
        if !paused {
            return Ok(());
        }
        sleep(config.poll).await;
    }
}

/// Simulates each claim with `eth_estimateGas`; returns those that succeed now, with the sum of their estimates (a
/// limit under which none of them runs out of gas inside the batch), and drops the others.
async fn simulate(
    upstream: &DynProvider,
    escrow: Address,
    from: Address,
    claims: Vec<ValidatedClaim>,
) -> (Vec<ValidatedClaim>, u64) {
    let (mut ready, mut gas) = (Vec::with_capacity(claims.len()), 0);
    for claim in claims {
        let call = TransactionRequest::default()
            .from(from)
            .to(escrow)
            .input(claim.calldata.clone().into());
        match upstream.estimate_gas(call).await {
            Ok(estimate) => {
                gas += estimate;
                ready.push(claim);
            }
            Err(err) => {
                warn!(
                    sender = %claim.sender,
                    accepted_hash = %claim.accepted_hash,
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
    claims: &[ValidatedClaim],
) -> anyhow::Result<()> {
    let calldata: Vec<Bytes> = claims.iter().map(|c| c.calldata.clone()).collect();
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
    let accepted: Vec<String> = claims.iter().map(|c| c.accepted_hash.to_string()).collect();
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

    fn claim(claimant: u8, calldata: u8) -> ValidatedClaim {
        ValidatedClaim {
            sender: Address::repeat_byte(claimant),
            claimant: B256::repeat_byte(claimant),
            calldata: Bytes::from(vec![calldata]),
            accepted_hash: B256::repeat_byte(calldata),
            leaf: Default::default(),
            allowance: B256::repeat_byte(claimant),
            proof_inputs: None,
        }
    }

    #[test]
    fn a_later_claim_of_an_account_replaces_the_earlier_in_the_batch() {
        let (sender, mut receiver) = tokio::sync::mpsc::channel(8);
        for queued in [claim(2, 20), claim(1, 11), claim(3, 30), claim(4, 40)] {
            sender.try_send(queued).unwrap();
        }
        let mut batch = collect_batch(claim(1, 10), &mut receiver, 3);
        batch.sort_by_key(|c| c.claimant);
        let calldata: Vec<_> = batch.iter().map(|c| c.calldata[0]).collect();
        assert_eq!(calldata, [11, 20, 30]);
        // the claim beyond the batch's size waits for the next batch
        assert_eq!(receiver.try_recv().unwrap().calldata[0], 40);
        // without Multicall3 (size 1), a batch is the first claim alone
        assert_eq!(collect_batch(claim(5, 50), &mut receiver, 1).len(), 1);
    }

    #[test]
    fn a_batch_grows_with_the_queue_up_to_its_size() {
        let (sender, receiver) = tokio::sync::mpsc::channel(8);
        assert_eq!(queued_batch_size(&receiver, 3), 1);
        // claims that queue up during the wait raise the size, and with it the reserve
        sender.try_send(claim(1, 10)).unwrap();
        assert_eq!(queued_batch_size(&receiver, 3), 2);
        for queued in [claim(2, 20), claim(3, 30), claim(4, 40)] {
            sender.try_send(queued).unwrap();
        }
        assert_eq!(queued_batch_size(&receiver, 3), 3);
        // 400k gas a claim plus 20%, at the ceiling
        assert_eq!(reserve(2, 10), U256::from(2 * 480_000 * 10));
    }
}
