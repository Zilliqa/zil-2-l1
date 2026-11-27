//! The accounts of the snapshot state, decoded from a Zilliqa 2 checkpoint file.
//!
//! A checkpoint (`<block>.ckpt`, published in the `zq2-mainnet-checkpoint` bucket) is a ZIP64 archive whose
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

/// Offset and compressed size of the `state.bincode` member.
fn locate_state(path: &Path) -> Result<(u64, u64, u16)> {
    let mut zip = zip::ZipArchive::new(BufReader::new(File::open(path)?))?;
    let (start, size, method) = {
        let i = zip.index_for_name("state.bincode").context("no state.bincode in the checkpoint")?;
        let e = zip.by_index_raw(i)?;
        #[allow(deprecated)]
        let method = e.compression().to_u16();
        (e.data_start(), e.compressed_size(), method)
    };
    Ok((start, size, method))
}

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

/// Decodes the accounts of the checkpoint at `ckpt` into `out` (accounts.tsv).
pub fn accounts(ckpt: &Path, out: &Path) -> Result<()> {
    let (start, size, method) = locate_state(ckpt)?;
    ensure!(method == 93, "state.bincode: compression method {method}, expected zstd (93)");
    let mut f = File::open(ckpt)?;
    f.seek(SeekFrom::Start(start))?;
    let mut dec = zstd::stream::read::Decoder::new(BufReader::with_capacity(1 << 22, f.take(size)))?;
    dec.window_log_max(31)?;
    let mut r = Reader { r: BufReader::with_capacity(1 << 24, dec) };
    let mut w = BufWriter::new(File::create(out)?);
    let (mut n, mut cnt, mut tot) = (0u64, [0u64; 3], [BigUint::default(), BigUint::default(), BigUint::default()]);
    const KINDS: [&str; 3] = ["eoa", "evm", "scilla"];
    while let Some(klen) = r.varint()? {
        let key = r.bytes(klen as usize)?;
        let alen = r.len()?;
        let acc = r.bytes(alen)?;
        let nrec = r.len()?;
        for _ in 0..nrec {
            let k = r.len()? as u64;
            r.skip(k)?;
            let v = r.len()? as u64;
            r.skip(v)?;
        }
        ensure!(acc.len() >= 28, "account {n}: {} bytes", acc.len());
        let nonce = u64::from_le_bytes(acc[0..8].try_into()?);
        let balance = BigUint::from_bytes_le(&acc[8..24]);
        let kind = match u32::from_le_bytes(acc[24..28].try_into()?) {
            0 => {
                ensure!(acc.len() >= 36, "account {n}: truncated code");
                if u64::from_le_bytes(acc[28..36].try_into()?) == 0 { 0 } else { 1 }
            }
            1 => 2,
            t => bail!("account {n}: unknown code tag {t}"),
        };
        writeln!(w, "{}\t{nonce}\t{balance}\t{}\t{nrec}", crate::abi::hex(&key), KINDS[kind])?;
        cnt[kind] += 1;
        tot[kind] += &balance;
        n += 1;
        if n % 1_000_000 == 0 {
            eprintln!("{n} accounts");
        }
    }
    w.flush()?;
    println!("accounts {n}");
    for i in 0..3 {
        println!("{}: {} accounts, {} wei", KINDS[i], cnt[i], tot[i]);
    }
    Ok(())
}
