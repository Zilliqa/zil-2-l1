//! Checks that accounts.tsv is the checkpoint's state: the balances of a few probe accounts (deposit, escrow, zero
//! address, four pools) in accounts.tsv against the checkpoint at the snapshot block. Only a stale accounts.tsv or an
//! --accounts file of another state fails it.
use crate::abi::{keccak_hex_nopfx, unhex};
use crate::rpc::{DEPOSIT, ESCROW, Rpc, hex_int, ok};
use anyhow::{Result, anyhow, ensure};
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

pub async fn run(rpc: &Rpc, accounts: &Path) -> Result<()> {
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
    let reqs: Vec<_> = PROBE.iter().map(|a| ("eth_getBalance".to_string(), json!([a, rpc.snap_hex()]))).collect();
    let res = rpc.batch(&reqs, 100).await?;
    for (a, r) in PROBE.iter().zip(&res) {
        let v = hex_int(ok(r)?)?;
        let c = ck.get(a).ok_or_else(|| anyhow!("probe {a} not in {}", accounts.display()))?;
        ensure!(&v == c, "{}: {a} has {c} wei, the checkpoint {v} at block {}", accounts.display(), rpc.block);
    }
    println!("{} matches the checkpoint at block {} ({} probes)", accounts.display(), rpc.block, PROBE.len());
    Ok(())
}
