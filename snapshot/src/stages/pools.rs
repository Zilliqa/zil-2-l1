//! Delegation pools.
//!
//! Per-delegator amounts in every delegation pool (delegated_staking v1.1.1) at the snapshot.
//! Candidates = every address in Staked/Unstaked/Claimed/RewardPaid/NewAddressSet/OldAddressReplaced logs of
//! the pool, plus (non-liquid) every staker in getStakingHistory(), plus (liquid) every from/to of the LST's
//! Transfer logs, plus the commission receiver and owner.
//! Amounts are eth_call'd with `from` = delegator (the getters are msg.sender-scoped):
//!   both: getClaimable(), getPendingClaims(); non-liquid: getDelegatedAmount(), rewards();
//!   liquid: LST.balanceOf(d) * getPrice() / 1e18.
//! Unpaid commission = (getRewards() - getTaxedRewards()) * numerator / denominator -> getCommissionReceiver().
//! Frozen callers (nonce = u64::MAX: eth_call fails with "nonce overflow") get their withdrawal queue read
//! directly from storage.
//! Out: pool_and_lst_addrs.txt, creation_blocks.txt, pool_positions.tsv, pool_summary.json
use crate::abi::{addr_arg, as_addr, as_seq, as_uint, calldata, dec, topic};
use crate::logs::{self, topic_addr};
use crate::fmtjson::{J, commas_f, to_f64};
use crate::rpc::{Res, Rpc, RpcError, hex_int, ok};
use crate::stages::validators::FIRST_STATE;
use alloy::dyn_abi::DynSolValue;
use alloy::primitives::{U256, keccak256};
use anyhow::{Result, anyhow, bail};
use futures::{StreamExt, stream};
use num_bigint::BigInt;
use num_integer::Integer;
use serde_json::{Value, json};
use std::collections::{BTreeSet, HashMap, HashSet};
use std::io::Write;
use std::path::{Path, PathBuf};

const GAS: u64 = 2_000_000_000;
const ZERO_ADDR: &str = "0x0000000000000000000000000000000000000000";

fn read_list(p: &Path) -> Result<Vec<String>> {
    Ok(std::fs::read_to_string(p)?
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(|l| l.split_whitespace().next().unwrap().to_lowercase())
        .collect())
}

// ------------------------------------------------------------------ 05a

/// List pools and their LST tokens (getLST() reverts on non-liquid pools).
pub async fn pool_addrs(rpc: &Rpc, out: &Path) -> Result<()> {
    let pools = read_list(&out.join("pools.txt"))?;
    let reqs: Vec<_> = pools.iter().map(|p| rpc.eth_call_req(p, &calldata("getLST()", &[]), None, None, None)).collect();
    let res = rpc.batch(&reqs, 50).await?;
    let mut f = std::fs::File::create(out.join("pool_and_lst_addrs.txt"))?;
    for (p, r) in pools.iter().zip(&res) {
        let lst = match r {
            Ok(v) => Some(as_addr(&dec(&["address"], v)?[0])?),
            Err(e) if e.is_revert() => None,
            Err(e) => bail!("{p} getLST: {e}"),
        };
        writeln!(f, "{p}")?;
        if let Some(l) = &lst {
            writeln!(f, "{l}")?;
        }
        match lst {
            Some(l) => println!("{p} liquid LST {l}"),
            None => println!("{p} non-liquid"),
        }
    }
    Ok(())
}

// ------------------------------------------------------------------ 05b

/// Creation block of each contract via binary search on eth_getCode (state available from FIRST_STATE).
/// Writes creation_blocks.txt ("addr block") and returns the lowest block.
pub async fn creation_blocks(rpc: &Rpc, out: &Path) -> Result<u64> {
    let addrs = read_list(&out.join("pool_and_lst_addrs.txt"))?;
    let snap = rpc.block;
    let found: Vec<Result<(String, u64)>> = stream::iter(addrs.into_iter().map(|a| async move {
        let (mut lo, mut hi) = (FIRST_STATE, snap);
        while lo < hi {
            let m = (lo + hi) / 2;
            let c = rpc.call("eth_getCode", json!([a, format!("{m:#x}")])).await.map_err(|e| anyhow!("{e}"))?;
            if c != "0x" {
                hi = m;
            } else {
                lo = m + 1;
            }
        }
        Ok((a, lo))
    }))
    .buffered(rpc.concurrency)
    .collect()
    .await;
    let mut f = std::fs::File::create(out.join("creation_blocks.txt"))?;
    let mut min = u64::MAX;
    for r in found {
        let (a, b) = r?;
        println!("{a} {b}");
        writeln!(f, "{a} {b}")?;
        min = min.min(b);
    }
    Ok(min)
}

// ------------------------------------------------------------------ withdrawal queues read from storage

/// BaseDelegationStorage namespace (delegated_staking v1.1.1); field 3 = mapping(address => Fifo),
/// Fifo {first, last, mapping(uint256 => Item{blockNumber, amount})}. Item ready iff blockNumber <= the snapshot block.
const BASE: &str = "c8ff0e571ef581b660c1651f85bbac921a40f9489bd04631c07fa723c13c6000";

fn slot_hex(x: &U256) -> String {
    format!("{x:#x}")
}

pub async fn queue_claims(rpc: &Rpc, pool: &str, who: &str) -> Result<(BigInt, BigInt)> {
    let base = U256::from_str_radix(BASE, 16)?;
    let mut enc = DynSolValue::Tuple(vec![addr_arg(who)?, DynSolValue::Uint(base + U256::from(3), 256)]).abi_encode_params();
    let fifo = U256::from_be_bytes(keccak256(&enc).0);
    let sh = rpc.snap_hex();
    let get = |s: U256| ("eth_getStorageAt".to_string(), json!([pool, slot_hex(&s), sh]));
    let r = rpc.batch(&[get(fifo), get(fifo + U256::from(1))], 50).await?;
    let first = hex_int(ok(&r[0])?)?;
    let last = hex_int(ok(&r[1])?)?;
    let (first, last) = (u64::try_from(&first)?, u64::try_from(&last)?);
    let mut reqs = vec![];
    for i in first..last {
        enc = DynSolValue::Tuple(vec![DynSolValue::Uint(U256::from(i), 256), DynSolValue::Uint(fifo + U256::from(2), 256)])
            .abi_encode_params();
        let it = U256::from_be_bytes(keccak256(&enc).0);
        reqs.push(get(it));
        reqs.push(get(it + U256::from(1)));
    }
    let r = if reqs.is_empty() { vec![] } else { rpc.batch(&reqs, 50).await? };
    let snap = BigInt::from(rpc.block);
    let (mut claimable, mut pending) = (BigInt::from(0), BigInt::from(0));
    for j in (0..r.len()).step_by(2) {
        let (b, a) = (hex_int(ok(&r[j])?)?, hex_int(ok(&r[j + 1])?)?);
        if b <= snap {
            claimable += a;
        } else {
            pending += a;
        }
    }
    Ok((claimable, pending))
}

// ------------------------------------------------------------------ 05

#[derive(Clone)]
enum V {
    Int(BigInt),
    Addr(String),
    Err(RpcError),
}

fn c(rpc: &Rpc, to: &str, sig: &str, args: &[DynSolValue], from: Option<&str>) -> (String, Value) {
    rpc.eth_call_req(to, &calldata(sig, args), from, None, Some(GAS))
}

async fn one(rpc: &Rpc, to: &str, sig: &str, rtypes: &[&str], from: Option<&str>) -> Result<std::result::Result<Vec<DynSolValue>, RpcError>> {
    let r = rpc.batch(&[c(rpc, to, sig, &[], from)], 50).await?.pop().unwrap();
    match r {
        Err(e) => Ok(Err(e)),
        Ok(v) => Ok(Ok(dec(rtypes, &v)?)),
    }
}

fn need<T>(r: std::result::Result<T, RpcError>, what: &str) -> Result<T> {
    r.map_err(|e| anyhow!("{what}: {e}"))
}

/// Text form of the getAdditionalSteps() result (`(a, b, ...)`), or the error text.
fn steps_repr(r: &std::result::Result<Vec<DynSolValue>, RpcError>) -> Result<String> {
    Ok(match r {
        Err(e) => e.to_string(),
        Ok(v) if v.len() == 1 => format!("({},)", as_uint(&v[0])?),
        Ok(v) => format!("({})", v.iter().map(|x| as_uint(x).map(|i| i.to_string())).collect::<Result<Vec<_>>>()?.join(", ")),
    })
}

struct Row {
    d: String,
    pool: String,
    stake: BigInt,
    unbonding: BigInt,
    rewards: BigInt,
    comm: BigInt,
    lstv: BigInt,
    claimable: BigInt,
    pending: BigInt,
}

struct PoolOut {
    summary: J,
    rows: Vec<Row>,
    problems: Vec<String>,
    frozen: Vec<(String, String)>,
    line: String,
}

type LogIdx = HashMap<String, Vec<crate::logs::L>>;

/// JSON value for the summary: ints with |v| > 2**53 as strings, errors as their text.
fn sj(v: &V) -> J {
    match v {
        V::Int(i) => {
            if i.magnitude() > &num_bigint::BigUint::from(1u64 << 53) {
                J::str(i.to_string())
            } else {
                J::Int(i.clone())
            }
        }
        V::Addr(a) => J::str(a.as_str()),
        V::Err(e) => J::str(e.to_string()),
    }
}
fn bi(i: &BigInt) -> J {
    sj(&V::Int(i.clone()))
}

async fn one_pool(rpc: &Rpc, pool: &str, logs: &LogIdx) -> Result<PoolOut> {
    let t = |s: &str| topic(s);
    let (staked, unstaked, claimed, rewardpaid) =
        (t("Staked(address,uint256,bytes)"), t("Unstaked(address,uint256,bytes)"), t("Claimed(address,uint256,bytes)"), t("RewardPaid(address,uint256)"));
    let (newset, replaced, transfer) = (t("NewAddressSet(address,address)"), t("OldAddressReplaced(address,address)"), t("Transfer(address,address,uint256)"));
    let mut problems = vec![];
    let mut frozen = vec![];
    let mut s = J::obj();
    let balance = hex_int(ok(&rpc.call("eth_getBalance", json!([pool, rpc.snap_hex()])).await)?)?;
    s.push("balance", bi(&balance));
    let ver = need(one(rpc, pool, "decodedVersion()", &["uint24", "uint24", "uint24"], None).await?, "decodedVersion")?;
    s.push("version", J::Arr(ver.iter().map(|x| as_uint(x).map(J::Int)).collect::<Result<_>>()?));
    let lst = one(rpc, pool, "getLST()", &["address"], None).await?;
    let liquid = lst.is_ok();
    let lst = match &lst {
        Ok(v) => Some(as_addr(&v[0])?),
        Err(e) if e.is_revert() => None,
        Err(e) => bail!("{pool} getLST: {e}"),
    };
    s.push("liquid", J::Bool(liquid));
    s.push("lst", lst.as_ref().map(|a| J::str(a.as_str())).unwrap_or(J::Null));
    let mut vals: HashMap<&str, V> = HashMap::new();
    for (name, sig, rt) in [
        ("stake", "getStake()", "uint256"),
        ("rewards", "getRewards()", "uint256"),
        ("nonRewards", "getNonRewards()", "uint256"),
        ("taxedRewards", "getTaxedRewards()", if liquid { "uint256" } else { "int256" }),
        ("receiver", "getCommissionReceiver()", "address"),
        ("owner", "owner()", "address"),
        ("pendingWithdrawals", "totalPendingWithdrawals()", "uint256"),
    ] {
        let v = match one(rpc, pool, sig, &[rt], None).await? {
            Err(e) => V::Err(e),
            Ok(r) if rt == "address" => V::Addr(as_addr(&r[0])?),
            Ok(r) => V::Int(as_uint(&r[0])?),
        };
        s.push(name, sj(&v));
        vals.insert(name, v);
    }
    let int = |n: &str| match &vals[n] {
        V::Int(i) => Ok(i.clone()),
        o => Err(anyhow!("{pool} {n}: {}", match o { V::Err(e) => e.to_string(), _ => "not int".into() })),
    };
    let addr = |n: &str| match &vals[n] {
        V::Addr(a) => Ok(a.clone()),
        _ => Err(anyhow!("{pool} {n} failed")),
    };
    let cm = need(one(rpc, pool, "getCommission()", &["uint256", "uint256"], None).await?, "getCommission")?;
    let (num, den) = (as_uint(&cm[0])?, as_uint(&cm[1])?);
    s.push("commission_rate", J::Arr(vec![J::Int(num.clone()), J::Int(den.clone())]));
    let unpaid = ((int("rewards")? - int("taxedRewards")?) * &num).div_floor(&den); // floor division
    s.push("unpaid_commission", bi(&unpaid));
    let (mut price, mut lst_supply, mut delegated_total) = (BigInt::from(0), BigInt::from(0), BigInt::from(0));
    let u1 = |r: Vec<DynSolValue>| as_uint(&r[0]);
    if liquid {
        price = u1(need(one(rpc, pool, "getPrice()", &["uint256"], None).await?, "getPrice")?)?;
        s.push("price", bi(&price));
        lst_supply = u1(need(one(rpc, lst.as_ref().unwrap(), "totalSupply()", &["uint256"], None).await?, "totalSupply")?)?;
        s.push("lst_supply", bi(&lst_supply));
    } else {
        let tre = u1(need(one(rpc, pool, "totalRoundingErrors()", &["uint256"], None).await?, "totalRoundingErrors")?)?;
        s.push("totalRoundingErrors", bi(&tre));
        delegated_total = u1(need(one(rpc, pool, "getDelegatedTotal()", &["uint256"], None).await?, "getDelegatedTotal")?)?;
        s.push("delegatedTotal", bi(&delegated_total));
        let htr = u1(need(one(rpc, pool, "getHistoricalTaxedRewards()", &["int256"], None).await?, "getHistoricalTaxedRewards")?)?;
        s.push("historicalTaxedRewards", bi(&htr));
    }

    // ---- candidate delegators
    let receiver = addr("receiver")?;
    let mut cand: BTreeSet<String> = BTreeSet::new();
    cand.insert(receiver.clone());
    cand.insert(addr("owner")?);
    let empty = vec![];
    for l in logs.get(pool).unwrap_or(&empty) {
        let Some(t0) = l.topics.first() else { continue };
        if [&staked, &unstaked, &claimed, &rewardpaid].contains(&t0) {
            cand.insert(topic_addr(&l.topics[1]));
        } else if t0 == &newset || t0 == &replaced {
            cand.insert(topic_addr(&l.topics[1]));
            cand.insert(topic_addr(&l.topics[2]));
        }
    }
    if liquid {
        let lst = lst.as_ref().unwrap();
        for l in logs.get(lst).unwrap_or(&empty) {
            if l.topics.first() == Some(&transfer) {
                cand.insert(topic_addr(&l.topics[1]));
                cand.insert(topic_addr(&l.topics[2]));
            }
        }
    } else {
        match one(rpc, pool, "getStakingHistory()", &["(address,uint256,uint256,uint256)[]"], None).await? {
            Err(e) => bail!("{pool} getStakingHistory: {e}"),
            Ok(h) => {
                let h = as_seq(&h[0])?;
                s.push("history_len", J::int(h.len() as u64));
                for x in h {
                    cand.insert(as_addr(&as_seq(x)?[0])?);
                }
            }
        }
    }
    cand.remove(ZERO_ADDR);
    let cand: Vec<String> = cand.into_iter().collect();
    s.push("candidates", J::int(cand.len() as u64));

    // ---- per-delegator calls
    let mut reqs = vec![];
    for d in &cand {
        reqs.push(c(rpc, pool, "getClaimable()", &[], Some(d)));
        reqs.push(c(rpc, pool, "getPendingClaims()", &[], Some(d)));
        if liquid {
            reqs.push(c(rpc, lst.as_ref().unwrap(), "balanceOf(address)", &[addr_arg(d)?], None));
        } else {
            reqs.push(c(rpc, pool, "getDelegatedAmount()", &[], Some(d)));
            reqs.push(c(rpc, pool, "rewards()", &[], Some(d)));
        }
    }
    let res: Vec<Res> = rpc.batch(&reqs, 60).await?;
    let k = if liquid { 3 } else { 4 };
    let z = BigInt::from(0);
    let (mut t_stake, mut t_claim, mut t_pend, mut t_rew, mut t_lstv, mut t_lstb) = (z.clone(), z.clone(), z.clone(), z.clone(), z.clone(), z.clone());
    let mut rows = vec![];
    let e18 = BigInt::from(10u64.pow(18));
    for (i, d) in cand.iter().enumerate() {
        let r = &res[i * k..(i + 1) * k];
        let errs: Vec<&RpcError> = r.iter().filter_map(|x| x.as_ref().err()).collect();
        let mut storage = None;
        if let Some(e0) = errs.first() {
            if liquid && errs.iter().all(|e| e.to_string().contains("nonce overflow")) && r[2].is_ok() {
                let sc = queue_claims(rpc, pool, d).await?;
                problems.push(format!("{pool} {d}: {e0} -> withdrawal queue read from storage ({}, {})", sc.0, sc.1));
                frozen.push((pool.to_string(), d.clone()));
                storage = Some(sc);
            } else {
                if !liquid && r[3].is_err() && r[2].is_ok() {
                    let steps = one(rpc, pool, "getAdditionalSteps()", &["uint64"], Some(d)).await?;
                    bail!("{pool} {d}: {e0}; getAdditionalSteps={}", steps_repr(&steps)?);
                }
                bail!("{pool} {d}: {e0}; position could not be read");
            }
        }
        let (claimable, pending) = match storage {
            Some(sc) => sc,
            None => {
                let cl = as_uint(&dec(&["uint256"], ok(&r[0])?)?[0])?;
                let mut p = z.clone();
                for x in as_seq(&dec(&["uint256[2][]"], ok(&r[1])?)?[0])? {
                    p += as_uint(&as_seq(x)?[1])?;
                }
                (cl, p)
            }
        };
        let (stake, rew, lstv);
        if liquid {
            let bal = as_uint(&dec(&["uint256"], ok(&r[2])?)?[0])?;
            stake = z.clone();
            rew = z.clone();
            lstv = (&bal * &price).div_floor(&e18);
            t_lstb += &bal;
        } else {
            stake = as_uint(&dec(&["uint256"], ok(&r[2])?)?[0])?;
            rew = as_uint(&dec(&["uint256"], ok(&r[3])?)?[0])?;
            lstv = z.clone();
        }
        let comm = if *d == receiver { unpaid.clone() } else { z.clone() };
        t_stake += &stake;
        t_claim += &claimable;
        t_pend += &pending;
        t_rew += &rew;
        t_lstv += &lstv;
        if stake != z || claimable != z || pending != z || rew != z || lstv != z || comm != z {
            rows.push(Row {
                d: d.clone(),
                pool: pool.to_string(),
                stake,
                unbonding: &claimable + &pending,
                rewards: rew,
                comm,
                lstv,
                claimable,
                pending,
            });
        }
    }
    if !cand.contains(&receiver) {
        rows.push(Row {
            d: receiver.clone(),
            pool: pool.to_string(),
            stake: z.clone(),
            unbonding: z.clone(),
            rewards: z.clone(),
            comm: unpaid.clone(),
            lstv: z.clone(),
            claimable: z.clone(),
            pending: z.clone(),
        });
    }
    s.push(
        "sum",
        J::obj()
            .kv("stake", J::Int(t_stake.clone()))
            .kv("claimable", J::Int(t_claim.clone()))
            .kv("pending", J::Int(t_pend.clone()))
            .kv("rewards", J::Int(t_rew.clone()))
            .kv("lst_value", J::Int(t_lstv.clone()))
            .kv("lst_balance", J::Int(t_lstb.clone()))
            .build(),
    );
    if liquid {
        s.push("lst_balance_vs_supply", bi(&(&lst_supply - &t_lstb)));
    } else {
        s.push("delegated_vs_total", bi(&(&delegated_total - &t_stake)));
    }
    let zf = |x: &BigInt| commas_f(to_f64(x) / 1e18, 0);
    let line = format!(
        "{pool} {} cand={} bal={} stake={} lst={} rew={} unbond={} comm={}",
        if liquid { "LIQ" } else { "NON" },
        cand.len(),
        zf(&balance),
        zf(&t_stake),
        zf(&t_lstv),
        zf(&t_rew),
        zf(&(&t_claim + &t_pend)),
        zf(&unpaid)
    );
    Ok(PoolOut { summary: s.build(), rows, problems, frozen, line })
}

pub async fn run(rpc: &Rpc, out: &Path, log_files: &[PathBuf]) -> Result<()> {
    // logs by emitting address, deduplicated by (tx hash, topic0, data, topics[1:])
    let mut idx: LogIdx = HashMap::new();
    let mut seen: HashSet<(String, String, Vec<String>, String)> = HashSet::new();
    for f in log_files {
        logs::read(f, rpc.block, |l| {
            if l.topics.is_empty() {
                return;
            }
            if seen.insert((l.address.clone(), l.tx.clone(), l.topics.clone(), l.data.clone())) {
                idx.entry(l.address.clone()).or_default().push(l);
            }
        })?;
    }
    let pools = read_list(&out.join("pools.txt"))?;
    let idx = &idx;
    let outs: Vec<Result<PoolOut>> =
        stream::iter(pools.iter().map(|p| one_pool(rpc, p, idx))).buffered(rpc.concurrency).collect().await;
    let mut summary = J::obj();
    let (mut problems, mut frozen) = (vec![], vec![]);
    let mut f = std::io::BufWriter::new(std::fs::File::create(out.join("pool_positions.tsv"))?);
    writeln!(f, "address\tpool\tstake\tunbonding\trewards\tcommission\tlst_value\tclaimable\tpending")?;
    for (p, o) in pools.iter().zip(outs) {
        let o = o?;
        println!("{}", o.line);
        summary.push(p, o.summary);
        problems.extend(o.problems);
        frozen.extend(o.frozen);
        for r in o.rows {
            writeln!(
                f,
                "{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}",
                r.d, r.pool, r.stake, r.unbonding, r.rewards, r.comm, r.lstv, r.claimable, r.pending
            )?;
        }
    }
    f.flush()?;
    let n_problems = problems.len();
    let js = J::obj()
        .kv("pools", summary.build())
        .kv("problems", J::Arr(problems.into_iter().map(J::Str).collect()))
        .kv("frozen_callers", J::Arr(frozen.into_iter().map(|(a, b)| J::Arr(vec![J::Str(a), J::Str(b)])).collect()))
        .kv("rpc", rpc.stats_json())
        .build();
    std::fs::write(out.join("pool_summary.json"), js.dump_indent())?;
    println!("{n_problems} problems; rpc {}", rpc.stats_str());
    Ok(())
}
