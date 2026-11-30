//! The BLS keys of the deposit contract's committee at the snapshot block (getStakers()), with their getStakerData.
//! Out: validator_keys.json
use crate::abi::{as_addr, as_bytes, as_seq, as_uint, calldata, dec, hex};
use crate::fmtjson::J;
use crate::rpc::{DEPOSIT, Rpc, ok};
use alloy::dyn_abi::DynSolValue;
use anyhow::{Context, Result};
use std::collections::BTreeSet;
use std::path::Path;

pub const STAKER_T: [&str; 3] = ["uint256", "uint256", "(address,address,bytes,(uint256,uint256)[],address)"];

pub async fn run(rpc: &Rpc, out: &Path) -> Result<()> {
    let res = rpc.batch(&[rpc.eth_call_req(DEPOSIT, &calldata("getStakers()", &[]), None, None, None)], 1).await?;
    let mut keys = BTreeSet::new();
    for k in as_seq(&dec(&["bytes[]"], ok(&res[0]).context("getStakers")?)?[0])? {
        keys.insert(format!("0x{}", hex(&as_bytes(k)?)));
    }
    println!("{} keys in the committee", keys.len());
    let mut reqs = vec![];
    for k in &keys {
        let cd = calldata("getStakerData(bytes)", &[DynSolValue::Bytes(crate::abi::unhex(k)?)]);
        reqs.push(rpc.eth_call_req(DEPOSIT, &cd, None, None, None));
    }
    let res = rpc.batch(&reqs, 40).await?;
    let mut o = J::obj();
    for (k, r) in keys.iter().zip(&res) {
        let now = dec(&STAKER_T, ok(r)?)?;
        let ns = as_seq(&now[2])?;
        let mut w = vec![];
        for x in as_seq(&ns[3])? {
            let p = as_seq(x)?;
            w.push(J::Arr(vec![J::Int(as_uint(&p[0])?), J::str(as_uint(&p[1])?.to_string())]));
        }
        o.push(
            k,
            J::obj()
                .kv("index", J::Int(as_uint(&now[0])?))
                .kv("balance", J::str(as_uint(&now[1])?.to_string()))
                .kv("control", J::str(as_addr(&ns[0])?))
                .kv("reward", J::str(as_addr(&ns[1])?))
                .kv("withdrawals", J::Arr(w))
                .kv("signing", J::str(as_addr(&ns[4])?))
                .build(),
        );
    }
    std::fs::write(out.join("validator_keys.json"), o.build().dump_indent())?;
    println!("{}", rpc.stats_str());
    Ok(())
}
