//! The state root of a state file (a Zilliqa 2 checkpoint or a zil-state-export file), recomputed from the file
//! itself. The file holds the state trie's entries as the trie stores them: each account's key (keccak256 of its
//! address) and raw value, whose last 32 bytes are the root of the account's storage trie, and the storage trie's raw
//! records. The storage tries are rebuilt with zq2's own trie implementation (eth_trie) and each root is checked
//! against the one its account records; the account trie's root is then built from the accounts in key order.
//!
//! That root, compared with the state root of the block (which a block explorer or any node shows for it), proves
//! that the file holds exactly that block's state, whoever made the file: a change to any account's nonce, balance,
//! code or storage value changes the root.
use alloy::primitives::B256;
use alloy::trie::{HashBuilder, Nibbles};
use anyhow::{Context, Result, bail, ensure};
use rusqlite::OptionalExtension;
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
    /// the size of the scratch file of account values in the system's temp directory
    pub scratch_bytes: u64,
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
    Ok(StateRoot { root: builder.root(), accounts: index.len() as u64, records, scratch_bytes: offset })
}

/// The state root of `file`, checked against the database `db`: the file's block must be that canonical block of the
/// database, and the file's state must hash to that block's state root. The compilation's checkpoint stage runs it.
pub fn check_against_db(file: &Path, db: &Path) -> Result<StateRoot> {
    let (number, hash) = crate::checkpoint::block(file)?;
    let conn = rusqlite::Connection::open_with_flags(db, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
        .with_context(|| format!("database {}", db.display()))?;
    let (db_hash, db_root): (Vec<u8>, Vec<u8>) = conn
        .query_row("SELECT block_hash, state_root_hash FROM blocks WHERE height = ?1 AND is_canonical", [number], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .optional()?
        .with_context(|| format!("block {number} is not a canonical block of the database"))?;
    ensure!(db_hash == hash, "the state file's block {number} is 0x{}, the database's 0x{}", crate::abi::hex(&hash), crate::abi::hex(&db_hash));
    let computed = compute(file)?;
    ensure!(
        computed.root.as_slice() == db_root.as_slice(),
        "the state file's state hashes to {}, but block {number}'s state root is 0x{}: the file does not hold that block's state",
        computed.root,
        crate::abi::hex(&db_root)
    );
    Ok(computed)
}

/// `zil-snapshot state-root`: the file's block and recomputed state root, as JSON; fails if the root differs from the
/// one the file records (a zil-state-export file's block.json) or, with `eth_rpc`, from the state root and the hash a
/// node reports for that block. The JSON is printed in every case, then the first mismatch fails the command.
pub async fn cmd(file: &Path, eth_rpc: Option<&str>) -> Result<()> {
    let (number, hash) = crate::checkpoint::block(file)?;
    let hash = format!("0x{}", crate::abi::hex(&hash));
    let computed = compute(file)?;
    let mut out = serde_json::json!({
        "block": number,
        "blockHash": hash,
        "stateRoot": computed.root.to_string(),
        "accounts": computed.accounts,
        "storageRecords": computed.records,
        "scratchFileBytes": computed.scratch_bytes,
    });
    let mut mismatch = None;
    if let Some(recorded) = crate::checkpoint::recorded_state_root(file)? {
        let matches = B256::from(recorded) == computed.root;
        out["recordedStateRootMatches"] = matches.into();
        if !matches {
            mismatch = Some(format!("the file records the state root 0x{}, but its state hashes to {}", crate::abi::hex(&recorded), computed.root));
        }
    }
    if let Some(url) = eth_rpc {
        // the shared client: request timeout and retries on transient errors, as the compile stages use
        let rpc = crate::rpc::Rpc::new(url, 0, 1)?;
        let block = rpc
            .call("eth_getBlockByNumber", serde_json::json!([format!("0x{number:x}"), false]))
            .await
            .map_err(|e| anyhow::anyhow!("eth_getBlockByNumber {number} on {url}: rpc error {e}"))?;
        ensure!(!block.is_null(), "{url} has no block {number}");
        let node_root = block["stateRoot"].as_str().context("the node's block has no stateRoot")?.to_lowercase();
        let node_hash = block["hash"].as_str().context("the node's block has no hash")?.to_lowercase();
        out["nodeStateRootMatches"] = (node_root == computed.root.to_string()).into();
        out["nodeBlockHashMatches"] = (node_hash == hash).into();
        if node_hash != hash {
            mismatch.get_or_insert(format!("the node's block {number} is {node_hash}, the file's {hash}"));
        } else if node_root != computed.root.to_string() {
            mismatch.get_or_insert(format!("the node's state root of block {number} is {node_root}, the file's state hashes to {}", computed.root));
        }
    }
    println!("{out}");
    if let Some(m) = mismatch {
        bail!(m);
    }
    if eth_rpc.is_none() {
        eprintln!(
            "the root is computed, not yet compared: compare stateRoot with the state root a block explorer or another node shows for block {number} ({hash}), or pass --eth-rpc"
        );
    }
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
            // values of different lengths, one long like an account with contract code (over 250 bytes: a 3-byte
            // length in the file)
            let mut value = vec![i; [40, 300, 1][i as usize]];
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
    fn an_account_twice_is_refused() {
        let (mut entries, _) = state();
        entries.push(entries[0].clone());
        let err = root(entries).unwrap_err().to_string();
        assert!(err.contains("appears twice"), "{err}");
    }

    /// bincode standard()'s varint, as the state files hold lengths and counts
    fn varint(n: usize, out: &mut Vec<u8>) {
        match n {
            0..=250 => out.push(n as u8),
            251..=0xffff => {
                out.push(251);
                out.extend_from_slice(&(n as u16).to_le_bytes());
            }
            _ => {
                out.push(252);
                out.extend_from_slice(&(n as u32).to_le_bytes());
            }
        }
    }

    /// a zil-state-export file of `entries`, for block 7 with `hash`, recording `root`
    fn export_file(entries: &[Entry], hash: B256, root: B256) -> std::path::PathBuf {
        use std::io::Write;
        let mut state = vec![];
        for (k, v, recs) in entries {
            varint(k.len(), &mut state);
            state.extend_from_slice(k);
            varint(v.len(), &mut state);
            state.extend_from_slice(v);
            varint(recs.len(), &mut state);
            for (rk, rv) in recs {
                varint(rk.len(), &mut state);
                state.extend_from_slice(rk);
                varint(rv.len(), &mut state);
                state.extend_from_slice(rv);
            }
        }
        let path = std::env::temp_dir().join(format!("zil-snapshot-export-test-{}-{root}", std::process::id()));
        let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
        let options = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Zstd);
        zip.start_file("block.json", options).unwrap();
        zip.write_all(serde_json::json!({"number": 7, "hash": hash.to_string(), "stateRoot": root.to_string()}).to_string().as_bytes()).unwrap();
        zip.start_file("state.bincode", options).unwrap();
        zip.write_all(&state).unwrap();
        zip.finish().unwrap();
        path
    }

    /// a database whose canonical block 7 has `hash` and `root`
    fn database(hash: B256, root: B256) -> std::path::PathBuf {
        let path = std::env::temp_dir().join(format!("zil-snapshot-db-test-{}-{hash}-{root}.sqlite3", std::process::id()));
        let _ = std::fs::remove_file(&path);
        let conn = rusqlite::Connection::open(&path).unwrap();
        conn.execute_batch("CREATE TABLE blocks (height INTEGER, block_hash BLOB, state_root_hash BLOB, is_canonical BOOLEAN)").unwrap();
        conn.execute("INSERT INTO blocks VALUES (7, ?1, ?2, 1)", (hash.as_slice(), root.as_slice())).unwrap();
        path
    }

    #[test]
    fn reads_an_export_file_and_checks_it_against_the_database() {
        let (entries, expected) = state();
        let hash = B256::repeat_byte(0xab);
        let file = export_file(&entries, hash, expected);
        // the file's contents as read_raw returns them, its block and its recorded root
        let mut read = vec![];
        crate::checkpoint::read_raw(&file, |k, v, recs| {
            read.push((k, v, recs));
            Ok(())
        })
        .unwrap();
        assert_eq!(read, entries);
        assert_eq!(crate::checkpoint::block(&file).unwrap(), (7, hash.0));
        assert_eq!(crate::checkpoint::recorded_state_root(&file).unwrap(), Some(expected.0));
        // its state root, against a database whose block 7 has that root, another root, or another hash
        let dbs = [database(hash, expected), database(hash, B256::repeat_byte(1)), database(B256::repeat_byte(2), expected)];
        assert_eq!(check_against_db(&file, &dbs[0]).unwrap().root, expected);
        let err = check_against_db(&file, &dbs[1]).unwrap_err().to_string();
        assert!(err.contains("does not hold that block's state"), "{err}");
        let err = check_against_db(&file, &dbs[2]).unwrap_err().to_string();
        assert!(err.contains("the database's"), "{err}");
        for f in dbs.iter().chain([&file]) {
            let _ = std::fs::remove_file(f);
        }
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
