//! Every BLS key that was ever in the deposit contract's committee,
//! by sampling getStakers() once per epoch (3600 blocks) from the first block with available state up to
//! the snapshot; then getStakerData(key) at the snapshot and at the last block each key was seen.
//! Out: validator_keys.json
use crate::abi::{as_addr, as_bytes, as_seq, as_uint, calldata, dec, hex};
use crate::fmtjson::J;
use crate::rpc::{DEPOSIT, Rpc, ok};
use alloy::dyn_abi::DynSolValue;
use anyhow::{Context, Result, ensure};
use std::collections::BTreeMap;
use std::path::Path;

pub const FIRST_STATE: u64 = 4770088; // lowest block for which api.zilliqa.com serves state
const STEP: u64 = 3600;
pub const STAKER_T: [&str; 3] = ["uint256", "uint256", "(address,address,bytes,(uint256,uint256)[],address)"];

pub async fn run(rpc: &Rpc, out: &Path, first_state: u64) -> Result<()> {
    let snap = rpc.block;
    ensure!(first_state <= snap, "first available state is after the snapshot");
    let mut blocks: Vec<u64> = (first_state..snap).step_by(STEP as usize).collect();
    blocks.push(snap);
    let data = calldata("getStakers()", &[]);
    let reqs: Vec<_> = blocks.iter().map(|b| rpc.eth_call_req(DEPOSIT, &data, None, Some(*b), None)).collect();
    let res = rpc.batch(&reqs, 50).await?;
    let mut first: BTreeMap<String, u64> = BTreeMap::new();
    let mut last: BTreeMap<String, u64> = BTreeMap::new();
    for (b, r) in blocks.iter().zip(&res) {
        let v = ok(r).with_context(|| format!("getStakers at block {b}"))?;
        for k in as_seq(&dec(&["bytes[]"], v)?[0])? {
            let k = format!("0x{}", hex(&as_bytes(k)?));
            first.entry(k.clone()).or_insert(*b);
            last.insert(k, *b);
        }
    }
    println!("{} distinct keys sampled", first.len());
    let keys: Vec<&String> = first.keys().collect(); // sorted
    let mut reqs = vec![];
    for k in &keys {
        let cd = calldata("getStakerData(bytes)", &[DynSolValue::Bytes(crate::abi::unhex(k)?)]);
        reqs.push(rpc.eth_call_req(DEPOSIT, &cd, None, None, None));
        reqs.push(rpc.eth_call_req(DEPOSIT, &cd, None, Some(last[*k]), None));
    }
    let res = rpc.batch(&reqs, 40).await?;
    let mut o = J::obj();
    for (i, k) in keys.iter().enumerate() {
        let now = dec(&STAKER_T, ok(&res[2 * i])?)?;
        let then = dec(&STAKER_T, ok(&res[2 * i + 1])?)?;
        let ns = as_seq(&now[2])?;
        let ts = as_seq(&then[2])?;
        let mut w = vec![];
        for x in as_seq(&ns[3])? {
            let p = as_seq(x)?;
            w.push(J::Arr(vec![J::Int(as_uint(&p[0])?), J::str(as_uint(&p[1])?.to_string())]));
        }
        o.push(
            k,
            J::obj()
                .kv("first_seen", J::int(first[*k]))
                .kv("last_seen", J::int(last[*k]))
                .kv(
                    "snap",
                    J::obj()
                        .kv("index", J::Int(as_uint(&now[0])?))
                        .kv("balance", J::str(as_uint(&now[1])?.to_string()))
                        .kv("control", J::str(as_addr(&ns[0])?))
                        .kv("reward", J::str(as_addr(&ns[1])?))
                        .kv("withdrawals", J::Arr(w))
                        .kv("signing", J::str(as_addr(&ns[4])?))
                        .build(),
                )
                .kv(
                    "at_last_seen",
                    J::obj()
                        .kv("balance", J::str(as_uint(&then[1])?.to_string()))
                        .kv("control", J::str(as_addr(&ts[0])?))
                        .kv("reward", J::str(as_addr(&ts[1])?))
                        .build(),
                )
                .build(),
        );
    }
    std::fs::write(out.join("validator_keys.json"), o.build().dump_indent())?;
    println!("{}", rpc.stats_str());
    Ok(())
}
