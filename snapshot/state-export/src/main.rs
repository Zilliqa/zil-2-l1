use alloy_primitives::{B256, hex, keccak256};
use anyhow::{Context, Result, ensure};
use clap::Parser;
use eth_trie::{EthTrie, TrieError};
use rayon::prelude::*;
use rusqlite::{Connection, OpenFlags, OptionalExtension, config::DbConfig};
use std::io::Write;
use std::num::NonZeroUsize;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Instant;

const SPLIT: usize = 1000;

#[derive(Parser)]
#[command(version, about = "Export the state of one block of a zq2 node as a checkpoint file holding only the accounts")]
struct Cli {
    #[arg(help = "The node's database directory (<data_dir>/<shard_id>) with db.sqlite3 and state.rocksdb, opened read-only")]
    dir: PathBuf,
    #[arg(help = "The canonical block whose state is exported")]
    block: u64,
    #[arg(help = "The checkpoint file to write")]
    out: PathBuf,
    #[arg(long, default_value = "32", help = "Threads reading the state, each with one read in flight")]
    threads: NonZeroUsize,
}

struct Nodes {
    rocks: rocksdb::DB,
    sqlite: Mutex<Connection>,
    sqlite_trie: bool,
}

impl Nodes {
    fn node(&self, key: &[u8]) -> Result<Option<Vec<u8>>> {
        let mut it = self.rocks.iterator(rocksdb::IteratorMode::From(key, rocksdb::Direction::Forward));
        let value = match it.next().transpose()? {
            Some((k, v)) if k.starts_with(key) => Some(v.to_vec()),
            _ if self.sqlite_trie => self
                .sqlite
                .lock()
                .unwrap()
                .query_row("SELECT value FROM state_trie WHERE key = ?1", [key], |r| r.get(0))
                .optional()?,
            _ => None,
        };
        if let Some(v) = &value {
            ensure!(keccak256(v).as_slice() == key, "trie node {} does not hash to its key", hex::encode_prefixed(key));
        }
        Ok(value)
    }
}

impl eth_trie::DB for Nodes {
    type Error = TrieError;

    fn get(&self, key: &[u8]) -> Result<Option<Vec<u8>>, TrieError> {
        self.node(key).map_err(|e| TrieError::DB(e.to_string()))
    }

    fn insert(&self, _: &[u8], _: Vec<u8>) -> Result<(), TrieError> {
        Err(TrieError::DB("the state is read-only".to_string()))
    }

    fn remove(&self, _: &[u8]) -> Result<(), TrieError> {
        Err(TrieError::DB("the state is read-only".to_string()))
    }

    fn flush(&self) -> Result<(), TrieError> {
        Ok(())
    }
}

fn main() -> Result<()> {
    let cli = Cli::parse();
    let wal = cli.dir.join("db.sqlite3-wal").exists();
    let mode = if wal { "vfs=unix-none&mode=ro" } else { "immutable=1" };
    let sqlite = Connection::open_with_flags(
        format!("file:{}?{mode}", cli.dir.join("db.sqlite3").display()),
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX | OpenFlags::SQLITE_OPEN_URI,
    )
    .with_context(|| format!("{}/db.sqlite3", cli.dir.display()))?;
    if wal {
        sqlite.set_db_config(DbConfig::SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, true)?;
        sqlite.pragma_update(None, "locking_mode", "EXCLUSIVE")?;
    }
    let (hash, root): (Vec<u8>, Vec<u8>) = sqlite
        .query_row(
            "SELECT block_hash, state_root_hash FROM blocks WHERE height = ?1 AND is_canonical",
            [cli.block],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .with_context(|| format!("{}/db.sqlite3", cli.dir.display()))?
        .with_context(|| format!("block {} is not a canonical block of the database", cli.block))?;
    let sqlite_trie = sqlite.query_row(
        "SELECT count(*) > 0 FROM sqlite_master WHERE type = 'table' AND name = 'state_trie'",
        [],
        |r| r.get(0),
    )?;
    let rocks = rocksdb::DB::open_for_read_only(&rocksdb::Options::default(), cli.dir.join("state.rocksdb"), false)
        .with_context(|| format!("{}/state.rocksdb", cli.dir.display()))?;
    let trie = EthTrie::new(Arc::new(Nodes { rocks, sqlite: Mutex::new(sqlite), sqlite_trie }));
    rayon::ThreadPoolBuilder::new().num_threads(cli.threads.get()).build_global()?;
    let (hash, root) = (B256::try_from(hash.as_slice())?, B256::try_from(root.as_slice())?);
    println!("block {} {hash}, state root {root}", cli.block);

    let mut zip = zip::ZipWriter::new(std::fs::File::create(&cli.out)?);
    let options =
        zip::write::SimpleFileOptions::default().large_file(true).compression_method(zip::CompressionMethod::Zstd);
    zip.start_file("block.json", options)?;
    zip.write_all(serde_json::json!({"number": cli.block, "hash": hash.to_string(), "stateRoot": root.to_string()}).to_string().as_bytes())?;
    zip.start_file("state.bincode", options)?;
    let (state, start) = (trie.at_root(root), Instant::now());
    let (mut accounts, mut records) = (0u64, 0u64);
    for wave in (0..=255).collect::<Vec<u8>>().chunks(cli.threads.get()) {
        for (n, count, part) in wave.par_iter().map(|&b| part(&state, b)).collect::<Result<Vec<_>>>()? {
            zip.write_all(&part)?;
            accounts += n;
            records += count;
        }
        eprintln!(
            "{}/256 prefixes, {accounts} accounts, {records} storage records, {} s",
            *wave.last().unwrap() as usize + 1,
            start.elapsed().as_secs()
        );
    }
    zip.finish()?;
    println!("{}: {accounts} accounts, {records} storage records", cli.out.display());
    Ok(())
}

fn part(trie: &EthTrie<Nodes>, prefix: u8) -> Result<(u64, u64, Vec<u8>)> {
    let config = bincode::config::standard();
    let (mut accounts, mut records, mut out) = (0, 0, Vec::new());
    for account in trie.iter_by_prefix(&[prefix])? {
        let (key, value) = account?;
        ensure!(value.len() >= 32, "account {} has {} bytes", hex::encode_prefixed(&key), value.len());
        let storage = trie.at_root(B256::from_slice(&value[value.len() - 32..]));
        let mut parts = vec![self::records(&storage, None, SPLIT)?];
        if parts[0].0 == SPLIT as u64 {
            parts = (0..=255).into_par_iter().map(|b| self::records(&storage, Some(b), usize::MAX)).collect::<Result<_>>()?;
        }
        let count = parts.iter().map(|p| p.0).sum::<u64>();
        bincode::encode_into_std_write(&key, &mut out, config)?;
        bincode::encode_into_std_write(&value, &mut out, config)?;
        bincode::encode_into_std_write(count, &mut out, config)?;
        for (_, part) in parts {
            out.extend_from_slice(&part);
        }
        accounts += 1;
        records += count;
    }
    Ok((accounts, records, out))
}

fn records(trie: &EthTrie<Nodes>, prefix: Option<u8>, limit: usize) -> Result<(u64, Vec<u8>)> {
    let config = bincode::config::standard();
    let (mut count, mut out) = (0, Vec::new());
    let records = match prefix {
        Some(b) => trie.iter_by_prefix(&[b])?,
        None => trie.iter(),
    };
    for record in records.take(limit) {
        let (k, v) = record?;
        bincode::encode_into_std_write(&k, &mut out, config)?;
        bincode::encode_into_std_write(&v, &mut out, config)?;
        count += 1;
    }
    Ok((count, out))
}
