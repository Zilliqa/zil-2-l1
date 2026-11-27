//! JSON-RPC client for ZQ2 with batching, retry and back-off.
//!
//! * HTTP 429 / 5xx (the public API answers 503 when overloaded), transport errors and unparsable bodies
//!   are retried forever with exponential back-off (1 s doubling to 60 s, plus up to 1 s of jitter).
//! * Single calls and batch entries failing with a transient error (message contains RATE_LIMIT, TIMEOUT or
//!   TOO MANY) are re-sent with back-off (2 s doubling to 60 s); other errors are returned (per entry) as [`RpcError`].
//! * Chunks of a batch are sent with up to `concurrency` HTTP requests in flight.
use crate::fmtjson::repr_value;
use anyhow::{Result, bail};
use futures::{StreamExt, stream};
use serde_json::{Value, json};
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::time::Duration;

pub const DEPOSIT: &str = "0x00000000005a494c4445504f53495450524f5859";
pub const ESCROW: &str = "0x00000000005a494c31455343524f5750524f5859";

#[derive(Clone, Debug)]
pub struct RpcError(pub Value);

impl RpcError {
    pub fn is_revert(&self) -> bool {
        self.0.get("code").and_then(Value::as_i64) == Some(3)
            || self.0.get("message").and_then(Value::as_str).is_some_and(|m| m.to_ascii_lowercase().contains("execution reverted"))
    }
}

impl std::fmt::Display for RpcError {
    /// The error object as text, e.g. `{'code': -32000, 'message': '...'}`.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&repr_value(&self.0))
    }
}
impl std::error::Error for RpcError {}

pub type Res = std::result::Result<Value, RpcError>;

#[derive(Default)]
pub struct Stats {
    pub requests: AtomicU64,
    pub calls: AtomicU64,
    pub retries: AtomicU64,
}

pub struct Rpc {
    pub url: String,
    pub block: u64,
    pub concurrency: usize,
    client: reqwest::Client,
    local: Option<std::sync::Arc<crate::local::Local>>,
    pub stats: Stats,
}

fn transient(err: &Value) -> bool {
    let m = err.get("message").map(|m| match m {
        Value::String(s) => s.to_uppercase(),
        o => o.to_string().to_uppercase(),
    });
    let m = m.unwrap_or_default();
    m.contains("RATE_LIMIT") || m.contains("TIMEOUT") || m.contains("TOO MANY")
}

async fn sleep_s(s: f64) {
    tokio::time::sleep(Duration::from_secs_f64(s)).await
}

fn jitter() -> f64 {
    rand::random::<f64>()
}

impl Rpc {
    pub fn new(url: &str, block: u64, concurrency: usize) -> Result<Self> {
        let client = reqwest::Client::builder().timeout(Duration::from_secs(180)).pool_max_idle_per_host(64).build()?;
        Ok(Self { url: url.to_string(), block, concurrency: concurrency.max(1), client, local: None, stats: Stats::default() })
    }

    /// Answers from a checkpoint and a zq2 database instead of an endpoint.
    pub fn local(local: std::sync::Arc<crate::local::Local>, block: u64, concurrency: usize) -> Result<Self> {
        Ok(Self { local: Some(local), ..Self::new("local", block, concurrency)? })
    }

    pub fn snap_hex(&self) -> String {
        format!("{:#x}", self.block)
    }

    pub fn stats_str(&self) -> String {
        format!(
            "{{'requests': {}, 'calls': {}, 'retries': {}}}",
            self.stats.requests.load(Relaxed),
            self.stats.calls.load(Relaxed),
            self.stats.retries.load(Relaxed)
        )
    }

    pub fn stats_json(&self) -> crate::fmtjson::J {
        use crate::fmtjson::J;
        J::obj()
            .kv("requests", J::int(self.stats.requests.load(Relaxed)))
            .kv("calls", J::int(self.stats.calls.load(Relaxed)))
            .kv("retries", J::int(self.stats.retries.load(Relaxed)))
            .build()
    }

    /// POST a JSON body until the server answers with a parsable non-429/5xx response.
    async fn post(&self, body: &Value) -> Value {
        if let Some(l) = &self.local {
            self.stats.requests.fetch_add(1, Relaxed);
            return l.handle(body);
        }
        let mut d = 1.0f64;
        loop {
            self.stats.requests.fetch_add(1, Relaxed);
            let r: std::result::Result<Value, String> = async {
                let r = self.client.post(&self.url).json(body).send().await.map_err(|e| e.to_string())?;
                let st = r.status().as_u16();
                if st == 429 || st >= 500 {
                    return Err(format!("HTTP {st}"));
                }
                let b = r.bytes().await.map_err(|e| e.to_string())?;
                serde_json::from_slice::<Value>(&b).map_err(|e| format!("bad JSON ({e})"))
            }
            .await;
            match r {
                Ok(v) => return v,
                Err(e) => {
                    self.stats.retries.fetch_add(1, Relaxed);
                    let e: String = e.chars().take(80).collect();
                    eprintln!("  rpc retry ({e}), sleep {d:.0}s");
                    sleep_s(d + jitter()).await;
                    d = (d * 2.0).min(60.0);
                }
            }
        }
    }

    /// Single (non-batched) call.
    pub async fn call(&self, method: &str, params: Value) -> Res {
        let body = json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params});
        let mut d = 2.0f64;
        loop {
            self.stats.calls.fetch_add(1, Relaxed);
            let mut res = self.post(&body).await;
            match res.get("error") {
                Some(e) if transient(e) => {
                    self.stats.retries.fetch_add(1, Relaxed);
                    sleep_s(d + jitter()).await;
                    d = (d * 2.0).min(60.0);
                }
                Some(e) => return Err(RpcError(e.clone())),
                None => return Ok(res.get_mut("result").map(Value::take).unwrap_or(Value::Null)),
            }
        }
    }

    /// One batched chunk with per-entry transient-error retry. `ids` are positions in `reqs`.
    async fn batch_chunk(&self, reqs: &[(String, Value)], ids: Vec<usize>) -> Result<Vec<(usize, Res)>> {
        let mut out = Vec::with_capacity(ids.len());
        let mut pend = ids;
        let mut d = 2.0f64;
        while !pend.is_empty() {
            let body: Vec<Value> = pend
                .iter()
                .map(|&j| json!({"jsonrpc": "2.0", "id": j, "method": reqs[j].0, "params": reqs[j].1}))
                .collect();
            self.stats.calls.fetch_add(pend.len() as u64, Relaxed);
            let res = self.post(&Value::Array(body)).await;
            let Value::Array(items) = res else {
                let err = res.get("error").cloned().unwrap_or(Value::Null);
                if transient(&err) {
                    sleep_s(d).await;
                    d = (d * 2.0).min(60.0);
                    continue;
                }
                bail!("batch error: {}", repr_value(&res));
            };
            let mut seen = std::collections::HashSet::new();
            let mut nxt = Vec::new();
            for mut x in items {
                let Some(id) = x.get("id").and_then(Value::as_u64).map(|i| i as usize) else { continue };
                if !pend.contains(&id) || !seen.insert(id) {
                    continue;
                }
                if let Some(e) = x.get("error") {
                    if transient(e) {
                        nxt.push(id);
                    } else {
                        out.push((id, Err(RpcError(e.clone()))));
                    }
                } else {
                    out.push((id, Ok(x.get_mut("result").map(Value::take).unwrap_or(Value::Null))));
                }
            }
            // entries missing from the response are re-sent as well
            nxt.extend(pend.iter().copied().filter(|j| !seen.contains(j)));
            if !nxt.is_empty() {
                self.stats.retries.fetch_add(1, Relaxed);
                sleep_s(d + jitter()).await;
                d = (d * 2.0).min(60.0);
            }
            nxt.sort_unstable();
            nxt.dedup();
            pend = nxt;
        }
        Ok(out)
    }

    /// Batched calls in chunks of `chunk`; results in request order, errors per entry.
    pub async fn batch(&self, reqs: &[(String, Value)], chunk: usize) -> Result<Vec<Res>> {
        self.batch_with(reqs, chunk, self.concurrency).await
    }

    pub async fn batch_with(&self, reqs: &[(String, Value)], chunk: usize, conc: usize) -> Result<Vec<Res>> {
        let chunk = chunk.max(1);
        let chunks: Vec<Vec<usize>> =
            (0..reqs.len()).step_by(chunk).map(|i| (i..(i + chunk).min(reqs.len())).collect()).collect();
        let mut out: Vec<Option<Res>> = vec![None; reqs.len()];
        let mut st = stream::iter(chunks.into_iter().map(|ids| self.batch_chunk(reqs, ids))).buffer_unordered(conc.max(1));
        while let Some(r) = st.next().await {
            for (i, v) in r? {
                out[i] = Some(v);
            }
        }
        Ok(out.into_iter().map(|x| x.expect("every entry answered")).collect())
    }

    // ------------------------------------------------------------------ request helpers

    /// `("eth_call", [{to, data, from?, gas?}, block])` as in rpc.eth_call_req.
    pub fn eth_call_req(&self, to: &str, data: &str, from: Option<&str>, block: Option<u64>, gas: Option<u64>) -> (String, Value) {
        let mut tx = serde_json::Map::new();
        tx.insert("to".into(), json!(to));
        tx.insert("data".into(), json!(data));
        if let Some(f) = from {
            tx.insert("from".into(), json!(f));
        }
        if let Some(g) = gas {
            tx.insert("gas".into(), json!(format!("{g:#x}")));
        }
        let b = format!("{:#x}", block.unwrap_or(self.block));
        ("eth_call".into(), json!([Value::Object(tx), b]))
    }
}

/// Parse a hex quantity / word result (`int(x, 16)`).
pub fn hex_int(v: &Value) -> Result<num_bigint::BigInt> {
    let s = v.as_str().ok_or_else(|| anyhow::anyhow!("not a hex string: {v}"))?;
    let h = s.strip_prefix("0x").unwrap_or(s);
    if h.is_empty() {
        bail!("empty hex value");
    }
    num_bigint::BigInt::parse_bytes(h.as_bytes(), 16).ok_or_else(|| anyhow::anyhow!("bad hex {s}"))
}

pub fn ok(r: &Res) -> Result<&Value> {
    r.as_ref().map_err(|e| anyhow::anyhow!("rpc error {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Read, Write};

    /// A JSON-RPC server that answers its first `limited` requests with the public API's rate-limit error.
    fn server(limited: usize) -> String {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", l.local_addr().unwrap());
        std::thread::spawn(move || {
            for (i, s) in l.incoming().enumerate() {
                let mut s = s.unwrap();
                let mut r = BufReader::new(s.try_clone().unwrap());
                let mut len = 0;
                loop {
                    let mut h = String::new();
                    r.read_line(&mut h).unwrap();
                    if h == "\r\n" {
                        break;
                    }
                    if let Some(v) = h.to_ascii_lowercase().strip_prefix("content-length:") {
                        len = v.trim().parse().unwrap();
                    }
                }
                r.read_exact(&mut vec![0; len]).unwrap();
                let body = if i < limited {
                    r#"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"RPC_RATE_LIMIT"}}"#
                } else {
                    r#"{"jsonrpc":"2.0","id":1,"result":"0x2a"}"#
                };
                let head = format!("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\n", body.len());
                write!(s, "{head}connection: close\r\n\r\n{body}").unwrap();
            }
        });
        url
    }

    #[tokio::test]
    async fn a_rate_limited_single_call_is_retried() {
        let rpc = Rpc::new(&server(1), 1, 1).unwrap();
        let res = rpc.call("eth_getBalance", json!(["0x0000000000000000000000000000000000000000", "0x1"])).await;
        assert_eq!(res.unwrap(), json!("0x2a"));
        assert_eq!(rpc.stats.retries.load(Relaxed), 1);
    }
}
