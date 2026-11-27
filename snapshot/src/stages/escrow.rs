//! Per-address ZIL escrow balances at the snapshot block.
//! Candidates = staked_zils_001.bin sources whose destination is the escrow (fork lodges, no receipts, so no
//! Deposited event) ∪ Deposited.from ∪ Released.oldAddress from the logs. Amount = escrow.balanceOf(addr).
//! Out: escrow_balances.tsv
use crate::abi::{addr_arg, addr_key, calldata, topic};
use crate::logs::{self, topic_addr};
use crate::fmtjson::{commas_f, to_f64};
use crate::rpc::{ESCROW, Rpc, hex_int, ok};
use anyhow::{Context, Result, ensure};
use num_bigint::BigInt;
use serde_json::json;
use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::io::Write;
use std::path::{Path, PathBuf};

pub async fn run(rpc: &Rpc, out: &Path, log_files: &[PathBuf]) -> Result<()> {
    let dep_t = topic("Deposited(address,uint256)");
    let rel_t = topic("Released(address,address,uint256)");
    let mut cand: BTreeMap<String, BTreeSet<&str>> = BTreeMap::new();
    for l in std::fs::read_to_string(out.join("staked_zils.tsv"))?.lines() {
        let f: Vec<&str> = l.split_whitespace().collect();
        if f.len() == 5 && f[3] == ESCROW {
            cand.entry(f[2].to_string()).or_default().insert("zq1_staking_fork");
        }
    }
    let (mut n_dep, mut n_rel) = (0u64, 0u64);
    let (mut dep_sum, mut rel_sum) = (BigInt::from(0), BigInt::from(0));
    let mut seen = HashSet::new();
    for f in log_files {
        logs::read(f, rpc.block, |l| {
            if l.address != ESCROW || !seen.insert((l.tx.clone(), l.log_index)) || l.topics.is_empty() {
                return;
            }
            let v = || BigInt::parse_bytes(l.data[2..].as_bytes(), 16).unwrap_or_default();
            if l.topics[0] == dep_t {
                cand.entry(topic_addr(&l.topics[1])).or_default().insert("Deposited");
                n_dep += 1;
                dep_sum += v();
            } else if l.topics[0] == rel_t {
                cand.entry(topic_addr(&l.topics[1])).or_default().insert("Released");
                n_rel += 1;
                rel_sum += v();
            }
        })?;
    }
    let addrs: Vec<&String> = cand.keys().collect();
    let reqs: Vec<_> = addrs
        .iter()
        .map(|a| Ok(rpc.eth_call_req(ESCROW, &calldata("balanceOf(address)", &[addr_arg(a)?]), None, None, None)))
        .collect::<Result<_>>()?;
    let res = rpc.batch(&reqs, 100).await?;
    let (mut tot, mut nz) = (BigInt::from(0), 0u64);
    let mut f = std::io::BufWriter::new(std::fs::File::create(out.join("escrow_balances.tsv"))?);
    writeln!(f, "key\taddress\tescrow_wei\tsources")?;
    for (a, r) in addrs.iter().zip(&res) {
        let v = hex_int(ok(r).with_context(|| format!("escrow balanceOf({a})"))?)?;
        tot += &v;
        if v != BigInt::from(0) {
            nz += 1;
            let src: Vec<&str> = cand[*a].iter().copied().collect();
            writeln!(f, "{}\t{a}\t{v}\t{}", addr_key(a)?, src.join(","))?;
        }
    }
    f.flush()?;
    let bal = hex_int(ok(&rpc.call("eth_getBalance", json!([ESCROW, rpc.snap_hex()])).await)?)?;
    let z = |x: &BigInt| commas_f(to_f64(x) / 1e18, 0);
    let z6 = |x: &BigInt| commas_f(to_f64(x) / 1e18, 6);
    println!("Deposited events {n_dep} ({} ZIL), Released events {n_rel} ({} ZIL)", z(&dep_sum), z(&rel_sum));
    println!("candidates {}, non-zero balances {nz}", addrs.len());
    println!("sum balanceOf  {tot} wei = {} ZIL", z6(&tot));
    println!("escrow balance {bal} wei = {} ZIL", z6(&bal));
    let un = &bal - &tot;
    println!("unexplained    {un} wei = {} ZIL", z6(&un));
    ensure!(un == BigInt::from(0), "escrow has {un} wei of unexplained balance");
    println!("{}", rpc.stats_str());
    Ok(())
}
