//! The accounts of the snapshot state, decoded from a Zilliqa 2 checkpoint file.
//!
//! A checkpoint (`<block>.ckpt`, published in the `zq2-mainnet-checkpoint` bucket, or the file zil-state-export
//! writes from a node's state, with `block.json` instead of the blocks) is a ZIP64 archive whose
//! members are zstd-compressed. `state.bincode` holds the full state trie as a sequence of
//! (key, account, storage records), outer encoding bincode `standard()` (varints):
//!   key: Vec<u8> (keccak256(address)), account: Vec<u8>, storage: Vec<(Vec<u8>, Vec<u8>)>.
//! The account bytes are bincode `legacy()` (fixint, little endian):
//!   nonce u64, balance u128, code enum (u32 tag 0 = Evm(Vec<u8>), 1 = Scilla {..}), storage root [u8; 32].
//! Out: accounts.tsv, one row per account: key \t nonce \t balance \t kind (eoa | evm | scilla) \t storage records.
use anyhow::{Context, Result, anyhow, bail, ensure};
use num_bigint::BigUint;
use std::fs::File;
use std::io::{BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::Path;

struct Reader<R: Read> {
    r: R,
}

impl<R: Read> Reader<R> {
    fn bytes(&mut self, n: usize) -> Result<Vec<u8>> {
        let mut b = vec![0; n];
        self.r.read_exact(&mut b)?;
        Ok(b)
    }
    fn skip(&mut self, n: u64) -> Result<()> {
        let got = std::io::copy(&mut (&mut self.r).take(n), &mut std::io::sink())?;
        ensure!(got == n, "truncated state");
        Ok(())
    }
    /// bincode `standard()` varint; `None` at the end of the stream.
    fn varint(&mut self) -> Result<Option<u64>> {
        let mut b = [0u8; 1];
        if self.r.read(&mut b)? == 0 {
            return Ok(None);
        }
        let size = match b[0] {
            v @ 0..=250 => return Ok(Some(v as u64)),
            251 => 2,
            252 => 4,
            253 => 8,
            _ => bail!("unsupported varint marker {}", b[0]),
        };
        let mut v = [0u8; 8];
        self.r.read_exact(&mut v[..size])?;
        Ok(Some(u64::from_le_bytes(v)))
    }
    fn len(&mut self) -> Result<usize> {
        Ok(self.varint()?.ok_or_else(|| anyhow!("truncated state"))? as usize)
    }
}

/// A zstd-compressed member of the checkpoint archive.
fn member(path: &Path, name: &str) -> Result<Reader<impl Read>> {
    let mut zip = zip::ZipArchive::new(BufReader::new(File::open(path)?))?;
    let i = zip.index_for_name(name).with_context(|| format!("no {name} in the checkpoint"))?;
    let e = zip.by_index_raw(i)?;
    #[allow(deprecated)]
    let method = e.compression().to_u16();
    let (start, size) = (e.data_start(), e.compressed_size());
    ensure!(method == 93, "{name}: compression method {method}, expected zstd (93)");
    let mut f = File::open(path)?;
    f.seek(SeekFrom::Start(start))?;
    let mut dec = zstd::stream::read::Decoder::new(BufReader::with_capacity(1 << 22, f.take(size)))?;
    dec.window_log_max(31)?;
    Ok(Reader { r: BufReader::with_capacity(1 << 24, dec) })
}

pub enum Code {
    Evm(Vec<u8>),
    Scilla,
}

pub struct Account {
    pub nonce: u64,
    pub balance: u128,
    pub code: Code,
}

fn decode(n: u64, acc: &[u8]) -> Result<Account> {
    ensure!(acc.len() >= 28, "account {n}: {} bytes", acc.len());
    let code = match u32::from_le_bytes(acc[24..28].try_into()?) {
        0 => {
            ensure!(acc.len() >= 36, "account {n}: truncated code");
            let len = u64::from_le_bytes(acc[28..36].try_into()?) as usize;
            Code::Evm(acc.get(36..36 + len).with_context(|| format!("account {n}: truncated code"))?.to_vec())
        }
        1 => Code::Scilla,
        t => bail!("account {n}: unknown code tag {t}"),
    };
    Ok(Account { nonce: u64::from_le_bytes(acc[0..8].try_into()?), balance: u128::from_le_bytes(acc[8..24].try_into()?), code })
}

/// Every account of the checkpoint's state: its key, the account, its number of storage records and, where
/// `storage` selects the account, the records.
pub fn read(
    ckpt: &Path,
    storage: impl Fn(&Account) -> bool,
    mut f: impl FnMut(Vec<u8>, Account, u64, Vec<(Vec<u8>, Vec<u8>)>) -> Result<()>,
) -> Result<()> {
    let mut r = member(ckpt, "state.bincode")?;
    let mut n = 0u64;
    while let Some(klen) = r.varint()? {
        let key = r.bytes(klen as usize)?;
        let alen = r.len()?;
        let acc = decode(n, &r.bytes(alen)?)?;
        let nrec = r.len()? as u64;
        let keep = storage(&acc);
        let mut recs = vec![];
        for _ in 0..nrec {
            let k = r.len()?;
            if keep {
                let k = r.bytes(k)?;
                let v = r.len()?;
                recs.push((k, r.bytes(v)?));
            } else {
                r.skip(k as u64)?;
                let v = r.len()? as u64;
                r.skip(v)?;
            }
        }
        f(key, acc, nrec, recs)?;
        n += 1;
        if n % 1_000_000 == 0 {
            eprintln!("{n} accounts");
        }
    }
    Ok(())
}

/// Every account of the state as the trie holds it: its key, its raw account value and its raw storage records.
pub fn read_raw(ckpt: &Path, mut f: impl FnMut(Vec<u8>, Vec<u8>, Vec<(Vec<u8>, Vec<u8>)>) -> Result<()>) -> Result<()> {
    let mut r = member(ckpt, "state.bincode")?;
    let mut n = 0u64;
    while let Some(klen) = r.varint()? {
        let key = r.bytes(klen as usize)?;
        let alen = r.len()?;
        let value = r.bytes(alen)?;
        let nrec = r.len()?;
        let mut recs = Vec::with_capacity(nrec.min(1 << 20));
        for _ in 0..nrec {
            let k = r.len()?;
            let k = r.bytes(k)?;
            let v = r.len()?;
            recs.push((k, r.bytes(v)?));
        }
        f(key, value, recs)?;
        n += 1;
        if n % 1_000_000 == 0 {
            eprintln!("{n} accounts");
        }
    }
    Ok(())
}

/// The state root that a zil-state-export file records for its block (`block.json`); `None` for a zq2 checkpoint.
pub fn recorded_state_root(ckpt: &Path) -> Result<Option<[u8; 32]>> {
    if zip::ZipArchive::new(BufReader::new(File::open(ckpt)?))?.index_for_name("block.json").is_none() {
        return Ok(None);
    }
    let mut s = String::new();
    member(ckpt, "block.json")?.r.read_to_string(&mut s)?;
    let b: serde_json::Value = serde_json::from_str(&s).context("block.json")?;
    let root = crate::abi::unhex(b["stateRoot"].as_str().context("block.json: stateRoot")?)?;
    Ok(Some(root.try_into().map_err(|_| anyhow!("block.json: the state root is not 32 bytes"))?))
}

/// The number and hash of the block whose state the checkpoint holds: `block.json` of a zil-state-export file, the
/// epoch parent of a zq2 checkpoint.
pub fn block(ckpt: &Path) -> Result<(u64, [u8; 32])> {
    if zip::ZipArchive::new(BufReader::new(File::open(ckpt)?))?.index_for_name("block.json").is_some() {
        let mut s = String::new();
        member(ckpt, "block.json")?.r.read_to_string(&mut s)?;
        let b: serde_json::Value = serde_json::from_str(&s).context("block.json")?;
        let hash = crate::abi::unhex(b["hash"].as_str().context("block.json: hash")?)?;
        return Ok((
            b["number"].as_u64().context("block.json: number")?,
            hash.try_into().map_err(|_| anyhow!("block.json: the hash is not 32 bytes"))?,
        ));
    }
    let mut r = member(ckpt, "epoch_parent.bincode")?;
    r.len()?;
    let number = r.len()? as u64;
    Ok((number, r.bytes(32)?.try_into().unwrap()))
}

/// Decodes the accounts of the checkpoint at `ckpt` into `out` (accounts.tsv).
pub fn accounts(ckpt: &Path, out: &Path) -> Result<()> {
    let mut w = BufWriter::new(File::create(out)?);
    let (mut n, mut cnt, mut tot) = (0u64, [0u64; 3], [BigUint::default(), BigUint::default(), BigUint::default()]);
    const KINDS: [&str; 3] = ["eoa", "evm", "scilla"];
    read(ckpt, |_| false, |key, acc, nrec, _| {
        let kind = match acc.code {
            Code::Evm(c) if c.is_empty() => 0,
            Code::Evm(_) => 1,
            Code::Scilla => 2,
        };
        writeln!(w, "{}\t{}\t{}\t{}\t{nrec}", crate::abi::hex(&key), acc.nonce, acc.balance, KINDS[kind])?;
        cnt[kind] += 1;
        tot[kind] += acc.balance;
        n += 1;
        Ok(())
    })?;
    w.flush()?;
    println!("accounts {n}");
    for i in 0..3 {
        println!("{}: {} accounts, {} wei", KINDS[i], cnt[i], tot[i]);
    }
    Ok(())
}
