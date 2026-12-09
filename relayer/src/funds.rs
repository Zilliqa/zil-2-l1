//! The relayer's balance: it relays only while it can pay for a full batch at the gas ceiling. Below that, `/ready`
//! fails (so the app hides Gasless Submission and the gateway takes the relayer out of service), requests are refused
//! before they use an account's allowance, and queued claims wait in the queue instead of failing at the node.

use std::{
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

use alloy::{
    primitives::{Address, U256},
    providers::{DynProvider, Provider},
};
use anyhow::Context as _;
use tokio::{task::JoinHandle, time::sleep};
use tracing::{info, warn};

use crate::worker::GAS_BUFFER_PERCENT;

/// The gas limit the worker gives the largest claim: a ZK claim, about 350,000 gas, plus the worker's 20% buffer.
pub const LARGEST_CLAIM_GAS: u64 = 350_000 * GAS_BUFFER_PERCENT / 100;

#[derive(Clone)]
pub struct Funds {
    upstream: DynProvider,
    address: Address,
    /// The balance a full batch of the largest claims needs at the gas ceiling: the node refuses a transaction whose
    /// gas limit times its maxFeePerGas is more than the sender's balance, whatever the base fee.
    required: U256,
    funded: Arc<AtomicBool>,
}

impl Funds {
    /// Reads the balance once: the state the relayer starts with.
    pub async fn new(
        upstream: DynProvider,
        address: Address,
        max_fee_per_gas: u128,
        claims_per_batch: usize,
    ) -> anyhow::Result<Self> {
        let funds = Self {
            upstream,
            address,
            required: required(max_fee_per_gas, claims_per_batch),
            // so that a relayer that starts without enough is reported, as a change from funded
            funded: Arc::new(AtomicBool::new(true)),
        };
        funds.check().await?;
        Ok(funds)
    }

    pub fn required(&self) -> U256 {
        self.required
    }

    /// Whether the last balance read covered a full batch.
    pub fn is_funded(&self) -> bool {
        self.funded.load(Ordering::SeqCst)
    }

    /// Refuses while the last balance read did not cover a full batch.
    pub fn ensure_funded(&self) -> anyhow::Result<()> {
        anyhow::ensure!(
            self.is_funded(),
            "the relayer cannot pay for claims now: its balance is below one batch at the gas ceiling; retry later or claim directly"
        );
        Ok(())
    }

    /// Reads the balance, records whether it covers a full batch and logs a change.
    pub async fn check(&self) -> anyhow::Result<bool> {
        let balance = self
            .upstream
            .get_balance(self.address)
            .await
            .context("failed to read the relayer's balance")?;
        let funded = covers(balance, self.required);
        let was = self.funded.swap(funded, Ordering::SeqCst);
        if was && !funded {
            warn!(relayer = %self.address, %balance, required = %self.required,
                "balance below one batch at the gas ceiling: requests are refused, /ready fails, claims wait in the queue");
        } else if !was && funded {
            info!(relayer = %self.address, %balance, required = %self.required, "balance covers a batch again");
        }
        Ok(funded)
    }

    /// Reads the balance every `poll`, for the requests and `/ready`; a failed read keeps the last state.
    pub fn spawn_poller(&self, poll: Duration) -> JoinHandle<()> {
        let funds = self.clone();
        tokio::spawn(async move {
            loop {
                sleep(poll).await;
                if let Err(err) = funds.check().await {
                    warn!(error = %err, "could not read the relayer's balance; keeping the last state");
                }
            }
        })
    }
}

/// A full batch of the largest claims at the gas ceiling.
fn required(max_fee_per_gas: u128, claims_per_batch: usize) -> U256 {
    U256::from(max_fee_per_gas)
        * U256::from(claims_per_batch.max(1))
        * U256::from(LARGEST_CLAIM_GAS)
}

fn covers(balance: U256, required: U256) -> bool {
    balance >= required
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_full_batch_of_zk_claims_at_the_ceiling() {
        // 20 claims of 420,000 gas at 2 gwei: 0.0168 ETH
        assert_eq!(LARGEST_CLAIM_GAS, 420_000);
        let need = required(2_000_000_000, 20);
        assert_eq!(need, U256::from(16_800_000_000_000_000u64));
        assert!(covers(need, need));
        assert!(!covers(need - U256::from(1), need));
        // without Multicall3 every claim goes out alone: one claim's worth
        assert_eq!(
            required(2_000_000_000, 1),
            U256::from(840_000_000_000_000u64)
        );
        assert_eq!(required(2_000_000_000, 0), required(2_000_000_000, 1));
    }
}
