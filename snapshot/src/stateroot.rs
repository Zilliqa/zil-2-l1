//! The state root of a state file (a Zilliqa 2 checkpoint or a zil-state-export file), recomputed from the file
//! itself. The file holds the state trie's entries as the trie stores them: each account's key (keccak256 of its
//! address) and raw value, whose last 32 bytes are the root of the account's storage trie, and the storage trie's raw
//! records. The storage tries are rebuilt with zq2's own trie implementation (eth_trie) and each root is checked
//! against the one its account records; the account trie's root is then built from the accounts in key order.
//!
//! That root, compared with the state root of the block (which a block explorer or any node shows for it), proves
//! that the file holds exactly that block's state, whoever made the file: a single changed balance or storage slot
//! changes the root.
use alloy::primitives::B256;
use alloy::trie::{HashBuilder, Nibbles};
use anyhow::{Context, Result, bail, ensure};
use eth_trie::{EthTrie, MemoryDB, Trie};
use std::fs::File;
use std::io::{BufWriter, Write};
use std::os::unix::fs::FileExt;
use std::path::Path;
use std::sync::Arc;

#[derive(Debug)]
pub struct StateRoot {
    pub root: B256,
    pub accounts: u64,
    pub records: u64,
}

/// The root of the state trie that `file` holds; fails if any account's storage records do not hash to the storage
/// root the account records.
pub fn compute(file: &Path) -> Result<StateRoot> {
    // zq2 writes its checkpoints' accounts in no particular order, and the account trie's root needs them in key
    // order: the values wait in a scratch file, and only (key, offset, length) stays in memory
    let scratch = std::env::temp_dir().join(format!("zil-snapshot-state-root-{}", std::process::id()));
    let result = root_of(|f| crate::checkpoint::read_raw(file, f), &scratch);
    let _ = std::fs::remove_file(&scratch);
    result
}

#[cfg(test)]
type Entry = (Vec<u8>, Vec<u8>, Vec<(Vec<u8>, Vec<u8>)>);

/// The root of the state that `entries` yields (each account's key, raw value and raw storage records, as a state file
/// holds them), with `scratch` as the scratch file.
fn root_of(
    entries: impl FnOnce(&mut dyn FnMut(Vec<u8>, Vec<u8>, Vec<(Vec<u8>, Vec<u8>)>) -> Result<()>) -> Result<()>,
    scratch: &Path,
) -> Result<StateRoot> {
    let mut values = BufWriter::new(File::create(scratch).with_context(|| format!("{}", scratch.display()))?);
    let mut index: Vec<([u8; 32], u64, u32)> = Vec::new();
    let (mut offset, mut records) = (0u64, 0u64);
    entries(&mut |key, value, storage| {
        let key: [u8; 32] = key.as_slice().try_into().with_context(|| format!("an account key of {} bytes", key.len()))?;
        ensure!(value.len() >= 32, "account 0x{}: {} bytes, no storage root", crate::abi::hex(&key), value.len());
        let recorded = B256::from_slice(&value[value.len() - 32..]);
        let mut trie = EthTrie::new(Arc::new(MemoryDB::new(true)));
        for (k, v) in &storage {
            trie.insert(k, v).map_err(|e| anyhow::anyhow!("account 0x{}: storage trie: {e}", crate::abi::hex(&key)))?;
        }
        let root = trie.root_hash().map_err(|e| anyhow::anyhow!("account 0x{}: storage trie: {e}", crate::abi::hex(&key)))?;
        ensure!(
            root == recorded,
            "account 0x{}: its {} storage records hash to {root}, but the account records the storage root {recorded}",
            crate::abi::hex(&key),
            storage.len()
        );
        values.write_all(&value)?;
        index.push((key, offset, value.len() as u32));
        offset += value.len() as u64;
        records += storage.len() as u64;
        Ok(())
    })?;
    values.flush()?;
    drop(values);
    index.sort_unstable_by(|a, b| a.0.cmp(&b.0));
    let values = File::open(scratch)?;
    let mut builder = HashBuilder::default();
    let mut buf = Vec::new();
    for (i, (key, offset, len)) in index.iter().enumerate() {
        if i > 0 && index[i - 1].0 == *key {
            bail!("account 0x{} appears twice", crate::abi::hex(key));
        }
        buf.resize(*len as usize, 0);
        values.read_exact_at(&mut buf, *offset)?;
        builder.add_leaf(Nibbles::unpack(key), &buf);
    }
    Ok(StateRoot { root: builder.root(), accounts: index.len() as u64, records })
}

/// `zil-snapshot state-root`: the file's block and recomputed state root, as JSON; fails if the root differs from the
/// one the file records (a zil-state-export file's block.json) or, with `eth_rpc`, from the state root and the hash a
/// node reports for that block.
pub async fn cmd(file: &Path, eth_rpc: Option<&str>) -> Result<()> {
    let (number, hash) = crate::checkpoint::block(file)?;
    let computed = compute(file)?;
    let mut out = serde_json::json!({
        "block": number,
        "blockHash": format!("0x{}", crate::abi::hex(&hash)),
        "stateRoot": computed.root.to_string(),
        "accounts": computed.accounts,
        "storageRecords": computed.records,
    });
    if let Some(recorded) = crate::checkpoint::recorded_state_root(file)? {
        let matches = B256::from(recorded) == computed.root;
        out["recordedStateRootMatches"] = matches.into();
        ensure!(matches, "the file records the state root 0x{}, but its state hashes to {}", crate::abi::hex(&recorded), computed.root);
    }
    if let Some(url) = eth_rpc {
        let req = serde_json::json!({"jsonrpc": "2.0", "id": 1, "method": "eth_getBlockByNumber", "params": [format!("0x{number:x}"), false]});
        let resp: serde_json::Value = reqwest::Client::new().post(url).json(&req).send().await?.json().await?;
        let block = resp.get("result").filter(|b| !b.is_null()).with_context(|| format!("{url} has no block {number}: {resp}"))?;
        let node_root = block["stateRoot"].as_str().context("the node's block has no stateRoot")?.to_lowercase();
        let node_hash = block["hash"].as_str().context("the node's block has no hash")?.to_lowercase();
        out["nodeStateRootMatches"] = (node_root == computed.root.to_string()).into();
        out["nodeBlockHashMatches"] = (node_hash == format!("0x{}", crate::abi::hex(&hash))).into();
        println!("{out}");
        ensure!(node_hash == format!("0x{}", crate::abi::hex(&hash)), "the node's block {number} is {node_hash}, the file's 0x{}", crate::abi::hex(&hash));
        ensure!(node_root == computed.root.to_string(), "the node's state root of block {number} is {node_root}, the file's state hashes to {}", computed.root);
        return Ok(());
    }
    println!("{out}");
    eprintln!("compare stateRoot with the state root a block explorer or another node shows for block {number} ({}), or pass --eth-rpc", out["blockHash"]);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloy::primitives::keccak256;

    // a state like zq2's: three accounts (account value: anything, then the 32-byte storage root), one with storage
    // records of different key lengths, as Scilla's are
    fn state() -> (Vec<Entry>, B256) {
        let mut accounts = EthTrie::new(Arc::new(MemoryDB::new(true)));
        let mut entries = vec![];
        for i in 0u8..3 {
            let records: Vec<(Vec<u8>, Vec<u8>)> = match i {
                1 => vec![(b"a".to_vec(), vec![1]), (b"ab".to_vec(), vec![2; 40]), (vec![7; 32], vec![3])],
                _ => vec![],
            };
            let mut storage = EthTrie::new(Arc::new(MemoryDB::new(true)));
            for (k, v) in &records {
                storage.insert(k, v).unwrap();
            }
            let mut value = vec![i; 40];
            value.extend_from_slice(storage.root_hash().unwrap().as_slice());
            let key = keccak256([i]).to_vec();
            accounts.insert(&key, &value).unwrap();
            entries.push((key, value, records));
        }
        entries.reverse(); // not in key order, like a zq2 checkpoint
        (entries, accounts.root_hash().unwrap())
    }

    fn root(entries: Vec<Entry>) -> Result<StateRoot> {
        let scratch = std::env::temp_dir().join(format!("zil-snapshot-state-root-test-{}-{:?}", std::process::id(), std::thread::current().id()));
        let r = root_of(
            |f| {
                for (k, v, s) in entries {
                    f(k, v, s)?;
                }
                Ok(())
            },
            &scratch,
        );
        let _ = std::fs::remove_file(&scratch);
        r
    }

    #[test]
    fn recomputes_the_state_root() {
        let (entries, expected) = state();
        let r = root(entries).unwrap();
        assert_eq!((r.root, r.accounts, r.records), (expected, 3, 3));
    }

    #[test]
    fn a_changed_account_changes_the_root() {
        let (mut entries, expected) = state();
        entries[0].1[0] ^= 1;
        assert_ne!(root(entries).unwrap().root, expected);
    }

    #[test]
    fn a_changed_storage_record_is_refused() {
        let (mut entries, _) = state();
        let i = entries.iter().position(|e| !e.2.is_empty()).unwrap();
        entries[i].2[0].1[0] ^= 1;
        let err = root(entries).unwrap_err().to_string();
        assert!(err.contains("storage records hash to"), "{err}");
    }
}
