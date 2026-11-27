//! zil-snapshot: compiles the migration list of ZIL from Zilliqa 2 to Ethereum (one (account, amountWei) row per
//! account) from public Zilliqa 2 data (the checkpoint of the snapshot state, the zq2 repository, JSON-RPC), builds
//! L1Escrow's Merkle tree of it, and gives holders the tools to check it. See README.md.
mod abi;
mod checkpoint;
mod list;
mod merkle;
mod bigjson;
mod logs;
mod fmtjson;
mod rpc;
mod stages {
    pub mod aggregate;
    pub mod ckpt;
    pub mod deposit;
    pub mod escrow;
    pub mod pools;
    pub mod reconcile;
    pub mod scan;
    pub mod staked_zils;
    pub mod validators;
}

use anyhow::{Context, Result, bail, ensure};
use clap::{Parser, Subcommand};
use stages::*;
use std::path::{Path, PathBuf};
use std::time::Instant;

const ESCROW_FORK: u64 = 36383378; // escrow deployment fork: first block that can hold escrow logs

#[derive(Parser)]
#[command(version, about = "Compile the ZQ2 -> Ethereum migration list from public Zilliqa 2 data")]
struct Cli {
    /// ZQ2 JSON-RPC endpoint (point at a local archive node for speed)
    #[arg(long, env = "RPC", default_value = "https://api.zilliqa.com", global = true)]
    rpc: String,
    /// Block whose state is snapshotted: the block whose state the checkpoint holds, the checkpoint's block minus 3600
    /// (<N>.ckpt -> N - 3600); required by every stage that reads chain state
    #[arg(long, env = "SNAPSHOT_BLOCK", global = true)]
    block: Option<u64>,
    #[arg(long, default_value_t = validators::FIRST_STATE, global = true, help = "First available block for historical state queries")]
    first_state: u64,
    #[arg(long, global = true, help = "Start pool log discovery at this block instead of querying historical deployment state")]
    pool_scan_from: Option<u64>,
    /// Output directory
    #[arg(long, env = "OUT", default_value = "out", global = true)]
    out: PathBuf,
    /// JSON-RPC batch requests in flight for state queries
    #[arg(long, env = "RPC_WORKERS", default_value_t = 4, global = true)]
    concurrency: usize,
    /// Blocks per eth_getLogs (public API rejects > 50)
    #[arg(long, env = "LOG_WINDOW", default_value_t = 50, global = true)]
    log_window: u64,
    /// eth_getLogs calls per JSON-RPC batch request
    #[arg(long, env = "LOG_WINDOWS_PER_REQ", default_value_t = 100, global = true)]
    windows_per_req: u64,
    /// Concurrent batch requests in the log scans
    #[arg(long, env = "SCAN_WORKERS", default_value_t = 4, global = true)]
    scan_workers: usize,
    /// Zilliqa 2 checkpoint file whose state is the snapshot state; required by `checkpoint` and `all` unless
    /// --accounts names an accounts.tsv
    #[arg(long, env = "CHECKPOINT_FILE", global = true)]
    checkpoint_file: Option<PathBuf>,
    /// accounts.tsv (key, nonce, balance, kind, storage_records) of the snapshot state [default: <out>/accounts.tsv,
    /// decoded from the checkpoint by `all` or `checkpoint`]
    #[arg(long, env = "ACCOUNTS", global = true)]
    accounts: Option<PathBuf>,
    /// zq2's blocked_recipients/staked_zils_001.bin, the ZQ1-staking fork's payout list (its SHA-256 is checked);
    /// required by `staked-zils` and `all`
    #[arg(long, env = "STAKED_ZILS_FILE", global = true)]
    staked_zils_file: Option<PathBuf>,
    /// Escrow log files (comma-separated) [default: <out>/logs_escrow.jsonl]
    #[arg(long, env = "ESCROW_LOGS", value_delimiter = ',', global = true)]
    escrow_logs: Vec<PathBuf>,
    /// Pool + LST log files (comma-separated) [default: <out>/logs_pools.jsonl]
    #[arg(long, env = "POOL_LOGS", value_delimiter = ',', global = true)]
    pool_logs: Vec<PathBuf>,
    #[arg(long, env = "DEPOSIT_LOGS", value_delimiter = ',', global = true, help = "Deposit event log files")]
    deposit_logs: Vec<PathBuf>,
    /// `all`: do not scan logs, use the --escrow-logs / --pool-logs files as they are
    #[arg(long, env = "REUSE_LOGS", value_parser = clap::builder::BoolishValueParser::new(), global = true)]
    reuse_logs: bool,
    /// Address files (glob patterns, comma-separated) for key -> address recovery in the audit file components.tsv
    /// [default: <out>/staked_zils.tsv,<out>/pool_positions.tsv,<out>/escrow_balances.tsv]
    #[arg(long, env = "ADDR_FILES", value_delimiter = ',', global = true)]
    addr_files: Vec<String>,
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// decode the checkpoint's accounts -> accounts.tsv (and the checkpoint file with its SHA-256 -> CHECKPOINT)
    Checkpoint,
    /// block range whose state matches accounts.tsv for probe accounts (default: only the snapshot block)
    CkptBlock { lo: Option<u64>, hi: Option<u64> },
    /// validator keys by per-epoch committee sampling -> validator_keys.json
    Validators,
    /// parse staked_zils_001.bin -> staked_zils.tsv
    StakedZils,
    /// Log scan: all logs of the addresses in ADDR_FILE over [FROM, TO] -> OUT_JSONL (resumable)
    Scan { from: u64, to: u64, addr_file: PathBuf, out_jsonl: PathBuf },
    /// escrow balances -> escrow_balances.tsv (log files default to --escrow-logs)
    Escrow { logs: Vec<PathBuf> },
    /// deposit contract -> direct_stake.tsv, pools.txt, deposit_summary.json (StakerAdded log files optional)
    Deposit { logs: Vec<PathBuf> },
    /// pools and their LSTs -> pool_and_lst_addrs.txt
    PoolAddrs,
    /// creation block of each pool/LST -> creation_blocks.txt
    CreationBlocks,
    /// per-delegator pool positions -> pool_positions.tsv, pool_summary.json (log files default to --pool-logs)
    Pools { logs: Vec<PathBuf> },
    /// reconciliation -> reconciliation.json
    Reconcile,
    /// aggregate -> components.tsv, snapshot.csv, excluded_contract_recipients.tsv, aggregate_summary.json
    Aggregate,
    /// L1Escrow's Merkle tree of a migration list -> DIR/shards/<prefix>.csv, DIR/top.txt, DIR/root.json; prints
    /// the root and the total
    Merkle { csv: PathBuf, dir: PathBuf },
    /// Downloads a migration list's published files (shards/<prefix>.csv, top.txt, root.json) from URL into DIR, for
    /// `verify` and `proof` to read offline
    Fetch { url: String, dir: PathBuf },
    /// Recomputes the Merkle root offline from a migration list's published files in DIR (as `fetch` writes them):
    /// checks every shard file, compares the shard roots with top.txt and the root with root.json, and, with
    /// --escrow and --eth-rpc, with the escrow's root
    Verify {
        dir: PathBuf,
        /// L1Escrow's address: compare its root with the recomputed one (needs --eth-rpc)
        #[arg(long, requires = "eth_rpc")]
        escrow: Option<String>,
        /// Ethereum JSON-RPC endpoint for --escrow
        #[arg(long, requires = "escrow")]
        eth_rpc: Option<String>,
    },
    /// An account's entitlement and Merkle proof, rebuilt offline from the whole list: prints the root, the total,
    /// the account's key, amount and proof, and the calldata of a direct claim
    Proof {
        /// address or key (keccak256(address))
        account: String,
        /// the list (a CSV file) or its published files (a directory, as `fetch` writes it)
        list: PathBuf,
        /// refuse a list file whose SHA-256 is not this (the one published with the list)
        #[arg(long)]
        expect_sha256: Option<String>,
        /// a legacy account's calldata from the ZKP app (ACCOUNT must be that legacy account): print the escrow's ZK
        /// claim calldata, with the account's leaf, instead of a direct claim's
        #[arg(long)]
        zkp_calldata: Option<String>,
        /// L1Escrow's address: compare its root (and with --zkp-calldata, its DOMAIN) with the list's and report the
        /// key's override (needs --eth-rpc)
        #[arg(long, requires = "eth_rpc")]
        escrow: Option<String>,
        /// Ethereum JSON-RPC endpoint for --escrow
        #[arg(long, requires = "escrow")]
        eth_rpc: Option<String>,
    },
    /// The whole pipeline (./compile.sh)
    All,
}

/// SHA-256 of zq2's blocked_recipients/staked_zils_001.bin, as zq2's blocked_recipients/README.md lists it
const STAKED_ZILS_SHA256: &str = "f7431f69e9488602af1c9be35bfe404aacc9590354058dae90a3679589322d18";

pub fn sha256_file(p: &Path) -> Result<String> {
    use sha2::Digest;
    let mut h = sha2::Sha256::new();
    std::io::copy(&mut std::fs::File::open(p)?, &mut h)?;
    Ok(abi::hex(&h.finalize()))
}

struct Cfg {
    cli: Cli,
}

impl Cfg {
    /// accounts.tsv from the checkpoint file, unless --accounts names one or out/ holds this checkpoint's already
    fn checkpoint(&self) -> Result<()> {
        if self.cli.accounts.is_some() {
            return Ok(());
        }
        let ckpt = self.cli.checkpoint_file.as_deref().context(
            "--checkpoint-file (CHECKPOINT_FILE) is required: the Zilliqa 2 checkpoint file whose state is the snapshot state",
        )?;
        let file = ckpt.display().to_string();
        // the record is "<file> <SHA-256>": the file is everything before the last space
        let recorded = std::fs::read_to_string(self.out().join("CHECKPOINT")).unwrap_or_default();
        if self.accounts().exists() && recorded.trim_end().rsplit_once(' ').map(|(f, _)| f) == Some(file.as_str()) {
            return Ok(());
        }
        // the checkpoint's SHA-256, published with the list so anyone can compile it from the same file
        let sha256 = sha256_file(ckpt).with_context(|| format!("checkpoint {file}"))?;
        println!("checkpoint {file} SHA-256 {sha256}");
        let tmp = self.out().join("accounts.tsv.part");
        checkpoint::accounts(ckpt, &tmp)?;
        std::fs::rename(tmp, self.accounts())?;
        // after accounts.tsv: a stop in between leaves a record that does not match, so the next run decodes again
        std::fs::write(self.out().join("CHECKPOINT"), format!("{file} {sha256}\n"))?;
        Ok(())
    }
    /// staked_zils_001.bin, refused unless its SHA-256 is the one zq2 lists
    fn staked_zils(&self) -> Result<&Path> {
        let f = self.cli.staked_zils_file.as_deref().context(
            "--staked-zils-file (STAKED_ZILS_FILE) is required: zq2's blocked_recipients/staked_zils_001.bin (README.md)",
        )?;
        let got = sha256_file(f).with_context(|| format!("staked zils file {}", f.display()))?;
        ensure!(got == STAKED_ZILS_SHA256, "{}: SHA-256 {got}, expected {STAKED_ZILS_SHA256}", f.display());
        Ok(f)
    }
    fn block(&self) -> Result<u64> {
        self.cli.block.context("--block (SNAPSHOT_BLOCK) is required: the block whose state the checkpoint holds (<N>.ckpt -> N - 3600)")
    }
    /// RPC client whose state queries default to the snapshot block
    fn rpc(&self) -> Result<rpc::Rpc> {
        self.rpc_at(self.block()?)
    }
    fn rpc_at(&self, block: u64) -> Result<rpc::Rpc> {
        rpc::Rpc::new(&self.cli.rpc, block, self.cli.concurrency)
    }
    fn out(&self) -> &Path {
        &self.cli.out
    }
    fn accounts(&self) -> PathBuf {
        self.cli.accounts.clone().unwrap_or_else(|| self.out().join("accounts.tsv"))
    }
    fn escrow_logs(&self) -> Vec<PathBuf> {
        if self.cli.escrow_logs.is_empty() { vec![self.out().join("logs_escrow.jsonl")] } else { self.cli.escrow_logs.clone() }
    }
    fn pool_logs(&self) -> Vec<PathBuf> {
        if self.cli.pool_logs.is_empty() { vec![self.out().join("logs_pools.jsonl")] } else { self.cli.pool_logs.clone() }
    }
    fn deposit_logs(&self) -> Vec<PathBuf> {
        if self.cli.deposit_logs.is_empty() { vec![self.out().join("logs_deposit.jsonl")] } else { self.cli.deposit_logs.clone() }
    }
    fn addr_files(&self) -> Vec<String> {
        if !self.cli.addr_files.is_empty() {
            return self.cli.addr_files.clone();
        }
        let o = self.out().display().to_string();
        vec![
            format!("{o}/staked_zils.tsv"),
            format!("{o}/pool_positions.tsv"),
            format!("{o}/escrow_balances.tsv"),
        ]
    }
    fn scan_cfg(&self) -> scan::ScanCfg {
        scan::ScanCfg { window: self.cli.log_window, windows_per_req: self.cli.windows_per_req, workers: self.cli.scan_workers }
    }
}

fn or<T: Clone>(v: &[T], d: Vec<T>) -> Vec<T> {
    if v.is_empty() { d } else { v.to_vec() }
}

async fn all(c: &Cfg, rpc: &rpc::Rpc) -> Result<()> {
    let out = c.out();
    let snap = c.block()?;
    let t0 = Instant::now();
    let step = |s: &str| println!("== [{}s] {s}", t0.elapsed().as_secs());
    // cached logs are filtered by block <= the snapshot block but must cover up to it
    let snap_file = out.join("SNAPSHOT_BLOCK");
    let prev = std::fs::read_to_string(&snap_file).ok().map(|s| s.trim().to_string());
    if prev.as_deref() != Some(&snap.to_string()) {
        if prev.is_some() {
            println!("SNAPSHOT_BLOCK changed: log caches are reused (they are filtered by block <= SNAPSHOT_BLOCK) but must cover up to {snap}");
        }
        std::fs::write(&snap_file, format!("{snap}\n"))?;
    }
    step("C. snapshot accounts");
    c.checkpoint()?;
    step(&format!("0. checkpoint/accounts.tsv state == state at block {snap}"));
    if ckpt::run(rpc, &c.accounts(), snap, snap).await? != Some((snap, snap)) {
        bail!("accounts.tsv is not the state of block {snap}");
    }
    step("1. validator keys (per-epoch committee sampling)");
    validators::run(rpc, out, c.cli.first_state).await?;
    step("2. ZQ1 staking fork input file");
    staked_zils::run(c.staked_zils()?, out)?;
    step(&format!("3. escrow logs (eth_getLogs, {}-block windows, from escrow deployment fork {ESCROW_FORK})", c.cli.log_window));
    std::fs::write(out.join("addrs_escrow.txt"), format!("{}\n", rpc::ESCROW))?;
    let escrow_logs = c.escrow_logs();
    if c.cli.reuse_logs {
        println!("reusing cached logs: {escrow_logs:?}");
        scan::validate(rpc, ESCROW_FORK, snap, &out.join("addrs_escrow.txt"), &escrow_logs).await?;
    } else {
        scan::run(rpc, ESCROW_FORK, snap, &out.join("addrs_escrow.txt"), &out.join("logs_escrow.jsonl"), &c.scan_cfg()).await?;
    }
    step("4. escrow balances");
    escrow::run(rpc, out, &if c.cli.reuse_logs { escrow_logs } else { vec![out.join("logs_escrow.jsonl")] }).await?;
    step("5. deposit contract");
    std::fs::write(out.join("addrs_deposit.txt"), format!("{}\n", rpc::DEPOSIT))?;
    let deposit_logs = if c.cli.reuse_logs {
        let paths = c.deposit_logs();
        scan::validate(rpc, validators::FIRST_STATE, snap, &out.join("addrs_deposit.txt"), &paths).await?;
        paths
    } else {
        let path = out.join("logs_deposit.jsonl");
        scan::run(rpc, validators::FIRST_STATE, snap, &out.join("addrs_deposit.txt"), &path, &c.scan_cfg()).await?;
        vec![path]
    };
    deposit::run(rpc, out, &deposit_logs).await?;
    step("6. pools: LSTs, logs of pools+LSTs from first pool/LST creation block, per-delegator calls");
    pools::pool_addrs(rpc, out).await?;
    let lo = match c.cli.pool_scan_from {
        Some(lo) => lo,
        None => pools::creation_blocks(rpc, out).await?,
    };
    let pool_logs = c.pool_logs();
    if c.cli.reuse_logs {
        println!("reusing cached logs: {pool_logs:?}");
        scan::validate(rpc, lo, snap, &out.join("pool_and_lst_addrs.txt"), &pool_logs).await?;
    } else {
        scan::run(rpc, lo, snap, &out.join("pool_and_lst_addrs.txt"), &out.join("logs_pools.jsonl"), &c.scan_cfg()).await?;
    }
    pools::run(rpc, out, &if c.cli.reuse_logs { pool_logs } else { vec![out.join("logs_pools.jsonl")] }).await?;
    step("7. reconcile");
    reconcile::run(out)?;
    step("8. aggregate");
    aggregate::run(out, &c.accounts(), &c.addr_files())?;
    let n = std::fs::read_to_string(out.join("snapshot.csv"))?.lines().count();
    step(&format!("done: {}/snapshot.csv ({n} accounts)", out.display()));
    Ok(())
}

#[tokio::main]
async fn main() -> Result<()> {
    let c = Cfg { cli: Cli::parse() };
    let out = c.out().to_path_buf();
    // the list tools (merkle, fetch, verify, proof) name their own files
    if !matches!(c.cli.cmd, Cmd::Merkle { .. } | Cmd::Fetch { .. } | Cmd::Verify { .. } | Cmd::Proof { .. }) {
        std::fs::create_dir_all(&out)?;
    }
    let t0 = Instant::now();
    // the stages that read chain state get an RPC client at the snapshot block; a scan or a ckpt-block range names
    // its own blocks
    let rpc: Option<rpc::Rpc> = match &c.cli.cmd {
        Cmd::Checkpoint => {
            c.checkpoint()?;
            None
        }
        Cmd::CkptBlock { lo, hi } => {
            let lo = match lo { Some(lo) => *lo, None => c.block()? };
            let rpc = c.rpc_at(c.cli.block.unwrap_or(lo))?;
            ckpt::run(&rpc, &c.accounts(), lo, hi.unwrap_or(lo)).await?;
            Some(rpc)
        }
        Cmd::Validators => {
            let rpc = c.rpc()?;
            validators::run(&rpc, &out, c.cli.first_state).await?;
            Some(rpc)
        }
        Cmd::StakedZils => {
            staked_zils::run(c.staked_zils()?, &out)?;
            None
        }
        Cmd::Scan { from, to, addr_file, out_jsonl } => {
            let rpc = c.rpc_at(c.cli.block.unwrap_or(*to))?;
            scan::run(&rpc, *from, *to, addr_file, out_jsonl, &c.scan_cfg()).await?;
            Some(rpc)
        }
        Cmd::Escrow { logs } => {
            let rpc = c.rpc()?;
            escrow::run(&rpc, &out, &or(logs, c.escrow_logs())).await?;
            Some(rpc)
        }
        Cmd::Deposit { logs } => {
            let rpc = c.rpc()?;
            deposit::run(&rpc, &out, &or(logs, c.deposit_logs())).await?;
            Some(rpc)
        }
        Cmd::PoolAddrs => {
            let rpc = c.rpc()?;
            pools::pool_addrs(&rpc, &out).await?;
            Some(rpc)
        }
        Cmd::CreationBlocks => {
            let rpc = c.rpc()?;
            pools::creation_blocks(&rpc, &out).await?;
            Some(rpc)
        }
        Cmd::Pools { logs } => {
            let rpc = c.rpc()?;
            pools::run(&rpc, &out, &or(logs, c.pool_logs())).await?;
            Some(rpc)
        }
        Cmd::Reconcile => {
            reconcile::run(&out)?;
            None
        }
        Cmd::Aggregate => {
            aggregate::run(&out, &c.accounts(), &c.addr_files())?;
            None
        }
        Cmd::Merkle { csv, dir } => {
            merkle::merkle_cmd(csv, dir)?;
            None
        }
        Cmd::Fetch { url, dir } => {
            merkle::fetch_cmd(url, dir).await?;
            None
        }
        Cmd::Verify { dir, escrow, eth_rpc } => {
            merkle::verify_cmd(dir, eth_rpc.as_deref().zip(escrow.as_deref())).await?;
            None
        }
        Cmd::Proof { account, list, expect_sha256, zkp_calldata, escrow, eth_rpc } => {
            let onchain = eth_rpc.as_deref().zip(escrow.as_deref());
            merkle::proof_cmd(account, list, expect_sha256.as_deref(), zkp_calldata.as_deref(), onchain).await?;
            None
        }
        Cmd::All => {
            let rpc = c.rpc()?;
            all(&c, &rpc).await?;
            Some(rpc)
        }
    };
    match rpc {
        Some(rpc) => eprintln!("[{:.1}s] rpc {}", t0.elapsed().as_secs_f64(), rpc.stats_str()),
        None => eprintln!("[{:.1}s]", t0.elapsed().as_secs_f64()),
    }
    Ok(())
}
