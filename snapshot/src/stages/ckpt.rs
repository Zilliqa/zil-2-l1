//! Find the block range whose RPC state matches the checkpoint balances in
//! accounts.tsv for a few probe accounts (deposit, escrow, zero address, four pools).
use crate::abi::{keccak_hex_nopfx, unhex};
use crate::rpc::{DEPOSIT, ESCROW, Rpc, hex_int, ok};
use anyhow::{Result, anyhow};
use num_bigint::BigInt;
use serde_json::json;
use std::collections::HashMap;
use std::io::BufRead;
use std::path::Path;

const PROBE: [&str; 7] = [
    DEPOSIT,
    ESCROW,
    "0x0000000000000000000000000000000000000000", // zero address
    "0x63ce81c023bb9f8a6ffa08fcf48ba885c21fcfbc", // Luganodes pool
    "0x7e3a0aebbf8ec2f12a8a885cd663ee4a490f923f", // Zillet Staking Pool
    "0x18925ce668b2bbc26dfe6f630f5c285d46b937ae", // CEX.IO pool
    "0xf35e17333bd4ad7b11e18f750afbcce14e4101b7", // Moonlet pool
];

/// Returns the (first, last) matching block and prints it.
pub async fn run(rpc: &Rpc, accounts: &Path, lo: u64, hi: u64) -> Result<Option<(u64, u64)>> {
    let mut want = HashMap::new();
    for a in PROBE {
        want.insert(keccak_hex_nopfx(&unhex(a)?), a);
    }
    let mut ck: HashMap<&str, BigInt> = HashMap::new();
    let f = std::io::BufReader::with_capacity(1 << 20, std::fs::File::open(accounts)?);
    for l in f.lines() {
        let l = l?;
        if l.len() < 64 {
            continue;
        }
        if let Some(a) = want.get(&l[..64]) {
            let bal = l.split('\t').nth(2).ok_or_else(|| anyhow!("bad line {l}"))?;
            ck.insert(a, bal.parse()?);
        }
    }
    let blocks: Vec<u64> = (lo..=hi).collect();
    let reqs: Vec<_> = blocks
        .iter()
        .flat_map(|b| PROBE.iter().map(move |a| ("eth_getBalance".to_string(), json!([a, format!("{b:#x}")]))))
        .collect();
    let res = rpc.batch(&reqs, 100).await?;
    let mut matched = vec![];
    for (i, b) in blocks.iter().enumerate() {
        let mut all = true;
        for (j, a) in PROBE.iter().enumerate() {
            let v = hex_int(ok(&res[i * PROBE.len() + j])?)?;
            let c = ck.get(a).ok_or_else(|| anyhow!("probe {a} not in accounts file"))?;
            if &v != c {
                all = false;
            }
        }
        if all {
            matched.push(*b);
        }
    }
    let r = if matched.is_empty() { None } else { Some((matched[0], *matched.last().unwrap())) };
    match r {
        Some((a, b)) => println!("blocks whose state matches all probes: ({a}, {b}) {}", matched.len()),
        None => println!("blocks whose state matches all probes: None 0"),
    }
    Ok(r)
}
