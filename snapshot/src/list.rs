//! The migration list as `snapshot.csv` holds it: one `account,amountWei` row per account, where `account` is an
//! address or its key keccak256(address) (the Zilliqa 2 state-trie key). Read by the Merkle tree
//! of L1Escrow (`merkle`) and the holders' `proof`.

use alloy::primitives::{keccak256, Address, B256, U256};
use anyhow::{bail, Context, Result};
use std::{collections::HashSet, path::Path, str::FromStr};

pub struct Entry {
    pub key: B256,
    pub amount: U256,
}

/// Every entry in file order; refuses a malformed row or a duplicate key. Blank lines and `#` comments are skipped.
pub fn read(csv: &Path) -> Result<Vec<Entry>> {
    let text = std::fs::read_to_string(csv).with_context(|| format!("reading {}", csv.display()))?;
    parse(&text)
}

pub fn parse(text: &str) -> Result<Vec<Entry>> {
    let mut entries = Vec::new();
    let mut keys = HashSet::new();
    for (i, line) in text.lines().enumerate() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let (account, amount) = line.split_once(',').with_context(|| format!("line {}: expected account,amount", i + 1))?;
        let key = key_of(account).with_context(|| format!("line {}", i + 1))?;
        if !keys.insert(key) {
            bail!("line {}: duplicate account key {key}", i + 1);
        }
        let amount = U256::from_str(amount.trim()).with_context(|| format!("line {}: bad amount {amount}", i + 1))?;
        entries.push(Entry { key, amount });
    }
    Ok(entries)
}

/// The key of an address (keccak256 of its 20 bytes), or a key given as such.
pub fn key_of(account: &str) -> Result<B256> {
    let account = account.trim();
    Ok(match account.len() {
        42 => keccak256(Address::from_str(account)?),
        66 => B256::from_str(account)?,
        _ => bail!("bad account {account}: expected an address or a 32-byte key"),
    })
}

pub fn total(entries: &[Entry]) -> Result<U256> {
    entries.iter().try_fold(U256::ZERO, |t, e| t.checked_add(e.amount).context("entitlement total overflow"))
}
