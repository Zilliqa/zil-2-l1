//! Staking claims vs ZIL actually held, per pool and in total.
//! Pool assets = pool balance + Σ futureStake(pool's keys) + Σ queued deposit withdrawals(pool's keys)
//! Pool claims = Σ delegator (stake + unbonding + rewards + lst_value) + unpaid commission
//! Out: reconciliation.json
use crate::fmtjson::{J, commas_f, to_f64};
use anyhow::{Context, Result, ensure};
use num_bigint::BigInt;
use num_integer::Integer;
use num_traits::Signed;
use serde_json::Value;
use std::collections::HashMap;
use std::path::Path;

fn big(v: &Value) -> Result<BigInt> {
    match v {
        Value::String(s) => Ok(s.parse()?),
        Value::Number(n) => Ok(n.to_string().parse()?),
        o => anyhow::bail!("not an integer: {o}"),
    }
}

fn tsv_rows(p: &Path) -> Result<Vec<Vec<String>>> {
    Ok(std::fs::read_to_string(p)?.lines().skip(1).map(|l| l.split('\t').map(str::to_string).collect()).collect())
}

pub fn run(out: &Path) -> Result<()> {
    // arbitrary_precision is not enabled: large numbers in deposit_summary.json are parsed via our own reader
    let dep = crate::bigjson::parse(&std::fs::read_to_string(out.join("deposit_summary.json"))?)?;
    let ps = crate::bigjson::parse(&std::fs::read_to_string(out.join("pool_summary.json"))?)?;
    let keys = dep["keys"].as_object().context("keys")?;
    let pools = ps["pools"].as_object().context("pools")?;
    let mut key_assets: HashMap<String, BigInt> = HashMap::new();
    let wsum = |v: &Value| -> Result<BigInt> {
        let mut s = BigInt::from(0);
        for w in v["withdrawals"].as_array().context("withdrawals")? {
            s += big(&w[1])?;
        }
        Ok(s)
    };
    for v in keys.values() {
        let ctl = v["control"].as_str().context("control")?.to_string();
        *key_assets.entry(ctl).or_default() += big(&v["future"])? + wsum(v)?;
    }
    let mut claims: HashMap<String, BigInt> = HashMap::new();
    for r in tsv_rows(&out.join("pool_positions.tsv"))? {
        let s: BigInt = r[2..7].iter().map(|x| x.parse::<BigInt>()).sum::<Result<BigInt, _>>()?;
        *claims.entry(r[1].clone()).or_default() += s;
    }
    let z = |x: &BigInt| format!("{:>18}", commas_f(to_f64(x) / 1e18, 6));
    println!("{:<44}{:>5}{:>20}{:>20}{:>20}{:>10}", "pool", "kind", "assets ZIL", "claims ZIL", "assets-claims ZIL", "roundErr");
    let zero = BigInt::from(0);
    let (mut t_assets, mut t_claims, mut t_bal) = (zero.clone(), zero.clone(), zero.clone());
    let mut rows = vec![];
    let mut rounding_limit = zero.clone();
    let mut errors = Vec::new();
    let mut check = |label: &str, diff: &BigInt, limit: &BigInt| {
        if diff < &zero || diff > limit {
            errors.push(format!("{label}: difference {diff} wei exceeds allowed range 0..={limit}"));
        }
    };
    let precision = BigInt::from(10u64.pow(18));
    for (pool, p) in pools {
        let bal = big(&p["balance"])?;
        let ka = key_assets.get(pool).cloned().unwrap_or_default();
        let assets = &bal + &ka;
        let c = claims.get(pool).cloned().unwrap_or_default();
        let liquid = p["liquid"].as_bool().unwrap_or(false);
        let re = match p.get("totalRoundingErrors") {
            Some(v) => big(v)?.div_floor(&BigInt::from(10u64.pow(18))),
            None => zero.clone(),
        };
        let candidates = big(&p["candidates"])?;
        let limit = if liquid {
            check(&format!("{pool} LST supply"), &big(&p["lst_balance_vs_supply"])?, &zero);
            big(&p["lst_supply"])?.div_ceil(&precision) + candidates
        } else {
            check(&format!("{pool} delegated stake"), &big(&p["delegated_vs_total"])?, &zero);
            big(&p["totalRoundingErrors"])?.div_ceil(&precision) + (big(&p["history_len"])? + 1) * candidates
        };
        let diff = &assets - &c;
        check(pool, &if liquid { diff.clone() } else { diff.abs() }, &limit);
        rounding_limit += &limit;
        rows.push(
            J::obj()
                .kv("pool", J::str(pool.as_str()))
                .kv("liquid", J::Bool(liquid))
                .kv("balance", J::Int(bal.clone()))
                .kv("deposit_side", J::Int(ka))
                .kv("assets", J::Int(assets.clone()))
                .kv("claims", J::Int(c.clone()))
                .kv("diff", J::Int(&assets - &c))
                .kv("rounding_min_wei", J::Int(if liquid { zero.clone() } else { -&limit }))
                .kv("rounding_limit_wei", J::Int(limit))
                .build(),
        );
        println!("{pool:<44}{:>5}{}{}{}{re:>10}", if liquid { "LIQ" } else { "NON" }, z(&assets), z(&c), z(&(&assets - &c)));
        t_assets += &assets;
        t_claims += &c;
        t_bal += &bal;
    }
    let mut direct = zero.clone();
    for r in tsv_rows(&out.join("direct_stake.tsv"))? {
        direct += r[2].parse::<BigInt>()? + r[3].parse::<BigInt>()?;
    }
    let mut direct_keys = zero.clone();
    for v in keys.values() {
        if !pools.contains_key(v["control"].as_str().unwrap_or("")) {
            direct_keys += big(&v["future"])? + wsum(v)?;
        }
    }
    println!("{:<49}{}{}{}", "TOTAL pools", z(&t_assets), z(&t_claims), z(&(&t_assets - &t_claims)));
    println!("direct (non-pool) keys: deposit-side {} vs rows {}", z(&direct_keys), z(&direct));
    let pk: BigInt = pools.keys().map(|p| key_assets.get(p).cloned().unwrap_or_default()).sum();
    let dbal = big(&dep["balance"])?;
    println!("deposit balance {} = Σ pool-key assets + direct: {}", z(&dbal), z(&(&pk + &direct_keys)));
    check("deposit backing", &(&dbal - &pk - &direct_keys), &zero);
    check("direct stake rows", &(&direct_keys - &direct), &zero);
    check("future stake discovery", &(big(&dep["getFutureTotalStake"])? - big(&dep["sum_future_stake_all_keys"])?), &zero);
    let sa = &dbal + &t_bal;
    let sc = &t_claims + &direct;
    println!("STAKING  deposit+pool balances {}  claims {}  diff {}", z(&sa), z(&sc), z(&(&sa - &sc)));
    check("total staking", &(&sa - &sc), &rounding_limit);
    for pool in claims.keys().filter(|pool| !pools.contains_key(*pool)) {
        errors.push(format!("claims for unknown pool {pool}"));
    }
    let j = J::obj()
        .kv("pools", J::Arr(rows))
        .kv("staking_assets", J::Int(sa.clone()))
        .kv("staking_claims", J::Int(sc.clone()))
        .kv("staking_diff", J::Int(&sa - &sc))
        .kv("rounding_limit_wei", J::Int(rounding_limit))
        .kv("errors", J::Arr(errors.iter().map(J::str).collect()))
        .build();
    std::fs::write(out.join("reconciliation.json"), j.dump_indent())?;
    ensure!(errors.is_empty(), "reconciliation failed:\n{}", errors.join("\n"));
    Ok(())
}
