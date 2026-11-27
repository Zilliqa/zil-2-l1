use std::{
    collections::HashSet,
    sync::{Arc, Mutex},
};

use alloy::primitives::B256;
use pacekeeper::fixed::FixedRateLimiter;
use tracing::{info, warn};

/// The claimants with a claim in the relayer's queue or in flight: at most one per key. A key is released when its
/// claim is mined, dropped (its simulation fails, e.g. after its signature expired) or fails to send. Next to the
/// 24 h limit per key, it keeps a claim that waits longer than that (while gas is above the ceiling) from being
/// queued twice.
#[derive(Clone, Default)]
pub struct PendingClaims {
    keys: Arc<Mutex<HashSet<B256>>>,
}

impl PendingClaims {
    /// Takes the key; false if a claim of it is already pending.
    pub fn acquire(&self, claimant: B256) -> bool {
        self.keys.lock().expect("pending claims lock").insert(claimant)
    }

    pub fn release(&self, claimant: &B256) {
        self.keys.lock().expect("pending claims lock").remove(claimant);
    }

    #[cfg(test)]
    pub fn len(&self) -> usize {
        self.keys.lock().expect("pending claims lock").len()
    }
}

/// Releases its key when dropped, so every path out of a claim's handling (success, rejection, error) frees it.
///
/// Once the request has used the account's 24 h allowance (`hold_allowance`), dropping the guard also gives the
/// allowance back, unless the claim was settled (`settle`): paid, or refused for a reason of its own (nothing to
/// claim, below the minimum, a revert). A claim the relayer drops for a reason of its own (an RPC error, a failed or
/// unconfirmed transaction, a paused escrow, a signature that expired in the queue) can thus be resubmitted at once.
pub struct PendingGuard {
    pending: PendingClaims,
    claimant: B256,
    allowance: Option<Arc<FixedRateLimiter<B256>>>,
}

impl PendingGuard {
    pub fn new(pending: &PendingClaims, claimant: B256) -> Option<Self> {
        pending.acquire(claimant).then(|| Self { pending: pending.clone(), claimant, allowance: None })
    }

    /// The request has used the account's allowance in `limiter`: dropping the guard unsettled gives it back.
    pub fn hold_allowance(&mut self, limiter: Arc<FixedRateLimiter<B256>>) {
        self.allowance = Some(limiter);
    }

    /// The claim was paid or refused for a reason of its own: the allowance stays used.
    pub fn settle(&mut self) {
        self.allowance = None;
    }
}

impl Drop for PendingGuard {
    fn drop(&mut self) {
        // the allowance first: a resubmission that sees the key released must find the allowance back too
        if let Some(limiter) = self.allowance.take() {
            match limiter.remove_key(&self.claimant) {
                Ok(_) => info!(claimant = %self.claimant, "claim dropped by the relayer; its 24 h allowance is given back"),
                Err(err) => warn!(claimant = %self.claimant, error = %err, "could not give the 24 h allowance back"),
            }
        }
        self.pending.release(&self.claimant);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_pending_claim_per_key_until_released() {
        let pending = PendingClaims::default();
        let a = B256::repeat_byte(1);
        let guard = PendingGuard::new(&pending, a).unwrap();
        assert!(PendingGuard::new(&pending, a).is_none());
        assert!(PendingGuard::new(&pending, B256::repeat_byte(2)).is_some());
        assert_eq!(pending.len(), 1);
        drop(guard);
        assert_eq!(pending.len(), 0);
        assert!(PendingGuard::new(&pending, a).is_some());
    }

    fn limiter() -> Arc<FixedRateLimiter<B256>> {
        Arc::new(FixedRateLimiter::new(1, std::time::Duration::from_secs(24 * 60 * 60)).unwrap())
    }

    fn allowed(limiter: &FixedRateLimiter<B256>, key: &B256) -> bool {
        matches!(limiter.try_acquire(key).unwrap(), pacekeeper::common::Decision::Allowed { .. })
    }

    #[test]
    fn an_unsettled_claim_gives_the_allowance_back() {
        let (pending, limiter, a) = (PendingClaims::default(), limiter(), B256::repeat_byte(1));
        let mut guard = PendingGuard::new(&pending, a).unwrap();
        assert!(allowed(&limiter, &a));
        guard.hold_allowance(limiter.clone());
        assert!(!allowed(&limiter, &a));
        drop(guard);
        assert!(allowed(&limiter, &a));
    }

    #[test]
    fn a_settled_claim_keeps_the_allowance_used() {
        let (pending, limiter, a) = (PendingClaims::default(), limiter(), B256::repeat_byte(1));
        let mut guard = PendingGuard::new(&pending, a).unwrap();
        assert!(allowed(&limiter, &a));
        guard.hold_allowance(limiter.clone());
        guard.settle();
        drop(guard);
        assert!(!allowed(&limiter, &a));
        assert_eq!(pending.len(), 0);
    }

    #[test]
    fn a_request_refused_by_the_limit_does_not_reset_it() {
        let (pending, limiter, a) = (PendingClaims::default(), limiter(), B256::repeat_byte(1));
        assert!(allowed(&limiter, &a));
        // a second request: the limit refuses it before it holds the allowance, so its guard gives nothing back
        let guard = PendingGuard::new(&pending, a).unwrap();
        assert!(!allowed(&limiter, &a));
        drop(guard);
        assert!(!allowed(&limiter, &a));
    }
}
