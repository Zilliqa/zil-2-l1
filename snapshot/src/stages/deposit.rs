//! Deposit contract at the snapshot: every BLS key ever staked, its future-committee
//! stake and withdrawal queue; split into pool-controlled keys (beneficiaries computed by `pools`) and direct
//! keys (beneficiary = control address); explain balance - getTotalStake().
//! Keys = the committee at the snapshot block (`validators`) ∪ StakerAdded keys from deposit logs.
//! Out: direct_stake.tsv, pools.txt, deposit_summary.json
use crate::abi::{as_addr, as_bytes, as_seq, as_uint, calldata, dec, hex, topic, unhex};
use crate::logs;
use crate::fmtjson::{J, commas};
use crate::rpc::{DEPOSIT, Rpc, hex_int, ok};
use crate::stages::validators::STAKER_T;
use alloy::dyn_abi::DynSolValue;
use anyhow::{Context, Result, ensure};
use num_bigint::BigInt;
use num_integer::Integer;
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};
use std::io::Write;
use std::path::{Path, PathBuf};

struct Info {
    current: BigInt,
    future: BigInt,
    control: String,
    reward: String,
    withdrawals: Vec<(BigInt, BigInt)>,
}

async fn call_u(rpc: &Rpc, sig: &str) -> Result<BigInt> {
    let r = rpc.call("eth_call", json!([{"to": DEPOSIT, "data": calldata(sig, &[])}, rpc.snap_hex()])).await;
    as_uint(&dec(&["uint256"], ok(&r)?)?[0])
}

pub async fn run(rpc: &Rpc, out: &Path, log_files: &[PathBuf]) -> Result<()> {
    ensure!(!log_files.is_empty(), "complete deposit event logs are required");
    let snap = BigInt::from(rpc.block);
    let added = topic("StakerAdded(bytes,uint256,uint256)");
    let vk: serde_json::Map<String, Value> = serde_json::from_str(&std::fs::read_to_string(out.join("validator_keys.json"))?)?;
    let committee: BTreeSet<String> = vk.keys().cloned().collect();
    let n_committee = committee.len();
    let mut from_logs = BTreeSet::new();
    for f in log_files {
        let mut err = None;
        logs::read(f, rpc.block, |l| {
            if l.address == DEPOSIT && l.topics.first() == Some(&added) {
                match dec(&["bytes", "uint256", "uint256"], &Value::String(l.data.clone())).and_then(|d| as_bytes(&d[0])) {
                    Ok(k) => {
                        from_logs.insert(format!("0x{}", hex(&k)));
                    }
                    Err(e) => err = Some(e),
                }
            }
        })?;
        if let Some(e) = err {
            return Err(e);
        }
    }
    let keys: Vec<String> = committee.union(&from_logs).cloned().collect(); // sorted
    let mut reqs = vec![];
    for k in &keys {
        let kb = DynSolValue::Bytes(unhex(k)?);
        reqs.push(rpc.eth_call_req(DEPOSIT, &calldata("getStakerData(bytes)", &[kb.clone()]), None, None, None));
        reqs.push(rpc.eth_call_req(DEPOSIT, &calldata("getFutureStake(bytes)", &[kb]), None, None, None));
    }
    let res = rpc.batch(&reqs, 40).await?;
    let bal = hex_int(ok(&rpc.call("eth_getBalance", json!([DEPOSIT, rpc.snap_hex()])).await)?)?;
    let total = call_u(rpc, "getTotalStake()").await?;
    let future = call_u(rpc, "getFutureTotalStake()").await?;
    let wperiod = call_u(rpc, "withdrawalPeriod()").await?;

    let mut info: BTreeMap<String, Info> = BTreeMap::new();
    let mut controls = BTreeSet::new();
    for (i, k) in keys.iter().enumerate() {
        let sd = dec(&STAKER_T, ok(&res[2 * i])?)?;
        let fs = as_uint(&dec(&["uint256"], ok(&res[2 * i + 1])?)?[0])?;
        let st = as_seq(&sd[2])?;
        let mut w = vec![];
        for x in as_seq(&st[3])? {
            let p = as_seq(x)?;
            w.push((as_uint(&p[0])?, as_uint(&p[1])?));
        }
        let control = as_addr(&st[0])?;
        controls.insert(control.clone());
        info.insert(k.clone(), Info { current: as_uint(&sd[1])?, future: fs, control, reward: as_addr(&st[1])?, withdrawals: w });
    }
    let ctl: Vec<String> = controls.into_iter().collect();
    let mut vr = vec![];
    for a in &ctl {
        vr.push(rpc.eth_call_req(a, &calldata("decodedVersion()", &[]), None, None, None));
    }
    for a in &ctl {
        vr.push(("eth_getCode".to_string(), json!([a, rpc.snap_hex()])));
    }
    let vr = rpc.batch(&vr, 50).await?;
    let mut is_pool = BTreeMap::new();
    let mut has_code = BTreeMap::new();
    for (i, a) in ctl.iter().enumerate() {
        let code = ok(&vr[ctl.len() + i]).with_context(|| format!("eth_getCode({a})"))?;
        let code = code.as_str().context("eth_getCode did not return a hex string")?;
        ensure!(code.starts_with("0x"), "invalid code for {a}: {code}");
        let pool = match &vr[i] {
            Ok(v) if v == "0x" => false,
            Ok(v) => {
                dec(&["uint24", "uint24", "uint24"], v).with_context(|| format!("decodedVersion({a})"))?;
                true
            }
            Err(e) if e.is_revert() => false,
            Err(e) => return Err(anyhow::anyhow!("decodedVersion({a}): {e}")),
        };
        is_pool.insert(a.clone(), pool);
        has_code.insert(a.clone(), code != "0x");
    }
    let pools: Vec<&String> = ctl.iter().filter(|a| is_pool[*a]).collect();
    std::fs::write(out.join("pools.txt"), pools.iter().map(|s| s.as_str()).collect::<Vec<_>>().join("\n") + "\n")?;

    let zero = BigInt::from(0);
    let sum = |it: &mut dyn Iterator<Item = BigInt>| it.fold(zero.clone(), |a, b| a + b);
    let sum_future = sum(&mut info.values().map(|v| v.future.clone()));
    let sum_w = sum(&mut info.values().flat_map(|v| v.withdrawals.iter().map(|w| w.1.clone())));
    let sum_w_ready = sum(&mut info.values().flat_map(|v| v.withdrawals.iter().filter(|w| &w.0 + &wperiod <= snap).map(|w| w.1.clone())));
    let pool_future = sum(&mut info.values().filter(|v| is_pool[&v.control]).map(|v| v.future.clone()));
    let pool_w = sum(&mut info.values().filter(|v| is_pool[&v.control]).flat_map(|v| v.withdrawals.iter().map(|w| w.1.clone())));
    let mut f = std::io::BufWriter::new(std::fs::File::create(out.join("direct_stake.tsv"))?);
    writeln!(f, "control_address\tbls_key\tstake\tunbonding\tcontrol_has_code")?;
    for (k, v) in &info {
        if is_pool[&v.control] {
            continue;
        }
        let w = v.withdrawals.iter().fold(zero.clone(), |a, x| a + &x.1);
        if v.future != zero || w != zero {
            let hc = if has_code[&v.control] { "True" } else { "False" };
            writeln!(f, "{}\t{k}\t{}\t{w}\t{hc}", v.control, v.future)?;
        }
    }
    f.flush()?;
    let gap = &bal - &sum_future - &sum_w;
    ensure!(sum_future == future, "discovered future stake {sum_future} differs from getFutureTotalStake {future}");
    ensure!(gap == zero, "deposit has {gap} wei of unexplained balance");
    let only_in_logs = from_logs.difference(&committee).count();
    let mut npc = J::obj();
    for a in ctl.iter().filter(|a| !is_pool[*a]) {
        npc.push(a, J::obj().kv("has_code", J::Bool(has_code[a])).build());
    }
    let mut ks = J::obj();
    for (k, v) in &info {
        let w = v.withdrawals.iter().map(|(a, b)| J::Arr(vec![J::Int(a.clone()), J::str(b.to_string())])).collect();
        ks.push(
            k,
            J::obj()
                .kv("current", J::str(v.current.to_string()))
                .kv("future", J::str(v.future.to_string()))
                .kv("control", J::str(&v.control))
                .kv("reward", J::str(&v.reward))
                .kv("withdrawals", J::Arr(w))
                .build(),
        );
    }
    let s = J::obj()
        .kv("keys_committee", J::int(n_committee as u64))
        .kv("keys_from_StakerAdded", J::int(from_logs.len() as u64))
        .kv("keys_total", J::int(keys.len() as u64))
        .kv("keys_only_in_logs", J::int(only_in_logs as u64))
        .kv("balance", J::Int(bal.clone()))
        .kv("getTotalStake", J::Int(total.clone()))
        .kv("getFutureTotalStake", J::Int(future.clone()))
        .kv("sum_future_stake_all_keys", J::Int(sum_future.clone()))
        .kv("sum_withdrawals_queued", J::Int(sum_w.clone()))
        .kv("of_which_ready", J::Int(sum_w_ready.clone()))
        .kv("pool_keys_future_stake", J::Int(pool_future))
        .kv("pool_keys_withdrawals", J::Int(pool_w))
        .kv("unexplained_balance_minus_future_minus_withdrawals", J::Int(gap.clone()))
        .kv("withdrawal_period", J::Int(wperiod))
        .kv("pools", J::Arr(pools.iter().map(|p| J::str(p.as_str())).collect()))
        .kv("non_pool_controls", npc.build())
        .kv("keys", ks.build())
        .build();
    std::fs::write(out.join("deposit_summary.json"), s.dump_indent())?;
    let z = |x: &BigInt| format!("{:>16}", commas(x.div_floor(&BigInt::from(10u64.pow(18)))));
    println!("keys: committee {n_committee}, StakerAdded {}, union {}; pools {}", from_logs.len(), keys.len(), pools.len());
    println!("balance                {}\ngetTotalStake          {}\ngetFutureTotalStake    {}", z(&bal), z(&total), z(&future));
    println!("sum futureStake(keys)  {}\nsum withdrawals        {} (ready {})", z(&sum_future), z(&sum_w), z(&sum_w_ready));
    println!("unexplained            {gap} wei");
    Ok(())
}
