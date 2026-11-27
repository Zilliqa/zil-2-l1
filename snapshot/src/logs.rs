//! Reading log files written by the scanner (JSON lines).
use crate::abi::hex;
use anyhow::{Context, Result};
use std::io::BufRead;
use std::path::Path;

/// The fields of an eth_getLogs entry the stages use (hex strings lowercase).
#[derive(Clone, Debug)]
pub struct L {
    pub address: String,
    pub topics: Vec<String>,
    pub data: String,
    pub tx: String,
    pub log_index: u64,
}

pub fn read(path: &Path, max_block: u64, mut f: impl FnMut(L)) -> Result<()> {
    let r = std::io::BufReader::new(std::fs::File::open(path).with_context(|| format!("open {}", path.display()))?);
    for (n, line) in r.lines().enumerate() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let l: alloy::rpc::types::Log = serde_json::from_str(&line)
            .with_context(|| format!("{}:{}: not an eth_getLogs entry", path.display(), n + 1))?;
        let block = l.block_number.context("log without blockNumber")?;
        if block > max_block {
            continue;
        }
        f(L {
            address: format!("0x{}", hex(l.address().as_slice())),
            topics: l.topics().iter().map(|t| format!("0x{}", hex(t.as_slice()))).collect(),
            data: format!("0x{}", hex(&l.data().data)),
            tx: l.transaction_hash.map(|h| format!("0x{}", hex(h.as_slice()))).unwrap_or_default(),
            log_index: l.log_index.unwrap_or_default(),
        });
    }
    Ok(())
}

/// `"0x" + topic[-40:]`
pub fn topic_addr(t: &str) -> String {
    format!("0x{}", &t[t.len() - 40..])
}
