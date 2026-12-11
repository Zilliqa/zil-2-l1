//! zil-snapshot: compiles the migration list of ZIL from Zilliqa 2 to Ethereum (one (account, amountWei) row per
//! account) from Zilliqa 2 data (the checkpoint of the snapshot state, a zq2 node's SQLite database, the zq2 repository), builds
//! L1Escrow's Merkle tree of it, and gives holders the tools to check it. See README.md.
mod abi;
mod checkpoint;
mod stateroot;
mod local;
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

use anyhow::{Context, Result, ensure};
use clap::{Parser, Subcommand};
use stages::*;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::Instant;

const ESCROW_FORK: u64 = 36383378; // escrow deployment fork: first block that can hold escrow logs
const FIRST_STATE: u64 = 4770088; // mainnet's first block: the deposit contract's and the pools' logs are read from here

#[derive(Parser)]
#[command(version, about = "Compile the ZQ2 -> Ethereum migration list from a Zilliqa 2 checkpoint and a zq2 node's database (the stages, or all of them); holders check the published list and their entitlement with fetch, verify, key and proof (zil-snapshot <command> --help)")]
struct Cli {
    /// A zq2 node's SQLite database (db.sqlite3) with the canonical blocks from 4,770,088 through the snapshot block:
    /// blocks and event logs, opened read-only; required by the checkpoint stage (its state root check) and by every
    /// stage that reads chain state, which is read from the checkpoint
    #[arg(long, help_heading = "Compilation options (the stages that compile the list; options go before the command)", env = "DB")]
    db: Option<PathBuf>,
    /// Block whose state is snapshotted: the block whose state the checkpoint holds, the checkpoint's block minus 3600
    /// (<N>.ckpt -> N - 3600), or the exported block of a zil-state-export file; required by every stage that reads
    /// chain state
    #[arg(long, help_heading = "Compilation options (the stages that compile the list; options go before the command)", env = "SNAPSHOT_BLOCK")]
    block: Option<u64>,
    /// Output directory
    #[arg(long, help_heading = "Compilation options (the stages that compile the list; options go before the command)", env = "OUT", default_value = "out")]
    out: PathBuf,
    /// Blocks per eth_getLogs
    #[arg(long, help_heading = "Compilation options (the stages that compile the list; options go before the command)", env = "LOG_WINDOW", default_value_t = 100_000_000)]
    log_window: u64,
    /// eth_getLogs calls per JSON-RPC batch request
    #[arg(long, help_heading = "Compilation options (the stages that compile the list; options go before the command)", env = "LOG_WINDOWS_PER_REQ", default_value_t = 1)]
    windows_per_req: u64,
    /// Zilliqa 2 checkpoint file (or zil-state-export file) whose state is the snapshot state; required by `checkpoint`
    /// and `all` unless --accounts names an accounts.tsv
    #[arg(long, help_heading = "Compilation options (the stages that compile the list; options go before the command)", env = "CHECKPOINT_FILE")]
    checkpoint_file: Option<PathBuf>,
    /// accounts.tsv (key, nonce, balance, kind, storage_records) of the snapshot state [default: <out>/accounts.tsv,
    /// decoded from the checkpoint by `all` or `checkpoint`]
    #[arg(long, help_heading = "Compilation options (the stages that compile the list; options go before the command)", env = "ACCOUNTS")]
    accounts: Option<PathBuf>,
    /// zq2's blocked_recipients/staked_zils_001.bin, the ZQ1-staking fork's payout list (its SHA-256 is checked);
    /// required by `staked-zils` and `all`
    #[arg(long, help_heading = "Compilation options (the stages that compile the list; options go before the command)", env = "STAKED_ZILS_FILE")]
    staked_zils_file: Option<PathBuf>,
    /// Escrow log files (comma-separated) [default: <out>/logs_escrow.jsonl]
    #[arg(long, help_heading = "Compilation options (the stages that compile the list; options go before the command)", env = "ESCROW_LOGS", value_delimiter = ',')]
    escrow_logs: Vec<PathBuf>,
    /// Pool + LST log files (comma-separated) [default: <out>/logs_pools.jsonl]
    #[arg(long, help_heading = "Compilation options (the stages that compile the list; options go before the command)", env = "POOL_LOGS", value_delimiter = ',')]
    pool_logs: Vec<PathBuf>,
    #[arg(long, help_heading = "Compilation options (the stages that compile the list; options go before the command)", env = "DEPOSIT_LOGS", value_delimiter = ',', help = "Deposit event log files")]
    deposit_logs: Vec<PathBuf>,
    /// `all`: do not scan logs, use the --escrow-logs / --pool-logs files as they are
    #[arg(long, help_heading = "Compilation options (the stages that compile the list; options go before the command)", env = "REUSE_LOGS", value_parser = clap::builder::BoolishValueParser::new())]
    reuse_logs: bool,
    /// Address files (glob patterns, comma-separated) for key -> address recovery in the audit file components.tsv
    /// [default: <out>/staked_zils.tsv,<out>/pool_positions.tsv,<out>/escrow_balances.tsv]
    #[arg(long, help_heading = "Compilation options (the stages that compile the list; options go before the command)", env = "ADDR_FILES", value_delimiter = ',')]
    addr_files: Vec<String>,
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// check the checkpoint's state root against its block's in the database (needs --db), then decode its accounts ->
    /// accounts.tsv (and the checkpoint file with its SHA-256 and state root -> CHECKPOINT); the stages that read the
    /// checkpoint's state refuse a file this stage has not checked
    Checkpoint,
    /// check that accounts.tsv is the checkpoint's state (balances of probe accounts at the snapshot block)
    CkptBlock,
    /// validator keys of the committee at the snapshot block -> validator_keys.json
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
    /// per-delegator pool positions -> pool_positions.tsv, pool_summary.json (log files default to --pool-logs)
    Pools { logs: Vec<PathBuf> },
    /// reconciliation -> reconciliation.json
    Reconcile,
    /// aggregate -> components.tsv, snapshot.csv, excluded_contract_recipients.tsv, aggregate_summary.json
    Aggregate,
    /// L1Escrow's Merkle tree of a migration list -> DIR/shards/<prefix>.csv, DIR/top.txt, DIR/root.json; prints
    /// the root and the total. CSV: one `account,amountWei` line per entry, the account a key, a 0x… or a zil1…
    /// address (an address is turned into its key)
    Merkle {
        csv: PathBuf,
        dir: PathBuf,
        /// the compilation's components.tsv: also writes DIR/components/<prefix>.csv, each entry's breakdown
        /// (balance, stake, unbonding, rewards, commission, token value, escrow) for the entries that are more than
        /// a balance, keyed like the list and without addresses
        #[arg(long)]
        components: Option<PathBuf>,
    },
    /// Downloads a migration list's published files (top.txt, shards/<prefix>.csv, components/<prefix>.csv,
    /// root.json) from URL into DIR, for `verify` and `proof` to read offline; run again after a failed download, it
    /// keeps the files DIR already holds of the same list
    Fetch { url: String, dir: PathBuf },
    /// Recomputes the Merkle root offline from a migration list's published files in DIR (as `fetch` writes them):
    /// checks every shard file, compares the shard roots with top.txt and the root with root.json, and, with
    /// --escrow and --eth-rpc, the root with the escrow's and the total with the one that root was set with
    Verify {
        dir: PathBuf,
        /// L1Escrow's address: compare its root, and the total its root was set with (its RootSet event), with the
        /// recomputed ones (needs --eth-rpc)
        #[arg(long, requires = "eth_rpc")]
        escrow: Option<String>,
        /// Ethereum JSON-RPC endpoint for --escrow
        #[arg(long, requires = "escrow")]
        eth_rpc: Option<String>,
    },
    /// An account's address and key (keccak256 of the 20-byte address), as JSON; ACCOUNT is a 0x… or zil1… address,
    /// or a key (then the address is null)
    Key { account: String },
    /// A state file's state root (a Zilliqa 2 checkpoint or a zil-state-export file), recomputed from the file itself
    /// and checked against every account's storage root: prints the block, its hash and the root, to compare with the
    /// state root a block explorer or another node shows for that block (--eth-rpc compares with a node's)
    StateRoot {
        file: PathBuf,
        /// a node's JSON-RPC endpoint: compare the root and the block hash with the ones it reports for the block
        #[arg(long)]
        eth_rpc: Option<String>,
    },
    /// An account's entitlement and Merkle proof, rebuilt offline from the whole list: prints the root, the total,
    /// the account's key, amount and proof, and the calldata of a direct claim
    Proof {
        /// address (0x… or zil1…) or key (keccak256(address))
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
        /// L1Escrow's address: compare its root with the list's and report the key's override; with --zkp-calldata,
        /// also compare its DOMAIN with the proof's and refuse a proof it has paid already (needs --eth-rpc)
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

/// out/CHECKPOINT: the checkpoint file, its SHA-256, its checked state root, and whether out/accounts.tsv was decoded
/// from it; `None` without a record or with one from before the state root was checked (no root)
fn checkpoint_record(out: &Path) -> Option<(String, String, String, bool)> {
    let r = std::fs::read_to_string(out.join("CHECKPOINT")).ok()?;
    let mut parts = r.trim_end().rsplitn(4, ' ');
    let (how, root, sha256, file) = (parts.next()?, parts.next()?, parts.next()?, parts.next()?);
    let known = matches!(how, "decoded" | "external") && root.starts_with("0x") && root.len() == 66;
    known.then(|| (file.to_string(), sha256.to_string(), root.to_string(), how == "decoded"))
}

pub fn sha256_file(p: &Path) -> Result<String> {
    use sha2::Digest;
    let mut h = sha2::Sha256::new();
    std::io::copy(&mut std::fs::File::open(p)?, &mut h)?;
    Ok(abi::hex(&h.finalize()))
}

struct Cfg {
    cli: Cli,
    local: OnceLock<Arc<local::Local>>,
}

impl Cfg {
    /// The checkpoint stage: checks the checkpoint's state root against its block's in the database, then decodes its
    /// accounts (unless --accounts names an accounts.tsv). out/CHECKPOINT records "<file> <SHA-256> <state root>
    /// <decoded|external>" once both are done; a rerun skips the check only for the same file with the same SHA-256,
    /// and skips decoding only if out/accounts.tsv was decoded from it ("decoded"). The stages that read the
    /// checkpoint's state (Cfg::rpc) refuse a file that the record does not name.
    fn checkpoint(&self) -> Result<()> {
        let ckpt = self.cli.checkpoint_file.as_deref().context(
            "--checkpoint-file (CHECKPOINT_FILE) is required: the Zilliqa 2 checkpoint file (or zil-state-export file) whose state is the snapshot state",
        )?;
        let file = ckpt.display().to_string();
        // the checkpoint's SHA-256, published with the list so anyone can compile it from the same file; hashed on
        // every run, so that another file under the same name is checked again
        let sha256 = sha256_file(ckpt).with_context(|| format!("checkpoint {file}"))?;
        println!("checkpoint {file} SHA-256 {sha256}");
        let record = checkpoint_record(self.out()).filter(|(f, s, _, _)| f == &file && s == &sha256);
        let verified = record.as_ref().map(|(_, _, root, _)| root.clone());
        // accounts.tsv is ready: named by --accounts, or decoded from this very file by an earlier run (not one that
        // an earlier run decoded from another file, while --accounts named this one)
        let ready = self.cli.accounts.is_some() || (record.as_ref().is_some_and(|r| r.3) && self.accounts().exists());
        if let (Some(root), true) = (&verified, ready) {
            println!("checkpoint state root {root}, checked against the database before (out/CHECKPOINT)");
            return Ok(());
        }
        // the checkpoint's state must be its block's: it must hash to that block's state root in the database
        let db = self.cli.db.as_deref().context("--db (DB) is required: the checkpoint's state is checked against its block's state root")?;
        let computed = stateroot::check_against_db(ckpt, db)?;
        println!(
            "checkpoint state root {} = its block's in the database ({} accounts, {} storage records)",
            computed.root, computed.accounts, computed.records
        );
        if self.cli.accounts.is_none() {
            let tmp = self.out().join("accounts.tsv.part");
            checkpoint::accounts(ckpt, &tmp)?;
            std::fs::rename(tmp, self.accounts())?;
        }
        // after accounts.tsv: a stop in between leaves a record that does not match, so the next run checks again
        let how = if self.cli.accounts.is_none() { "decoded" } else { "external" };
        std::fs::write(self.out().join("CHECKPOINT"), format!("{file} {sha256} {} {how}\n", computed.root))?;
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
        self.cli.block.context("--block (SNAPSHOT_BLOCK) is required: the block whose state the checkpoint holds (<N>.ckpt -> N - 3600, an export: its block)")
    }
    /// RPC client answered from the checkpoint (state at the snapshot block) and the database (blocks and logs)
    fn rpc(&self) -> Result<rpc::Rpc> {
        let block = self.block()?;
        if self.local.get().is_none() {
            let db = self.cli.db.as_deref().context("--db (DB) is required: a zq2 node's db.sqlite3")?;
            let ckpt = self.cli.checkpoint_file.as_deref().context("--checkpoint-file (CHECKPOINT_FILE) is required")?;
            // the contract state is read from the checkpoint: only from one whose state root the checkpoint stage checked
            let file = ckpt.display().to_string();
            ensure!(
                checkpoint_record(self.out()).is_some_and(|(f, _, _, _)| f == file),
                "{file} is not the checkpoint out/CHECKPOINT records as checked: run the checkpoint stage first (it checks the state root)"
            );
            let _ = self.local.set(Arc::new(local::Local::new(db, ckpt, block)?));
        }
        rpc::Rpc::local(self.local.get().unwrap().clone(), block)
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
        scan::ScanCfg { window: self.cli.log_window, windows_per_req: self.cli.windows_per_req }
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
    // the checkpoint stage ran before (Cmd::All), so that no stage reads an unchecked checkpoint
    step("C. snapshot accounts: checked and decoded above");
    step(&format!("0. accounts.tsv == the checkpoint's state at block {snap}"));
    ckpt::run(rpc, &c.accounts()).await?;
    step("1. validator keys (committee at the snapshot block)");
    validators::run(rpc, out).await?;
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
        scan::validate(rpc, FIRST_STATE, snap, &out.join("addrs_deposit.txt"), &paths).await?;
        paths
    } else {
        let path = out.join("logs_deposit.jsonl");
        scan::run(rpc, FIRST_STATE, snap, &out.join("addrs_deposit.txt"), &path, &c.scan_cfg()).await?;
        vec![path]
    };
    deposit::run(rpc, out, &deposit_logs).await?;
    step(&format!("6. pools: LSTs, logs of pools+LSTs from block {}, per-delegator calls", FIRST_STATE));
    pools::pool_addrs(rpc, out).await?;
    let lo = FIRST_STATE;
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
    let c = Cfg { cli: Cli::parse(), local: OnceLock::new() };
    let out = c.out().to_path_buf();
    // the list tools (merkle, fetch, verify, proof, key) and state-root name their own files
    if !matches!(c.cli.cmd, Cmd::Merkle { .. } | Cmd::Fetch { .. } | Cmd::Verify { .. } | Cmd::Proof { .. } | Cmd::Key { .. } | Cmd::StateRoot { .. }) {
        std::fs::create_dir_all(&out)?;
    }
    let t0 = Instant::now();
    // the stages that read chain state get an RPC client at the snapshot block, answered from the checkpoint and the
    // database
    let rpc: Option<rpc::Rpc> = match &c.cli.cmd {
        Cmd::Checkpoint => {
            c.checkpoint()?;
            None
        }
        Cmd::CkptBlock => {
            let rpc = c.rpc()?;
            ckpt::run(&rpc, &c.accounts()).await?;
            Some(rpc)
        }
        Cmd::Validators => {
            let rpc = c.rpc()?;
            validators::run(&rpc, &out).await?;
            Some(rpc)
        }
        Cmd::StakedZils => {
            staked_zils::run(c.staked_zils()?, &out)?;
            None
        }
        Cmd::Scan { from, to, addr_file, out_jsonl } => {
            let rpc = c.rpc()?;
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
        Cmd::Merkle { csv, dir, components } => {
            merkle::merkle_cmd(csv, dir, components.as_deref())?;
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
        Cmd::Key { account } => {
            let address = if account.trim().len() == 66 { None } else { Some(list::address_of(account)?) };
            let json = serde_json::json!({"address": address.map(|a| a.to_string()), "key": list::key_of(account)?.to_string()});
            println!("{json}");
            return Ok(());
        }
        Cmd::StateRoot { file, eth_rpc } => {
            stateroot::cmd(file, eth_rpc.as_deref()).await?;
            return Ok(());
        }
        Cmd::Proof { account, list, expect_sha256, zkp_calldata, escrow, eth_rpc } => {
            let onchain = eth_rpc.as_deref().zip(escrow.as_deref());
            merkle::proof_cmd(account, list, expect_sha256.as_deref(), zkp_calldata.as_deref(), onchain).await?;
            None
        }
        Cmd::All => {
            // the checkpoint's state root is checked before any stage reads the checkpoint
            c.checkpoint()?;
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
