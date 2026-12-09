//! The relayer's balance: it takes a claim only while its balance pays for every claim it holds and this one, each at
//! the gas ceiling. Below that, `/ready` fails (so the app hides Gasless Submission and the gateway takes the relayer
//! out of service) and requests are refused before they use an account's allowance; a batch waits for the balance it
//! needs instead of failing at the node.

use std::{
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    time::Duration,
};

use alloy::{
    primitives::{Address, U256},
    providers::{DynProvider, Provider},
};
use anyhow::Context as _;
use tokio::{
    task::JoinHandle,
    time::{sleep, timeout},
};
use tracing::{info, warn};

use crate::worker::GAS_BUFFER_PERCENT;

/// The gas limit the worker gives the largest claim: a ZK claim, whose estimate `scripts/rehearse.sh` checks is at most
/// 400,000 gas with the migration list's proofs (348,234 gas used with the 1.36 million-entry list), plus the worker's
/// 20% buffer.
pub const LARGEST_CLAIM_GAS: u64 = 400_000 * GAS_BUFFER_PERCENT / 100;

/// How long a balance read may take: a hung read must not keep a stale balance for good.
const READ_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Clone)]
pub struct Funds {
    upstream: DynProvider,
    address: Address,
    /// What one claim can cost at most: the node refuses a transaction whose gas limit times its maxFeePerGas (the
    /// ceiling) is more than the sender's balance, whatever the base fee.
    per_claim: U256,
    /// The last balance read.
    balance: Arc<Mutex<U256>>,
    /// The claims the relayer holds: accepted and not yet mined or dropped.
    held: Arc<AtomicUsize>,
    /// Whether the last balance read paid for one more claim, for logging changes.
    was_ready: Arc<AtomicBool>,
}

/// A claim's share of the balance, held from the request's check until the worker is done with the claim; dropped
/// before [Reservation::keep], it is given back.
#[derive(Debug)]
pub struct Reservation(Option<Arc<AtomicUsize>>);

impl Reservation {
    /// The claim is queued: the worker gives its share back ([Funds::release]).
    pub fn keep(mut self) {
        self.0 = None;
    }
}

impl Drop for Reservation {
    fn drop(&mut self) {
        if let Some(held) = self.0.take() {
            held.fetch_sub(1, Ordering::SeqCst);
        }
    }
}

impl Funds {
    /// Reads the balance once: the state the relayer starts with.
    pub async fn new(upstream: DynProvider, address: Address, max_fee_per_gas: u128) -> anyhow::Result<Self> {
        let funds = Self {
            upstream,
            address,
            per_claim: U256::from(max_fee_per_gas) * U256::from(LARGEST_CLAIM_GAS),
            balance: Arc::new(Mutex::new(U256::ZERO)),
            held: Arc::new(AtomicUsize::new(0)),
            // so that a relayer that starts without enough is reported, as a change
            was_ready: Arc::new(AtomicBool::new(true)),
        };
        funds.check().await?;
        Ok(funds)
    }

    pub fn per_claim(&self) -> U256 {
        self.per_claim
    }

    fn balance(&self) -> U256 {
        *self.balance.lock().unwrap()
    }

    /// Whether the last balance read pays for the claims held and one more.
    pub fn is_ready(&self) -> bool {
        covers(self.balance(), self.per_claim, self.held.load(Ordering::SeqCst) + 1)
    }

    /// Reserves a claim's share of the balance, or refuses when the last balance read does not pay for the claims held
    /// and this one.
    pub fn reserve(&self) -> anyhow::Result<Reservation> {
        let balance = self.balance();
        let mut held = self.held.load(Ordering::SeqCst);
        loop {
            anyhow::ensure!(
                covers(balance, self.per_claim, held + 1),
                "the relayer cannot accept claims right now; retry later or claim directly"
            );
            match self.held.compare_exchange(held, held + 1, Ordering::SeqCst, Ordering::SeqCst) {
                Ok(_) => return Ok(Reservation(Some(self.held.clone()))),
                Err(now) => held = now,
            }
        }
    }

    /// The worker is done with `claims` reserved claims: their shares are given back.
    pub fn release(&self, claims: usize) {
        let _ = self.held.fetch_update(Ordering::SeqCst, Ordering::SeqCst, |held| Some(held.saturating_sub(claims)));
    }

    /// After a batch (mined, failed, dropped, or unconfirmed after the receipt timeout): reads the balance, which shows
    /// what a mined batch cost, then gives the claims' shares back and logs a change in readiness. A failed read gives
    /// them back against the last balance, which the poller's next read corrects.
    pub async fn settle(&self, claims: usize) {
        if let Err(err) = self.read().await {
            warn!(error = %err, "could not read the relayer's balance after the batch");
        }
        self.release(claims);
        self.log_readiness();
    }

    /// Reads the balance (within [READ_TIMEOUT]) and logs a change in whether it pays for one more claim.
    pub async fn check(&self) -> anyhow::Result<U256> {
        let balance = self.read().await?;
        self.log_readiness();
        Ok(balance)
    }

    async fn read(&self) -> anyhow::Result<U256> {
        let balance = timeout(READ_TIMEOUT, self.upstream.get_balance(self.address))
            .await
            .context("reading the relayer's balance timed out")?
            .context("failed to read the relayer's balance")?;
        *self.balance.lock().unwrap() = balance;
        Ok(balance)
    }

    fn log_readiness(&self) {
        let balance = self.balance();
        let held = self.held.load(Ordering::SeqCst);
        let ready = covers(balance, self.per_claim, held + 1);
        let was = self.was_ready.swap(ready, Ordering::SeqCst);
        if was && !ready {
            warn!(relayer = %self.address, %balance, held, per_claim = %self.per_claim,
                "the balance pays for no more claims at the gas ceiling: requests are refused and /ready fails");
        } else if !was && ready {
            info!(relayer = %self.address, %balance, held, per_claim = %self.per_claim, "the balance pays for more claims again");
        }
    }

    /// Returns once the balance pays for `cost` (a batch's gas limit at the ceiling: what the node checks), reading it
    /// every `poll`; a failed read waits on the last balance read. Returns whether it had to wait.
    pub async fn wait_for(&self, cost: U256, poll: Duration) -> bool {
        let mut waited = false;
        loop {
            let balance = self.check().await.unwrap_or_else(|err| {
                warn!(error = %err, "could not read the relayer's balance; using the last one");
                self.balance()
            });
            if balance >= cost {
                if waited {
                    info!(%balance, %cost, "the balance pays for the batch again");
                }
                return waited;
            }
            if !waited {
                warn!(%balance, %cost, "the balance does not pay for the batch at the gas ceiling; it waits");
                waited = true;
            }
            sleep(poll).await;
        }
    }

    /// Reads the balance every `poll`, for the requests and `/ready`; a failed read keeps the last one.
    pub fn spawn_poller(&self, poll: Duration) -> JoinHandle<()> {
        let funds = self.clone();
        tokio::spawn(async move {
            loop {
                sleep(poll).await;
                if let Err(err) = funds.check().await {
                    warn!(error = %err, "could not read the relayer's balance; keeping the last one");
                }
            }
        })
    }
}

/// Whether `balance` pays for `claims` claims of `per_claim` each.
fn covers(balance: U256, per_claim: U256, claims: usize) -> bool {
    balance >= per_claim * U256::from(claims)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn funds(balance: u64) -> Funds {
        let upstream = alloy::providers::ProviderBuilder::new().connect_http("http://127.0.0.1:1".parse().unwrap()).erased();
        Funds {
            upstream,
            address: Address::ZERO,
            per_claim: U256::from(10),
            balance: Arc::new(Mutex::new(U256::from(balance))),
            held: Arc::new(AtomicUsize::new(0)),
            was_ready: Arc::new(AtomicBool::new(true)),
        }
    }

    #[test]
    fn a_claim_costs_its_largest_gas_at_the_ceiling() {
        assert_eq!(LARGEST_CLAIM_GAS, 480_000);
        // 20 claims at 2 gwei: 0.0192 ETH
        assert!(covers(U256::from(19_200_000_000_000_000u64), U256::from(2_000_000_000u64 * 480_000), 20));
        assert!(!covers(U256::from(19_199_999_999_999_999u64), U256::from(2_000_000_000u64 * 480_000), 20));
    }

    #[test]
    fn takes_claims_while_the_balance_pays_for_all_it_holds() {
        let funds = funds(25);
        let first = funds.reserve().unwrap();
        let second = funds.reserve().unwrap();
        // 25 pays for two claims of 10, not three
        assert!(!funds.is_ready());
        assert!(funds.reserve().unwrap_err().to_string().contains("cannot accept claims"));
        // a request refused after its reservation (e.g. rate limited) gives its share back
        drop(second);
        assert!(funds.is_ready());
        // a queued claim keeps its share until the worker is done with it
        first.keep();
        funds.reserve().unwrap().keep();
        assert!(!funds.is_ready());
        funds.release(2);
        assert!(funds.is_ready());
        // giving back more than is held cannot wrap
        funds.release(1);
        assert!(funds.is_ready());
        funds.reserve().unwrap().keep();
        funds.reserve().unwrap().keep();
        assert!(!funds.is_ready());
    }
}
