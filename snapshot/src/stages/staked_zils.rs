//! Parse staked_zils_001.bin (zilliqa/src/zq1_staking.rs format:
//! u64 LE count, then count x [source 20B | destination 20B | amount u128 LE]). Destination == escrow
//! proxy => source's balance + amount was lodged to the escrow under msg.sender = source.
//! Out: staked_zils.tsv (index, block, source, destination, amount_wei)
use crate::abi::hex;
use crate::fmtjson::commas_f;
use crate::rpc::ESCROW;
use anyhow::{Result, ensure};
use std::collections::HashSet;
use std::io::Write;
use std::path::Path;

const START: u64 = 39257675; // zq2-mainnet.toml: invalidate_zq1_staking_contract fork height

pub fn run(path: &Path, out: &Path) -> Result<()> {
    let b = std::fs::read(path)?;
    ensure!(b.len() >= 8, "short file");
    let n = u64::from_le_bytes(b[..8].try_into()?) as usize;
    ensure!(b.len() == 8 + n * 56, "size mismatch: {} entries, {} bytes", n, b.len());
    let (mut esc, mut tot, mut esc_amt) = (0u64, 0u128, 0u128);
    let mut srcs = HashSet::new();
    let mut f = std::io::BufWriter::new(std::fs::File::create(out.join("staked_zils.tsv"))?);
    for i in 0..n {
        let o = 8 + i * 56;
        let src = format!("0x{}", hex(&b[o..o + 20]));
        let dst = format!("0x{}", hex(&b[o + 20..o + 40]));
        let amt = u128::from_le_bytes(b[o + 40..o + 56].try_into()?);
        writeln!(f, "{i}\t{}\t{src}\t{dst}\t{amt}", START + i as u64 / 100)?;
        tot += amt;
        if dst == ESCROW {
            esc += 1;
            esc_amt += amt;
        }
        srcs.insert(src);
    }
    f.flush()?;
    println!(
        "entries {n}, distinct sources {}, total {} ZIL; to escrow {esc} entries {} ZIL; last block {}",
        srcs.len(),
        commas_f(tot as f64 / 1e18, 0),
        commas_f(esc_amt as f64 / 1e18, 0),
        START + (n as u64).saturating_sub(1) / 100
    );
    Ok(())
}
