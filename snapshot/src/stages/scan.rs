//! Log scanner: all logs emitted by a set of addresses over a block range.
//! eth_getLogs on api.zilliqa.com is limited to 50-block windows, so JSON-RPC batches of
//! `windows_per_req` windows are sent, `workers` requests in flight. Resumable:
use crate::fmtjson::dumps_value;
use crate::rpc::{Rpc, ok};
use alloy::primitives::Address;
use alloy::rpc::types::Filter;
use anyhow::{Context, Result, ensure};
use futures::{StreamExt, stream};
use serde_json::{Value, json};
use std::io::Write;
use std::path::Path;
use std::sync::atomic::Ordering::Relaxed;
use std::time::{Duration, Instant};

pub fn read_addr_file(p: &Path) -> Result<Vec<String>> {
    Ok(std::fs::read_to_string(p)?
        .lines()
        .filter(|l| !l.trim().is_empty() && !l.starts_with('#'))
        .map(|l| l.split_whitespace().next().unwrap().to_lowercase())
        .collect())
}

pub struct ScanCfg {
    pub window: u64,
    pub windows_per_req: u64,
    pub workers: usize,
}

async fn fetch_span(rpc: &Rpc, addrs: &[Address], s: u64, e: u64, win: u64) -> Result<Vec<serde_json::Value>> {
    let reqs: Vec<(String, serde_json::Value)> = (s..=e)
        .step_by(win as usize)
        .map(|a| {
            let f = Filter::new().from_block(a).to_block(a.saturating_add(win - 1).min(e)).address(addrs.to_vec());
            ("eth_getLogs".to_string(), serde_json::json!([f]))
        })
        .collect();
    let mut res: Vec<Option<serde_json::Value>> = vec![None; reqs.len()];
    let mut pend: Vec<usize> = (0..reqs.len()).collect();
    let mut d = 2.0f64;
    while !pend.is_empty() {
        let sub: Vec<_> = pend.iter().map(|&i| reqs[i].clone()).collect();
        let got = rpc.batch_with(&sub, sub.len(), 1).await?;
        let mut nxt = vec![];
        for (i, r) in pend.iter().zip(got) {
            match r {
                Ok(v) => res[*i] = Some(v),
                Err(err) => {
                    if d >= 32.0 {
                        eprintln!("  getLogs {s}: {err}");
                    }
                    nxt.push(*i)
                }
            }
        }
        if !nxt.is_empty() {
            rpc.stats.retries.fetch_add(1, Relaxed);
            tokio::time::sleep(Duration::from_secs_f64(d)).await;
            d = (d * 2.0).min(60.0);
        }
        pend = nxt;
    }
    let mut logs = vec![];
    for r in res {
        match r.unwrap() {
            serde_json::Value::Array(a) => logs.extend(a),
            o => anyhow::bail!("unexpected eth_getLogs result {o}"),
        }
    }
    Ok(logs)
}

fn addresses(p: &Path) -> Result<Vec<Address>> {
    let mut addrs: Vec<Address> = read_addr_file(p)?.iter().map(|a| a.parse()).collect::<Result<_, _>>()?;
    addrs.sort_unstable();
    addrs.dedup();
    ensure!(!addrs.is_empty(), "empty log address set");
    Ok(addrs)
}

async fn anchor(rpc: &Rpc, block: u64) -> Result<(Value, String)> {
    let res = rpc.batch(&[
        ("eth_chainId".to_string(), json!([])),
        ("eth_getBlockByNumber".to_string(), json!([format!("{block:#x}"), false])),
    ], 2).await?;
    let chain = ok(&res[0])?.clone();
    let hash = ok(&res[1])?["hash"].as_str().context("scan anchor block has no hash")?.to_string();
    Ok((chain, hash))
}

fn save_cache(path: &Path, cache: &Value) -> Result<()> {
    let tmp = format!("{}.done.part", path.display());
    std::fs::write(&tmp, serde_json::to_vec(cache)?)?;
    std::fs::rename(tmp, format!("{}.done", path.display()))?;
    Ok(())
}

async fn load_cache(rpc: &Rpc, path: &Path, addrs: &[Address]) -> Result<(Value, Vec<(u64, u64)>, u64)> {
    let cache: Value = serde_json::from_str(&std::fs::read_to_string(format!("{}.done", path.display()))?)
        .context("scan cache has no coverage metadata; use a new log path")?;
    ensure!(cache["version"] == 1 && cache["addresses"] == json!(addrs), "scan cache inputs differ; use a new log path");
    let from = cache["from"].as_u64().context("cache from")?;
    let to = cache["to"].as_u64().context("cache to")?;
    let window = cache["window"].as_u64().context("cache window")?;
    let count = cache["windows_per_req"].as_u64().context("cache windows_per_req")?;
    let span = window.checked_mul(count).filter(|s| *s > 0).context("invalid cache scan span")?;
    let (chain, hash) = anchor(rpc, to).await?;
    ensure!(cache["chain_id"] == chain && cache["block_hash"] == hash, "scan cache chain or block hash differs");
    let mut ranges = Vec::new();
    let mut length = 0;
    for b in cache["batches"].as_array().context("cache batches")? {
        let s = b[0].as_u64().context("batch from")?;
        let e = b[1].as_u64().context("batch to")?;
        let end = b[2].as_u64().context("batch output length")?;
        ensure!(s >= from && s <= e && e <= to && e - s < span && (s - from) % span == 0 && end >= length, "invalid scan cache batch");
        ranges.push((s, e));
        length = end;
    }
    ensure!(std::fs::metadata(path)?.len() >= length, "cached log file is truncated");
    Ok((cache, ranges, length))
}

pub async fn validate(rpc: &Rpc, lo: u64, hi: u64, addr_file: &Path, paths: &[std::path::PathBuf]) -> Result<()> {
    ensure!(lo <= hi, "invalid scan range {lo}..={hi}");
    let addrs = addresses(addr_file)?;
    let mut ranges = Vec::new();
    for path in paths {
        let (_, done, length) = load_cache(rpc, path, &addrs).await?;
        ensure!(std::fs::metadata(path)?.len() == length, "cached logs contain an incomplete batch; resume the scan first");
        ranges.extend(done);
    }
    ranges.sort_unstable();
    let mut next = lo;
    for (s, e) in ranges {
        if e < next { continue; }
        ensure!(s <= next, "cached logs do not cover block {next}");
        if e >= hi { return Ok(()); }
        next = e + 1;
    }
    anyhow::bail!("cached logs do not cover blocks {next}..={hi}")
}

pub async fn run(rpc: &Rpc, lo: u64, hi: u64, addr_file: &Path, out_path: &Path, cfg: &ScanCfg) -> Result<()> {
    ensure!(lo <= hi, "invalid scan range {lo}..={hi}");
    let addrs = addresses(addr_file)?;
    let span = cfg.window.checked_mul(cfg.windows_per_req).filter(|s| *s > 0).context("invalid scan span")?;
    let step = usize::try_from(span).context("scan span exceeds usize")?;
    let (chain, hash) = anchor(rpc, hi).await?;
    let (mut cache, done, length) = if Path::new(&format!("{}.done", out_path.display())).exists() {
        let (mut cache, done, length) = load_cache(rpc, out_path, &addrs).await?;
        ensure!(cache["from"] == lo && cache["window"] == cfg.window && cache["windows_per_req"] == cfg.windows_per_req, "scan cache configuration differs; use a new log path");
        ensure!(cache["chain_id"] == chain, "scan cache chain differs");
        if hi > cache["to"].as_u64().context("cache to")? {
            cache["to"] = json!(hi);
            cache["block_hash"] = json!(hash);
        }
        (cache, done, length)
    } else {
        ensure!(!out_path.exists() || std::fs::metadata(out_path)?.len() == 0, "cached logs have no coverage metadata; use a new log path");
        (json!({"version": 1, "chain_id": chain, "block_hash": hash, "from": lo, "to": hi,
            "addresses": addrs, "window": cfg.window, "windows_per_req": cfg.windows_per_req, "batches": []}), Vec::new(), 0)
    };
    let todo: Vec<(u64, u64)> = (lo..=hi).step_by(step).map(|s| (s, s.saturating_add(span - 1).min(hi)))
        .filter(|(s, e)| !done.iter().any(|(a, b)| a <= s && b >= e)).collect();
    let total = todo.len();
    println!("{} addresses, {} batches of {span} blocks", addrs.len(), crate::fmtjson::commas(total));
    let mut out = std::fs::OpenOptions::new().create(true).append(true).open(out_path)?;
    out.set_len(length)?;
    save_cache(out_path, &cache)?;
    let t0 = Instant::now();
    let (mut cnt, mut nlogs) = (0usize, 0usize);
    let addrs = &addrs;
    let mut st = stream::iter(todo.into_iter().map(|(s, e)| async move {
        fetch_span(rpc, addrs, s, e, cfg.window).await.map(|l| (s, e, l))
    }))
    .buffer_unordered(cfg.workers.max(1));
    while let Some(r) = st.next().await {
        let (s, e, logs) = r?;
        let mut buf = String::new();
        for l in &logs {
            buf.push_str(&dumps_value(l));
            buf.push('\n');
        }
        nlogs += logs.len();
        out.write_all(buf.as_bytes())?;
        out.flush()?;
        cache["batches"].as_array_mut().context("cache batches")?.push(json!([s, e, out.metadata()?.len()]));
        save_cache(out_path, &cache)?;
        cnt += 1;
        if cnt % 100 == 0 {
            let el = t0.elapsed().as_secs_f64();
            println!(
                "{}/{} batches, {} logs, {el:.0}s, eta {:.0}s",
                crate::fmtjson::commas(cnt),
                crate::fmtjson::commas(total),
                crate::fmtjson::commas(nlogs),
                el / cnt as f64 * (total - cnt) as f64
            );
        }
    }
    println!(
        "done: {} logs in {:.0}s; rpc stats {}",
        crate::fmtjson::commas(nlogs),
        t0.elapsed().as_secs_f64(),
        rpc.stats_str()
    );
    Ok(())
}
