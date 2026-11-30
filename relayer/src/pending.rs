use std::{
    collections::HashSet,
    sync::{Arc, Mutex},
};

use alloy::primitives::B256;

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
pub struct PendingGuard {
    pending: PendingClaims,
    claimant: B256,
}

impl PendingGuard {
    pub fn new(pending: &PendingClaims, claimant: B256) -> Option<Self> {
        pending.acquire(claimant).then(|| Self { pending: pending.clone(), claimant })
    }
}

impl Drop for PendingGuard {
    fn drop(&mut self) {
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
}
