//! The Merkle tree of L1Escrow (contracts/src/L1Escrow_v1.sol), built in two levels so that a holder can compute
//! their proof from two small static files instead of the whole list:
//!
//! - **Leaf:** keccak256(keccak256(abi.encode(key, amount))), OpenZeppelin's standard double hash.
//! - **Shards:** 4,096, one per 3-hex-digit prefix of the key (its first 12 bits). A shard's leaves are ordered by key;
//!   its root is a tree over them with sorted-pair hashing, an odd node at the end of a level moving up unchanged. An
//!   empty shard's root is zero.
//! - **Top:** the root is a tree over the 4,096 shard roots in prefix order (12 levels, sorted-pair hashing).
//!
//! A proof is the path inside the shard followed by the 12 hashes above it, so OpenZeppelin's `MerkleProof` verifies
//! it as one path. Files of the `merkle` stage: `shards/<prefix>.csv` (the shard's rows of the list, in key order),
//! `top.txt` (the 4,096 shard roots, one per line) and `root.json`.
//!
//! The holders' tools: `fetch` downloads those published files; `verify` recomputes the root from them offline and
//! compares it with `top.txt`, `root.json` and, optionally, the escrow's; `proof` gives an account's proof from them
//! (or from the list itself).

use crate::{abi, list, rpc::Rpc};
use alloy::dyn_abi::DynSolValue;
use alloy::primitives::{keccak256, Address, B256, U256};
use anyhow::{bail, ensure, Context, Result};
use futures::{StreamExt, TryStreamExt};
use std::{io::Write, path::Path, time::Duration};

pub const SHARDS: usize = 4096;

pub fn shard_of(key: &B256) -> usize {
    ((key[0] as usize) << 4) | (key[1] >> 4) as usize
}

pub fn leaf(key: &B256, amount: &U256) -> B256 {
    let mut enc = [0u8; 64];
    enc[..32].copy_from_slice(key.as_slice());
    enc[32..].copy_from_slice(&amount.to_be_bytes::<32>());
    keccak256(keccak256(enc))
}

fn pair(a: &B256, b: &B256) -> B256 {
    let (lo, hi) = if a <= b { (a, b) } else { (b, a) };
    let mut enc = [0u8; 64];
    enc[..32].copy_from_slice(lo.as_slice());
    enc[32..].copy_from_slice(hi.as_slice());
    keccak256(enc)
}

fn up(level: &[B256]) -> Vec<B256> {
    level.chunks(2).map(|c| if c.len() == 2 { pair(&c[0], &c[1]) } else { c[0] }).collect()
}

/// The root of a tree over `leaves`; zero for none.
pub fn root_of(leaves: &[B256]) -> B256 {
    if leaves.is_empty() {
        return B256::ZERO;
    }
    let mut level = leaves.to_vec();
    while level.len() > 1 {
        level = up(&level);
    }
    level[0]
}

/// The sibling path of `leaves[index]`.
pub fn path_of(leaves: &[B256], mut index: usize) -> Vec<B256> {
    let mut path = Vec::new();
    let mut level = leaves.to_vec();
    while level.len() > 1 {
        if let Some(sibling) = level.get(index ^ 1) {
            path.push(*sibling);
        }
        level = up(&level);
        index /= 2;
    }
    path
}

/// OpenZeppelin's `MerkleProof.verify`: hashes the leaf up the path with sorted pairs.
pub fn verify(proof: &[B256], root: &B256, leaf: &B256) -> bool {
    proof.iter().fold(*leaf, |h, p| pair(&h, p)) == *root
}

pub struct Tree {
    /// per shard: (key, amount) ordered by key
    pub shards: Vec<Vec<(B256, U256)>>,
    pub shard_roots: Vec<B256>,
    pub root: B256,
    pub total: U256,
    pub entries: usize,
}

impl Tree {
    /// Refuses an empty list and zero amounts: L1Escrow treats a zero leaf amount as "not in the list".
    pub fn build(entries: &[list::Entry]) -> Result<Tree> {
        ensure!(!entries.is_empty(), "empty migration list");
        let mut shards = vec![Vec::new(); SHARDS];
        for e in entries {
            ensure!(!e.amount.is_zero(), "zero amount for key {}", e.key);
            shards[shard_of(&e.key)].push((e.key, e.amount));
        }
        for s in &mut shards {
            s.sort_by(|a, b| a.0.cmp(&b.0));
        }
        let shard_roots: Vec<B256> = shards.iter().map(|s| root_of(&shard_leaves(s))).collect();
        Ok(Tree { root: root_of(&shard_roots), total: list::total(entries)?, entries: entries.len(), shards, shard_roots })
    }

    /// The amount and proof of a key, or None if the list does not hold it.
    pub fn proof(&self, key: &B256) -> Option<(U256, Vec<B256>)> {
        let shard = shard_of(key);
        Some((self.shards[shard].iter().find(|(k, _)| k == key)?.1, self.proof_in(shard, key)?))
    }

    fn proof_in(&self, shard: usize, key: &B256) -> Option<Vec<B256>> {
        let rows = &self.shards[shard];
        let index = rows.iter().position(|(k, _)| k == key)?;
        let mut proof = path_of(&shard_leaves(rows), index);
        proof.extend(path_of(&self.shard_roots, shard));
        Some(proof)
    }
}

fn shard_leaves(rows: &[(B256, U256)]) -> Vec<B256> {
    rows.iter().map(|(k, a)| leaf(k, a)).collect()
}

fn root_json(tree: &Tree, list_sha256: Option<&str>) -> serde_json::Value {
    let mut out = serde_json::json!({
        "root": tree.root.to_string(),
        "total": tree.total.to_string(),
        "entries": tree.entries,
        "shards": SHARDS,
    });
    if let Some(sha) = list_sha256 {
        out["listSha256"] = sha.into();
    }
    out
}

/// The tree of a list's published files (`DIR/shards/<prefix>.csv`, as `merkle` writes them), built the way the
/// claim page builds a shard: from the file's rows in file order. Every one of the 4,096 files must exist (an empty
/// shard is an empty file) and hold only 32-byte keys of its own prefix, in strictly ascending order, with non-zero
/// amounts.
pub fn read_shards(dir: &Path) -> Result<Tree> {
    let mut entries = Vec::new();
    for i in 0..SHARDS {
        let path = dir.join("shards").join(format!("{i:03x}.csv"));
        let text = std::fs::read_to_string(&path).with_context(|| format!("reading {}", path.display()))?;
        for line in text.lines().filter(|l| !l.trim().is_empty()) {
            let key = line.split(',').next().unwrap_or_default().trim();
            ensure!(key.len() == 66, "{}: {key} is not a 32-byte key", path.display());
        }
        let rows = list::parse(&text).with_context(|| path.display().to_string())?;
        for (n, e) in rows.iter().enumerate() {
            ensure!(shard_of(&e.key) == i, "{}: key {} belongs to shard {:03x}", path.display(), e.key, shard_of(&e.key));
            ensure!(n == 0 || rows[n - 1].key < e.key, "{}: key {} is out of order", path.display(), e.key);
        }
        entries.extend(rows);
    }
    Tree::build(&entries)
}

/// The `verify` tool, offline: recomputes the root from a list's published files and compares the shard roots with
/// `top.txt` (what the claim page proves against) and the root, total and entries with `root.json`, where those
/// files are present; with an Ethereum RPC and the escrow's address, also the root with the escrow's and the total
/// with the one the escrow's root was set with. Prints the result and fails on any difference.
pub async fn verify_cmd(dir: &Path, escrow: Option<(&str, &str)>) -> Result<()> {
    let tree = read_shards(dir)?;
    let mut out = root_json(&tree, None);
    let mut differs = Vec::new();
    let top_path = dir.join("top.txt");
    if top_path.exists() {
        let text = std::fs::read_to_string(&top_path)?;
        let top: Vec<B256> = text.lines().map(|l| l.trim().parse::<B256>()).collect::<Result<_, _>>().context("top.txt")?;
        ensure!(top.len() == SHARDS, "top.txt has {} shard roots, expected {SHARDS}", top.len());
        let bad: Vec<String> = (0..SHARDS).filter(|&i| top[i] != tree.shard_roots[i]).map(|i| format!("{i:03x}")).collect();
        out["topMatches"] = bad.is_empty().into();
        if !bad.is_empty() {
            out["topMismatchedShards"] = bad.into();
            differs.push("top.txt");
        }
    } else {
        eprintln!("no top.txt in {}: not compared", dir.display());
    }
    let root_path = dir.join("root.json");
    if root_path.exists() {
        let published: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(&root_path)?).context("root.json")?;
        let matches = ["root", "total", "entries"].iter().all(|k| published.get(*k) == out.get(*k));
        out["rootJsonMatches"] = matches.into();
        if !matches {
            differs.push("root.json");
        }
    } else {
        eprintln!("no root.json in {}: not compared", dir.display());
    }
    if let Some((url, escrow)) = escrow {
        let rpc = Rpc::new(url, 0, 1)?;
        let onchain = escrow_root(&rpc, escrow).await?;
        out["escrowRoot"] = onchain.to_string().into();
        out["rootMatches"] = (onchain == tree.root).into();
        if onchain != tree.root {
            differs.push("the escrow's root");
        } else {
            // the escrow checks neither the root nor the total against the list; its `outstanding` starts at that
            // total but moves with every claim and correction, so the total is read from where it was set
            let total = escrow_root_total(&rpc, escrow, &onchain).await?;
            out["escrowTotal"] = total.to_string().into();
            out["totalMatches"] = (total == tree.total).into();
            if total != tree.total {
                differs.push("the total the escrow's root was set with");
            }
        }
    }
    println!("{}", serde_json::to_string_pretty(&out)?);
    ensure!(differs.is_empty(), "the root and total recomputed from the shards differ from {}", differs.join(", "));
    Ok(())
}

/// The `fetch` tool: downloads a list's published files from `url` (where `merkle`'s output was uploaded) into
/// `dir`: `top.txt`, the 4,096 shards, the 4,096 components files if they are published, and `root.json` if it is.
/// The only step that needs the network; `verify` and `proof` then read the files offline. Run again after a
/// failed download, it keeps the files `dir` already holds of the same list (the same `top.txt`) and downloads the
/// rest; files of another list are downloaded again.
pub async fn fetch_cmd(url: &str, dir: &Path) -> Result<()> {
    let base = url.trim_end_matches('/');
    let client = reqwest::Client::builder().timeout(Duration::from_secs(60)).build()?;
    let (client, pause) = (&client, &std::sync::Mutex::new(tokio::time::Instant::now()));
    let get = |file: &str| {
        let url = format!("{base}/{file}");
        async move { download(client, pause, &url).await }
    };
    const AGAIN: &str = "a download failed: run the same command again, it keeps the files already downloaded";
    let top = get("top.txt").await.context(AGAIN)?.with_context(|| format!("{base}/top.txt: not found"))?;
    let resume = std::fs::read(dir.join("top.txt")).is_ok_and(|old| old == top);
    let components = get("components/000.csv").await.context(AGAIN)?.is_some();
    std::fs::create_dir_all(dir.join("shards"))?;
    if components {
        std::fs::create_dir_all(dir.join("components"))?;
    }
    write_atomically(&dir.join("top.txt"), &top)?;
    let mut files: Vec<String> = (0..SHARDS).map(|i| format!("shards/{i:03x}.csv")).collect();
    if components {
        files.extend((0..SHARDS).map(|i| format!("components/{i:03x}.csv")));
    }
    let (kept, files): (Vec<String>, Vec<String>) = files.into_iter().partition(|f| resume && dir.join(f).is_file());
    futures::stream::iter(files)
        .map(|file| async move {
            let body = get(&file).await?.with_context(|| format!("{base}/{file}: not found"))?;
            write_atomically(&dir.join(&file), &body)
        })
        .buffer_unordered(16)
        .try_collect::<Vec<()>>()
        .await
        .context(AGAIN)?;
    match get("root.json").await.context(AGAIN)? {
        Some(body) => write_atomically(&dir.join("root.json"), &body)?,
        None => eprintln!("{base}/root.json is not published"),
    }
    let components = if components { format!("{SHARDS} components files, ") } else { eprintln!("{base}/components is not published"); String::new() };
    let kept = if kept.is_empty() { String::new() } else { format!(" ({} of them already there)", kept.len()) };
    eprintln!("{SHARDS} shards, {components}top.txt -> {}{kept}; check them offline: zil-snapshot verify {}", dir.display(), dir.display());
    Ok(())
}

/// A file's body, or None if the server has no such file (404). Retries timeouts, 429 and server errors for about
/// four minutes, waiting 1, 2, 4, … up to 60 seconds between attempts, or longer if a 429's or 503's Retry-After
/// asks (at most a minute).
/// A refusal pauses every download until `pause`, so that the server sees no requests while it refuses them.
async fn download(client: &reqwest::Client, pause: &std::sync::Mutex<tokio::time::Instant>, url: &str) -> Result<Option<Vec<u8>>> {
    const ATTEMPTS: u32 = 10;
    let mut attempt = 0u32;
    loop {
        let until = *pause.lock().unwrap();
        tokio::time::sleep_until(until).await;
        let mut wait = Duration::from_secs((1u64 << attempt).min(60));
        let retry = match client.get(url).send().await {
            Ok(r) if r.status() == reqwest::StatusCode::NOT_FOUND => return Ok(None),
            Ok(r) if r.status().is_success() => match r.bytes().await {
                Ok(body) => return Ok(Some(body.to_vec())),
                Err(e) => format!("{url}: {e}"),
            },
            Ok(r) if r.status().is_server_error() || r.status() == reqwest::StatusCode::TOO_MANY_REQUESTS => {
                let after = r.headers().get(reqwest::header::RETRY_AFTER).and_then(|v| v.to_str().ok()?.trim().parse::<u64>().ok());
                // never shorter than the backoff: GitHub Pages refuses with `Retry-After: 0`
                if let Some(s) = after {
                    wait = wait.max(Duration::from_secs(s.min(60)));
                }
                format!("{url}: HTTP {}", r.status())
            }
            Ok(r) => bail!("{url}: HTTP {}", r.status()),
            Err(e) => format!("{url}: {e}"),
        };
        attempt += 1;
        ensure!(attempt < ATTEMPTS, "{retry} (after {attempt} attempts)");
        let mut until = pause.lock().unwrap();
        *until = (*until).max(tokio::time::Instant::now() + wait);
    }
}

fn write_atomically(path: &Path, body: &[u8]) -> Result<()> {
    let tmp = path.with_extension("part");
    std::fs::write(&tmp, body).with_context(|| format!("writing {}", tmp.display()))?;
    std::fs::rename(&tmp, path)?;
    Ok(())
}

/// The `merkle` stage: shards, top file and root of a migration list. Prints the root and the total.
pub fn merkle_cmd(csv: &Path, dir: &Path, components: Option<&Path>) -> Result<()> {
    let list_sha256 = crate::sha256_file(csv)?;
    let tree = Tree::build(&list::read(csv)?)?;
    let shards = dir.join("shards");
    std::fs::create_dir_all(&shards)?;
    for (i, rows) in tree.shards.iter().enumerate() {
        let mut f = std::io::BufWriter::new(std::fs::File::create(shards.join(format!("{i:03x}.csv")))?);
        for (k, a) in rows {
            writeln!(f, "{k},{a}")?;
        }
        f.flush()?;
    }
    let mut top = std::io::BufWriter::new(std::fs::File::create(dir.join("top.txt"))?);
    for r in &tree.shard_roots {
        writeln!(top, "{r}")?;
    }
    top.flush()?;
    std::fs::write(dir.join("root.json"), serde_json::to_string_pretty(&root_json(&tree, Some(&list_sha256)))? + "\n")?;
    println!("root {} total {} entries {}", tree.root, tree.total, tree.entries);
    eprintln!("{SHARDS} shards, top.txt, root.json -> {}", dir.display());
    if let Some(path) = components {
        let text = std::fs::read_to_string(path).with_context(|| format!("reading {}", path.display()))?;
        let rows = breakdowns(&tree, &text)?;
        let n: usize = rows.iter().map(Vec::len).sum();
        write_breakdowns(dir, &rows)?;
        eprintln!("{n} breakdowns in {SHARDS} components files -> {}", dir.join("components").display());
    }
    Ok(())
}

/// The breakdown columns of `components.tsv`, in its order; the published `components/<prefix>.csv` rows are
/// `key,` followed by these amounts in wei.
pub const BREAKDOWN: [&str; 7] = ["balance", "stake", "unbonding", "rewards", "commission", "lst_value", "escrow"];

/// A shard's breakdowns: (key, the amounts in [BREAKDOWN] order), in key order.
pub type ShardBreakdowns = Vec<(B256, [u128; 7])>;

/// The breakdowns to publish, by shard: every row of `components.tsv` that is more than a balance, keyed like the
/// list (no address). Each row's parts must add up to its total, and the total must be the key's amount in the list;
/// a row whose key is not in the list (e.g. removed after the compilation) is left out.
pub fn breakdowns(tree: &Tree, components_tsv: &str) -> Result<Vec<ShardBreakdowns>> {
    let amounts: std::collections::HashMap<B256, U256> = tree.shards.iter().flatten().copied().collect();
    let mut out = vec![Vec::new(); SHARDS];
    let mut lines = components_tsv.lines();
    let header: Vec<&str> = lines.next().context("components.tsv is empty")?.split('\t').collect();
    ensure!(header.len() == 10 && header[2..9] == BREAKDOWN && header[0] == "key" && header[9] == "total",
        "components.tsv: unexpected header {header:?}");
    for (i, line) in lines.enumerate() {
        if line.trim().is_empty() {
            continue;
        }
        let f: Vec<&str> = line.split('\t').collect();
        ensure!(f.len() == 10, "components.tsv line {}: {} fields, expected 10", i + 2, f.len());
        let key: B256 = f[0].parse().with_context(|| format!("components.tsv line {}: key", i + 2))?;
        let mut parts = [0u128; 7];
        for (c, v) in parts.iter_mut().enumerate() {
            *v = f[2 + c].parse().with_context(|| format!("components.tsv line {}: {}", i + 2, BREAKDOWN[c]))?;
        }
        let total: u128 = f[9].parse().with_context(|| format!("components.tsv line {}: total", i + 2))?;
        let sum = parts.iter().try_fold(0u128, |a, v| a.checked_add(*v)).context("components.tsv: overflow")?;
        ensure!(sum == total, "components.tsv line {}: the parts add up to {sum}, not {total}", i + 2);
        if parts[1..].iter().all(|v| *v == 0) {
            continue; // a balance only: the total says it all
        }
        let Some(amount) = amounts.get(&key) else { continue };
        ensure!(*amount == U256::from(total), "components.tsv line {}: total {total}, but the list has {amount}", i + 2);
        out[shard_of(&key)].push((key, parts));
    }
    for s in &mut out {
        s.sort_unstable_by_key(|(k, _)| *k);
    }
    Ok(out)
}

/// Writes `DIR/components/<prefix>.csv` for every shard, empty where no entry has a breakdown, so a reader can
/// always open its account's file.
fn write_breakdowns(dir: &Path, rows: &[ShardBreakdowns]) -> Result<()> {
    let d = dir.join("components");
    std::fs::create_dir_all(&d)?;
    for (i, shard) in rows.iter().enumerate() {
        let mut f = std::io::BufWriter::new(std::fs::File::create(d.join(format!("{i:03x}.csv")))?);
        for (k, parts) in shard {
            let cols: Vec<String> = parts.iter().map(u128::to_string).collect();
            writeln!(f, "{k},{}", cols.join(","))?;
        }
        f.flush()?;
    }
    Ok(())
}

/// The calldata the ZKP app produces, `claim(uint256[2] pA, uint256[2][2] pB, uint256[2] pC,
/// uint256[4] pubSignals)`: its 12 words in order; pubSignals are [oldAddress, newAddress, domain, isHardened].
pub fn parse_zkp_calldata(calldata: &str) -> Result<[U256; 12]> {
    let bytes = abi::unhex(calldata.trim())?;
    let sig = "claim(uint256[2],uint256[2][2],uint256[2],uint256[4])";
    ensure!(bytes.len() == 4 + 12 * 32, "the ZKP app's calldata is {} bytes, expected {}", bytes.len(), 4 + 12 * 32);
    ensure!(bytes[..4] == abi::sel(sig), "the ZKP app's calldata does not call {sig}");
    Ok(std::array::from_fn(|i| U256::from_be_slice(&bytes[4 + 32 * i..4 + 32 * (i + 1)])))
}

fn word_address(word: &U256, what: &str) -> Result<Address> {
    let bytes = word.to_be_bytes::<32>();
    ensure!(bytes[..12].iter().all(|b| *b == 0), "the ZKP app's {what} is not an address");
    Ok(Address::from_slice(&bytes[12..]))
}

/// L1Escrow's ZK claim: the ZKP app's arguments followed by the legacy account's leaf amount and Merkle proof,
/// `claim(uint256[2],uint256[2][2],uint256[2],uint256[4],uint256,bytes32[])`.
pub fn zk_claim_calldata(words: &[U256; 12], amount: U256, proof: &[B256]) -> String {
    let uints = |ws: &[U256]| DynSolValue::FixedArray(ws.iter().map(|w| DynSolValue::Uint(*w, 256)).collect());
    abi::calldata(
        "claim(uint256[2],uint256[2][2],uint256[2],uint256[4],uint256,bytes32[])",
        &[
            uints(&words[0..2]),
            DynSolValue::FixedArray(vec![uints(&words[2..4]), uints(&words[4..6])]),
            uints(&words[6..8]),
            uints(&words[8..12]),
            DynSolValue::Uint(amount, 256),
            DynSolValue::Array(proof.iter().map(|p| DynSolValue::FixedBytes(*p, 32)).collect()),
        ],
    )
}

/// The `proof` tool: rebuilds the whole tree from the list (a CSV file) or from its published files (a directory, as
/// `fetch` writes it) and prints an account's entitlement, its proof and the calldata of a direct claim. With the
/// ZKP app's calldata of a legacy account (`zkp_calldata`), whose account it must be, it prints the calldata of the
/// escrow's ZK claim instead, which pays the destination in the proof and anyone can submit. With an Ethereum RPC and
/// the escrow's address it also compares the root (and the proof's domain) with the escrow's, reports the key's
/// override, which replaces the leaf once the account has claimed or was corrected, and whether the escrow has paid the
/// proof already (it pays a proof's public inputs once).
pub async fn proof_cmd(
    account: &str,
    list_path: &Path,
    expect_sha256: Option<&str>,
    zkp_calldata: Option<&str>,
    escrow: Option<(&str, &str)>,
) -> Result<()> {
    let key = list::key_of(account)?;
    let zkp = zkp_calldata.map(parse_zkp_calldata).transpose()?;
    if let Some(words) = &zkp {
        let legacy = word_address(&words[8], "oldAddress")?;
        ensure!(keccak256(legacy) == key, "the ZKP app's calldata is for {legacy}, not {account}");
    }
    let (tree, list_sha256) = if list_path.is_dir() {
        ensure!(expect_sha256.is_none(), "--expect-sha256 checks a list file, not a directory of shards");
        (read_shards(list_path)?, None)
    } else {
        let list_sha256 = crate::sha256_file(list_path)?;
        if let Some(expected) = expect_sha256 {
            ensure!(list_sha256 == expected.trim().trim_start_matches("0x").to_lowercase(), "{}: SHA-256 {list_sha256}, expected {expected}", list_path.display());
        }
        (Tree::build(&list::read(list_path)?)?, Some(list_sha256))
    };
    let mut out = root_json(&tree, list_sha256.as_deref());
    out["key"] = key.to_string().into();
    match tree.proof(&key) {
        Some((amount, proof)) => {
            ensure!(verify(&proof, &tree.root, &leaf(&key, &amount)), "internal error: the proof does not verify");
            out["amount"] = amount.to_string().into();
            match &zkp {
                Some(words) => out["zkClaimCalldata"] = zk_claim_calldata(words, amount, &proof).into(),
                None => {
                    out["directClaimCalldata"] = abi::calldata(
                        "claim(uint256,bytes32[])",
                        &[DynSolValue::Uint(amount, 256), DynSolValue::Array(proof.iter().map(|p| DynSolValue::FixedBytes(*p, 32)).collect())],
                    )
                    .into()
                }
            }
            out["proof"] = proof.iter().map(|p| p.to_string()).collect::<Vec<_>>().into();
        }
        None => out["amount"] = "0".into(),
    }
    if let Some(words) = &zkp {
        out["destination"] = word_address(&words[9], "newAddress")?.to_string().into();
        out["zkDomain"] = words[10].to_string().into();
    }
    if let Some((url, escrow)) = escrow {
        // the shared client: request timeout and retries on transient errors, as the compile stages use
        let rpc = &Rpc::new(url, 0, 1)?;
        let onchain = escrow_root(rpc, escrow).await?;
        out["escrowRoot"] = onchain.to_string().into();
        out["rootMatches"] = (onchain == tree.root).into();
        let r = abi::unhex(&eth_call(rpc, escrow, &abi::calldata("overrideOf(bytes32)", &[DynSolValue::FixedBytes(key, 32)])).await?)?;
        ensure!(r.len() == 64, "overrideOf returned {} bytes", r.len());
        let set = r[63] != 0;
        out["override"] = if set { U256::from_be_slice(&r[..32]).to_string().into() } else { serde_json::Value::Null };
        if let Some(words) = &zkp {
            let domain = abi::unhex(&eth_call(rpc, escrow, &abi::calldata("DOMAIN()", &[])).await?)?;
            ensure!(domain.len() == 32, "DOMAIN() returned {} bytes", domain.len());
            out["zkDomainMatches"] = (U256::from_be_slice(&domain) == words[10]).into();
            let signals = DynSolValue::FixedArray(words[8..12].iter().map(|w| DynSolValue::Uint(*w, 256)).collect());
            let paid = abi::unhex(&eth_call(rpc, escrow, &abi::calldata("proofPaid(uint256[4])", &[signals])).await?)?;
            ensure!(paid.len() == 32, "proofPaid returned {} bytes", paid.len());
            out["proofPaid"] = (paid[31] != 0).into();
        }
    }
    println!("{}", serde_json::to_string_pretty(&out)?);
    if out.get("rootMatches") == Some(&false.into()) {
        bail!("the escrow's root differs from the list's");
    }
    if out.get("zkDomainMatches") == Some(&false.into()) {
        bail!("the ZK proof's domain is not the escrow's DOMAIN: the claim would revert");
    }
    if out.get("proofPaid") == Some(&true.into()) {
        bail!("the escrow has paid this proof already: its claim would revert (ProofAlreadyPaid); a correction of an account that has claimed is claimed with a new proof from the ZKP app, for another destination");
    }
    Ok(())
}

async fn escrow_root(rpc: &Rpc, escrow: &str) -> Result<B256> {
    let root = abi::unhex(&eth_call(rpc, escrow, &abi::calldata("root()", &[])).await?)?;
    ensure!(root.len() == 32, "{escrow} returned {} bytes for root(): is it the escrow?", root.len());
    Ok(B256::from_slice(&root))
}

/// The total the escrow's root was set with: `total` of its `RootSet(address sender, bytes32 root, uint256 total)`
/// event, which `setRoot` emits. The event is searched from the latest block backwards, first in one query; a
/// provider that refuses a query (most limit the block range) is asked for half the range until it answers.
async fn escrow_root_total(rpc: &Rpc, escrow: &str, root: &B256) -> Result<U256> {
    let latest = rpc.call("eth_blockNumber", serde_json::json!([])).await.context("eth_blockNumber")?;
    let latest = u64::from_str_radix(latest.as_str().unwrap_or_default().trim_start_matches("0x"), 16).context("eth_blockNumber")?;
    let (mut to, mut span) = (latest, latest + 1);
    loop {
        let from = to + 1 - span.min(to + 1);
        let filter = serde_json::json!([{
            "address": escrow, "topics": [abi::topic("RootSet(address,bytes32,uint256)")],
            "fromBlock": format!("{from:#x}"), "toBlock": format!("{to:#x}"),
        }]);
        match rpc.call("eth_getLogs", filter).await {
            Ok(logs) => {
                let logs = logs.as_array().with_context(|| format!("eth_getLogs: no list of logs in {logs}"))?;
                // the root in force is the last one set
                if let Some(log) = logs.iter().rfind(|l| l.get("removed").and_then(|r| r.as_bool()) != Some(true)) {
                    let data = abi::unhex(log.get("data").and_then(|d| d.as_str()).unwrap_or_default())?;
                    ensure!(data.len() == 96, "{escrow}'s RootSet event has {} bytes of data, expected 96", data.len());
                    ensure!(data[32..64] == root[..], "{escrow}'s last RootSet event sets another root than the escrow holds");
                    return Ok(U256::from_be_slice(&data[64..]));
                }
                ensure!(from > 0, "{escrow} holds a root but emitted no RootSet event: is it the escrow?");
                to = from - 1;
            }
            Err(err) => {
                ensure!(span > 1, "eth_getLogs for {escrow}'s RootSet event, blocks {from} to {to}: {err}");
                span = span.min(to + 1) / 2;
            }
        }
    }
}

async fn eth_call(rpc: &Rpc, to: &str, data: &str) -> Result<String> {
    let res = rpc.call("eth_call", serde_json::json!([{"to": to, "data": data}, "latest"])).await.with_context(|| format!("eth_call {to}"))?;
    res.as_str().map(str::to_string).with_context(|| format!("eth_call {to}: no result in {res}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::str::FromStr;

    fn entries(rows: &[(&str, u64)]) -> Vec<list::Entry> {
        rows.iter().map(|(a, n)| list::Entry { key: list::key_of(a).unwrap(), amount: U256::from(*n) }).collect()
    }

    #[test]
    fn every_proof_verifies_and_shards_split_by_prefix() {
        // keys sharing a prefix land in one shard (several leaves, an odd count), the others alone
        let rows: Vec<(String, u64)> = (0..7u64)
            .map(|i| (format!("0xabc{i:061x}"), 10 + i))
            .chain((1..=40u64).map(|i| (format!("0x{:040x}", i * 7919), i)))
            .collect();
        let rows: Vec<(&str, u64)> = rows.iter().map(|(a, n)| (a.as_str(), *n)).collect();
        let list = entries(&rows);
        let tree = Tree::build(&list).unwrap();
        assert_eq!(tree.shards[0xabc].len(), 7);
        for e in &list {
            let (amount, proof) = tree.proof(&e.key).unwrap();
            assert_eq!(amount, e.amount);
            assert!(verify(&proof, &tree.root, &leaf(&e.key, &amount)));
            assert!(!verify(&proof, &tree.root, &leaf(&e.key, &(amount + U256::from(1)))));
        }
        assert!(tree.proof(&B256::from_str(&format!("0x{:064x}", 1)).unwrap()).is_none());
        assert_eq!(tree.total, U256::from((10..17).sum::<u64>() + (1..=40).sum::<u64>()));
    }

    #[test]
    fn a_shard_file_and_the_top_file_give_the_proof() {
        let list = entries(&[("0x00000000000000000000000000000000000000aa", 5), ("0x00000000000000000000000000000000000000bb", 6)]);
        let tree = Tree::build(&list).unwrap();
        let key = list[1].key;
        let shard = shard_of(&key);
        // what a claim page does: the shard's rows (already in key order) and the 4,096 shard roots
        let rows = &tree.shards[shard];
        let index = rows.iter().position(|(k, _)| *k == key).unwrap();
        let mut proof = path_of(&shard_leaves(rows), index);
        proof.extend(path_of(&tree.shard_roots, shard));
        assert_eq!(proof.len() - path_of(&shard_leaves(rows), index).len(), 12);
        assert!(verify(&proof, &tree.root, &leaf(&key, &U256::from(6))));
        assert_eq!(Some((U256::from(6), proof)), tree.proof(&key));
    }

    #[test]
    fn breakdowns_keep_more_than_a_balance_and_must_match_the_list() {
        let list = entries(&[("0x1111111111111111111111111111111111111111", 10), ("0x2222222222222222222222222222222222222222", 7)]);
        let tree = Tree::build(&list).unwrap();
        let (k1, k2) = (list[0].key, list[1].key);
        let header = "key\taddress\tbalance\tstake\tunbonding\trewards\tcommission\tlst_value\tescrow\ttotal";
        let tsv = format!("{header}\n{k1}\t0x11\t4\t3\t0\t2\t0\t0\t1\t10\n{k2}\t\t7\t0\t0\t0\t0\t0\t0\t7\n");
        let rows = breakdowns(&tree, &tsv).unwrap();
        let all: Vec<_> = rows.iter().flatten().collect();
        // the balance-only entry is left out
        assert_eq!(all, vec![&(k1, [4, 3, 0, 2, 0, 0, 1])]);
        assert_eq!(rows[shard_of(&k1)].len(), 1);

        // parts that do not add up, and a total that differs from the list, are refused
        let bad_sum = format!("{header}\n{k1}\t\t4\t3\t0\t2\t0\t0\t2\t10\n");
        assert!(breakdowns(&tree, &bad_sum).is_err());
        let bad_total = format!("{header}\n{k1}\t\t4\t3\t0\t2\t0\t0\t2\t11\n");
        assert!(breakdowns(&tree, &bad_total).is_err());
    }

    #[test]
    fn refuses_zero_amounts_and_empty_lists() {
        assert!(Tree::build(&[]).is_err());
        assert!(Tree::build(&entries(&[("0x00000000000000000000000000000000000000aa", 0)])).is_err());
    }

    fn tmp(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("zil-snapshot-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// A list with keys sharing a shard, written by `merkle` into a fresh directory; returns the directory and tree.
    fn published(name: &str) -> (std::path::PathBuf, Tree) {
        let dir = tmp(name);
        let rows: String = (0..5u64)
            .map(|i| format!("0xabc{i:061x},{}\n", 100 + i))
            .chain((1..=30u64).map(|i| format!("0x{:040x},{i}\n", i * 7919)))
            .collect();
        std::fs::write(dir.join("list.csv"), rows).unwrap();
        merkle_cmd(&dir.join("list.csv"), &dir.join("out"), None).unwrap();
        let tree = Tree::build(&list::read(&dir.join("list.csv")).unwrap()).unwrap();
        (dir.join("out"), tree)
    }

    #[tokio::test]
    async fn the_published_files_give_back_the_lists_root() {
        let (dir, tree) = published("roundtrip");
        let read = read_shards(&dir).unwrap();
        assert_eq!((read.root, read.total, read.entries), (tree.root, tree.total, tree.entries));
        assert_eq!(read.shard_roots, tree.shard_roots);
        verify_cmd(&dir, None).await.unwrap();
        // the proof from the published files is the proof from the list
        let key = list::key_of(&format!("0xabc{:061x}", 3)).unwrap();
        assert_eq!(read.proof(&key), tree.proof(&key));
    }

    #[tokio::test]
    async fn verify_refuses_files_that_do_not_give_the_published_root() {
        let shard = |dir: &Path| dir.join("shards/abc.csv");
        // an amount changed in a shard: its root differs from top.txt and the root from root.json
        let (dir, _) = published("tampered");
        let text = std::fs::read_to_string(shard(&dir)).unwrap().replacen(",100", ",101", 1);
        std::fs::write(shard(&dir), text).unwrap();
        let err = verify_cmd(&dir, None).await.unwrap_err().to_string();
        assert!(err.contains("top.txt") && err.contains("root.json"), "{err}");
        // a row in another prefix's shard, rows out of order, an address instead of a key, a missing shard
        let (dir, _) = published("misplaced");
        let row = std::fs::read_to_string(shard(&dir)).unwrap().lines().next().unwrap().to_string();
        std::fs::write(dir.join("shards/000.csv"), format!("{row}\n")).unwrap();
        assert!(read_shards(&dir).err().unwrap().to_string().contains("belongs to shard abc"));
        let (dir, _) = published("unordered");
        let mut rows: Vec<String> = std::fs::read_to_string(shard(&dir)).unwrap().lines().map(str::to_string).collect();
        rows.swap(0, 1);
        std::fs::write(shard(&dir), rows.join("\n")).unwrap();
        assert!(read_shards(&dir).err().unwrap().to_string().contains("out of order"));
        let (dir, _) = published("address");
        std::fs::write(shard(&dir), "0x00000000000000000000000000000000000000aa,5\n").unwrap();
        assert!(read_shards(&dir).err().unwrap().to_string().contains("not a 32-byte key"));
        let (dir, _) = published("missing");
        std::fs::remove_file(shard(&dir)).unwrap();
        assert!(read_shards(&dir).is_err());
    }

    // the ZKP app's proof of the contract tests (SOURCE's seed phrase holder sends to DESTINATION, domain 32769), and
    // L1Escrow's ZK claim of it with leaf amount 1000 and proof [0x01.., 0x02..], encoded by Foundry's cast (the same
    // constants as app/test/escrow_test.dart)
    const ZKP_APP_CALLDATA: &str = "0xcf1c94611e8b379dcd92526ee5767559eb18f482301b6a452181580444666c4f203cae582751a05cd8a7b18e32de7f7966e87e22bd05f8d10ad3a57205a3516a6141aaea183bec4c43763668c7b0534ab3e41a2b05f0bc2edf34bcdb267b76f41ee254050c03797d6dbb4b2a62c985010e0509d7b13032d956092cc5ec068e2a682ad4f112028efa8be2e1537a79ea1de92e1abdb0e44a0c61804b4a296f2e4852eba046086bea21af1019b8952ba49f3d7fdef859266a91fab11d750b72c6e8e79252671d22394c2d7511eb60ff7f58f73665278d971f093fa847ee09a5a4af5a01e4ab131e567bc398131d10f912f1fd12561ea8ed8dd14854ebbba58b05119e8800d20000000000000000000000004d69cbf7cda2e4e47513afe79a19f4dd3949fa1300000000000000000000000038467f10a56226e8147bd5c8977cefc61a027b0700000000000000000000000000000000000000000000000000000000000080010000000000000000000000000000000000000000000000000000000000000001";
    const ZK_CLAIM: &str = "0xdbe45fa31e8b379dcd92526ee5767559eb18f482301b6a452181580444666c4f203cae582751a05cd8a7b18e32de7f7966e87e22bd05f8d10ad3a57205a3516a6141aaea183bec4c43763668c7b0534ab3e41a2b05f0bc2edf34bcdb267b76f41ee254050c03797d6dbb4b2a62c985010e0509d7b13032d956092cc5ec068e2a682ad4f112028efa8be2e1537a79ea1de92e1abdb0e44a0c61804b4a296f2e4852eba046086bea21af1019b8952ba49f3d7fdef859266a91fab11d750b72c6e8e79252671d22394c2d7511eb60ff7f58f73665278d971f093fa847ee09a5a4af5a01e4ab131e567bc398131d10f912f1fd12561ea8ed8dd14854ebbba58b05119e8800d20000000000000000000000004d69cbf7cda2e4e47513afe79a19f4dd3949fa1300000000000000000000000038467f10a56226e8147bd5c8977cefc61a027b070000000000000000000000000000000000000000000000000000000000008001000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000003e800000000000000000000000000000000000000000000000000000000000001c0000000000000000000000000000000000000000000000000000000000000000201010101010101010101010101010101010101010101010101010101010101010202020202020202020202020202020202020202020202020202020202020202";

    #[test]
    fn the_zk_claim_is_the_zkp_apps_arguments_with_the_leaf() {
        let words = parse_zkp_calldata(ZKP_APP_CALLDATA).unwrap();
        assert_eq!(word_address(&words[8], "oldAddress").unwrap().to_string(), "0x4D69CbF7cdA2e4e47513Afe79A19F4dD3949Fa13");
        assert_eq!(word_address(&words[9], "newAddress").unwrap().to_string(), "0x38467F10a56226E8147bD5C8977CeFC61A027B07");
        assert_eq!(words[10], U256::from(32769));
        let proof = [B256::repeat_byte(1), B256::repeat_byte(2)];
        assert_eq!(zk_claim_calldata(&words, U256::from(1000), &proof), ZK_CLAIM);
        assert!(parse_zkp_calldata(&ZKP_APP_CALLDATA[..ZKP_APP_CALLDATA.len() - 2]).is_err(), "truncated");
        assert!(parse_zkp_calldata(&ZKP_APP_CALLDATA.replacen("cf1c9461", "cf1c9462", 1)).is_err(), "another function");
    }

    #[tokio::test]
    async fn the_zk_claim_needs_the_legacy_accounts_own_calldata() {
        let (dir, _) = published("zkp");
        let list = dir.parent().unwrap().join("list.csv");
        std::fs::write(&list, "0x4D69CbF7cdA2e4e47513Afe79A19F4dD3949Fa13,5\n0x00000000000000000000000000000000000000aa,6\n").unwrap();
        proof_cmd("0x4D69CbF7cdA2e4e47513Afe79A19F4dD3949Fa13", &list, None, Some(ZKP_APP_CALLDATA), None).await.unwrap();
        let err = proof_cmd("0x00000000000000000000000000000000000000aa", &list, None, Some(ZKP_APP_CALLDATA), None).await.unwrap_err();
        assert!(err.to_string().contains("is for 0x4D69"), "{err}");
    }

    /// Serves `root` over HTTP/1.1 (one request per connection; 404 for a missing file) on a local port, refusing
    /// the first request for each file in `refuse_once` with 429 and `Retry-After: 0`. Returns its URL and the paths
    /// it was asked for, in order.
    async fn serve(root: std::path::PathBuf, refuse_once: &[&str]) -> (String, std::sync::Arc<std::sync::Mutex<Vec<String>>>) {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/list", listener.local_addr().unwrap());
        let asked = std::sync::Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let refuse: std::sync::Arc<std::sync::Mutex<Vec<String>>> =
            std::sync::Arc::new(std::sync::Mutex::new(refuse_once.iter().map(|s| s.to_string()).collect()));
        let log = asked.clone();
        tokio::spawn(async move {
            loop {
                let (mut socket, _) = listener.accept().await.unwrap();
                let (root, log, refuse) = (root.clone(), log.clone(), refuse.clone());
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 4096];
                    let n = socket.read(&mut buf).await.unwrap();
                    let request = String::from_utf8_lossy(&buf[..n]);
                    let path = request.split_whitespace().nth(1).unwrap().trim_start_matches("/list/").to_string();
                    log.lock().unwrap().push(path.clone());
                    let refused = {
                        let mut r = refuse.lock().unwrap();
                        r.iter().position(|p| *p == path).map(|i| r.remove(i)).is_some()
                    };
                    let response = if refused {
                        b"HTTP/1.1 429 Too Many Requests\r\nretry-after: 0\r\ncontent-length: 0\r\nconnection: close\r\n\r\n".to_vec()
                    } else {
                        match std::fs::read(root.join(&path)) {
                            Ok(body) => [format!("HTTP/1.1 200 OK\r\ncontent-length: {}\r\nconnection: close\r\n\r\n", body.len()).into_bytes(), body].concat(),
                            Err(_) => b"HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\nconnection: close\r\n\r\n".to_vec(),
                        }
                    };
                    socket.write_all(&response).await.unwrap();
                });
            }
        });
        (url, asked)
    }

    #[tokio::test]
    async fn fetch_downloads_the_published_files_for_an_offline_verify() {
        let (published, tree) = published("served");
        let (url, _) = serve(published.clone(), &["shards/abc.csv"]).await;
        let dir = tmp("fetched");
        fetch_cmd(&url, &dir).await.unwrap();
        for file in ["top.txt", "root.json", "shards/000.csv", "shards/abc.csv", "shards/fff.csv"] {
            assert_eq!(std::fs::read(dir.join(file)).unwrap(), std::fs::read(published.join(file)).unwrap(), "{file}");
        }
        assert!(!dir.join("components").exists(), "a list published without components");
        assert_eq!(read_shards(&dir).unwrap().root, tree.root);
        verify_cmd(&dir, None).await.unwrap();
        // root.json is optional; a missing shard is not
        std::fs::remove_file(published.join("root.json")).unwrap();
        fetch_cmd(&url, &tmp("no-root-json")).await.unwrap();
        std::fs::remove_file(published.join("shards/abc.csv")).unwrap();
        let err = format!("{:#}", fetch_cmd(&url, &tmp("no-shard")).await.unwrap_err());
        assert!(err.contains("abc.csv: not found") && err.contains("run the same command again"), "{err}");
    }

    #[tokio::test]
    async fn fetch_downloads_the_components_and_resumes_only_the_same_list() {
        let dir = tmp("fetch-components");
        let rows: String = (0..5u64).map(|i| format!("0xabc{i:061x},{}\n", 100 + i)).collect();
        std::fs::write(dir.join("list.csv"), &rows).unwrap();
        let mut tsv = "key\taddress\tbalance\tstake\tunbonding\trewards\tcommission\tlst_value\tescrow\ttotal\n".to_string();
        for i in 0..5u64 {
            tsv += &format!("0xabc{i:061x}\t\t{}\t{}\t0\t0\t0\t0\t0\t{}\n", 50, 50 + i, 100 + i);
        }
        std::fs::write(dir.join("components.tsv"), tsv).unwrap();
        let published = dir.join("out");
        merkle_cmd(&dir.join("list.csv"), &published, Some(&dir.join("components.tsv"))).unwrap();
        let (url, asked) = serve(published.clone(), &["components/abc.csv"]).await;
        let fetched = dir.join("fetched");
        fetch_cmd(&url, &fetched).await.unwrap();
        for file in ["components/000.csv", "components/abc.csv", "components/fff.csv"] {
            assert_eq!(std::fs::read(fetched.join(file)).unwrap(), std::fs::read(published.join(file)).unwrap(), "{file}");
        }
        assert_eq!(asked.lock().unwrap().iter().filter(|p| *p == "components/abc.csv").count(), 2, "refused once, then retried");
        // a second run of the same list downloads only what is missing
        std::fs::remove_file(fetched.join("shards/abc.csv")).unwrap();
        asked.lock().unwrap().clear();
        fetch_cmd(&url, &fetched).await.unwrap();
        // besides top.txt, root.json and the components probe (components/000.csv), only the missing shard
        let probes = ["top.txt", "root.json", "components/000.csv"];
        let again: Vec<String> = asked.lock().unwrap().iter().filter(|p| !probes.contains(&p.as_str())).cloned().collect();
        assert_eq!(again, ["shards/abc.csv"]);
        // files of another list are downloaded again
        std::fs::write(fetched.join("top.txt"), "another list\n").unwrap();
        std::fs::write(fetched.join("shards/000.csv"), "stale").unwrap();
        fetch_cmd(&url, &fetched).await.unwrap();
        assert_eq!(std::fs::read(fetched.join("shards/000.csv")).unwrap(), std::fs::read(published.join("shards/000.csv")).unwrap());
        verify_cmd(&fetched, None).await.unwrap();
    }

    const ESCROW: &str = "0x00000000000000000000000000000000000e5c20";

    /// A JSON-RPC endpoint on a local port for an escrow whose root was set with `total` in block `set_at`, at chain
    /// height `latest`: answers `root()`, the block number and `eth_getLogs` for the escrow's RootSet event, refusing
    /// ranges of more than `max_range` blocks as some providers do. Returns its URL and the count of its
    /// `eth_getLogs` requests.
    async fn escrow_rpc(root: B256, total: U256, set_at: u64, latest: u64, max_range: Option<u64>) -> (String, std::sync::Arc<std::sync::atomic::AtomicUsize>) {
        zk_escrow_rpc(root, total, set_at, latest, max_range, U256::from(1), false).await
    }

    /// [escrow_rpc], also answering a ZK claim's checks: no override for any key, `DOMAIN()` and whether the proof has
    /// been paid (`proofPaid`).
    async fn zk_escrow_rpc(root: B256, total: U256, set_at: u64, latest: u64, max_range: Option<u64>, domain: U256, paid: bool) -> (String, std::sync::Arc<std::sync::atomic::AtomicUsize>) {
        use std::sync::atomic::Ordering::Relaxed;
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let log_requests = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let counter = log_requests.clone();
        tokio::spawn(async move {
            loop {
                let (mut socket, _) = listener.accept().await.unwrap();
                let counter = counter.clone();
                tokio::spawn(async move {
                    // headers, then a body of content-length bytes
                    let mut buf = Vec::new();
                    let body = loop {
                        let mut chunk = [0u8; 4096];
                        let n = socket.read(&mut chunk).await.unwrap();
                        buf.extend_from_slice(&chunk[..n]);
                        let text = String::from_utf8_lossy(&buf).to_string();
                        if let Some(end) = text.find("\r\n\r\n") {
                            let length: usize = text[..end]
                                .lines()
                                .find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse().unwrap()))
                                .unwrap();
                            if buf.len() >= end + 4 + length {
                                break buf[end + 4..end + 4 + length].to_vec();
                            }
                        }
                        assert!(n > 0, "request ended early");
                    };
                    let request: serde_json::Value = serde_json::from_slice(&body).unwrap();
                    let block = |v: &serde_json::Value| match v.as_str().unwrap() {
                        "earliest" => 0,
                        "latest" => latest,
                        hex => u64::from_str_radix(hex.trim_start_matches("0x"), 16).unwrap(),
                    };
                    let answer = match request["method"].as_str().unwrap() {
                        "eth_blockNumber" => serde_json::json!({"result": format!("{latest:#x}")}),
                        "eth_call" => {
                            let data = request["params"][0]["data"].as_str().unwrap().to_string();
                            let calls = |sig: &str| data.starts_with(&abi::calldata(sig, &[])[..10]);
                            let word = |w: U256| format!("0x{}", abi::hex(&w.to_be_bytes::<32>()));
                            if data == abi::calldata("root()", &[]) {
                                serde_json::json!({"result": root.to_string()})
                            } else if calls("overrideOf(bytes32)") {
                                serde_json::json!({"result": format!("0x{}", "0".repeat(128))})
                            } else if data == abi::calldata("DOMAIN()", &[]) {
                                serde_json::json!({"result": word(domain)})
                            } else if calls("proofPaid(uint256[4])") {
                                // the proof's public inputs, its last four words
                                assert_eq!(data[10..], ZKP_APP_CALLDATA[ZKP_APP_CALLDATA.len() - 4 * 64..]);
                                serde_json::json!({"result": word(U256::from(paid as u8))})
                            } else {
                                panic!("unexpected eth_call {data}")
                            }
                        }
                        "eth_getLogs" => {
                            counter.fetch_add(1, Relaxed);
                            let filter = &request["params"][0];
                            let (from, to) = (block(&filter["fromBlock"]), block(&filter["toBlock"]));
                            let ours = filter["address"].as_str().unwrap().eq_ignore_ascii_case(ESCROW)
                                && filter["topics"][0] == abi::topic("RootSet(address,bytes32,uint256)");
                            if max_range.is_some_and(|max| to - from + 1 > max) {
                                serde_json::json!({"error": {"code": -32005, "message": "query exceeds max block range"}})
                            } else if ours && root != B256::ZERO && (from..=to).contains(&set_at) {
                                let data = [B256::left_padding_from(&[0x5a]).as_slice(), root.as_slice(), &total.to_be_bytes::<32>()].concat();
                                serde_json::json!({"result": [{"address": ESCROW, "blockNumber": format!("{set_at:#x}"), "data": format!("0x{}", abi::hex(&data))}]})
                            } else {
                                serde_json::json!({"result": []})
                            }
                        }
                        other => panic!("unexpected {other}"),
                    };
                    let mut reply = answer;
                    reply["jsonrpc"] = "2.0".into();
                    reply["id"] = request["id"].clone();
                    let reply = reply.to_string();
                    let response = format!("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{reply}", reply.len());
                    socket.write_all(response.as_bytes()).await.unwrap();
                });
            }
        });
        (url, log_requests)
    }

    #[tokio::test]
    async fn verify_compares_the_total_with_the_one_the_escrows_root_was_set_with() {
        let (dir, tree) = published("escrow-total");
        let (url, _) = escrow_rpc(tree.root, tree.total, 90, 100, None).await;
        verify_cmd(&dir, Some((&url, ESCROW))).await.unwrap();
        // the same root, set with a total that leaves out part of the list
        let (url, _) = escrow_rpc(tree.root, tree.total - U256::from(100), 90, 100, None).await;
        let err = verify_cmd(&dir, Some((&url, ESCROW))).await.unwrap_err().to_string();
        assert!(err.contains("the total the escrow's root was set with"), "{err}");
    }

    #[tokio::test]
    async fn verify_finds_the_escrows_root_set_event_behind_a_block_range_limit() {
        let (dir, tree) = published("escrow-range");
        // the provider answers at most 1,000 blocks a query; the root was set 250,000 blocks ago
        let (url, log_requests) = escrow_rpc(tree.root, tree.total, 750_000, 1_000_000, Some(1_000)).await;
        verify_cmd(&dir, Some((&url, ESCROW))).await.unwrap();
        let requests = log_requests.load(std::sync::atomic::Ordering::Relaxed);
        assert!((250..600).contains(&requests), "{requests} eth_getLogs requests");
    }

    #[tokio::test]
    async fn verify_does_not_look_for_a_total_while_the_root_differs() {
        let (dir, _) = published("escrow-no-root");
        // no root set yet
        let (url, log_requests) = escrow_rpc(B256::ZERO, U256::ZERO, 0, 100, None).await;
        let err = verify_cmd(&dir, Some((&url, ESCROW))).await.unwrap_err().to_string();
        assert!(err.contains("the escrow's root"), "{err}");
        assert_eq!(log_requests.load(std::sync::atomic::Ordering::Relaxed), 0);
    }

    #[tokio::test]
    async fn the_zk_claim_is_refused_once_the_escrow_has_paid_its_proof() {
        let (dir, _) = published("zkp-paid");
        let list = dir.parent().unwrap().join("list.csv");
        std::fs::write(&list, "0x4D69CbF7cdA2e4e47513Afe79A19F4dD3949Fa13,5\n0x00000000000000000000000000000000000000aa,6\n").unwrap();
        let root = Tree::build(&list::read(&list).unwrap()).unwrap().root;
        let account = "0x4D69CbF7cdA2e4e47513Afe79A19F4dD3949Fa13";
        let (url, _) = zk_escrow_rpc(root, U256::ZERO, 0, 100, None, U256::from(32769), false).await;
        proof_cmd(account, &list, None, Some(ZKP_APP_CALLDATA), Some((&url, ESCROW))).await.unwrap();
        let (url, _) = zk_escrow_rpc(root, U256::ZERO, 0, 100, None, U256::from(32769), true).await;
        let err = proof_cmd(account, &list, None, Some(ZKP_APP_CALLDATA), Some((&url, ESCROW))).await.unwrap_err().to_string();
        assert!(err.contains("paid this proof already"), "{err}");
        // a proof for another domain is refused for that, whether or not it has been paid
        let (url, _) = zk_escrow_rpc(root, U256::ZERO, 0, 100, None, U256::from(1), true).await;
        let err = proof_cmd(account, &list, None, Some(ZKP_APP_CALLDATA), Some((&url, ESCROW))).await.unwrap_err().to_string();
        assert!(err.contains("DOMAIN"), "{err}");
    }

    /// The fixture contracts/test/L1Escrow.t.sol verifies on-chain: the same list must give the same root and proofs.
    #[test]
    fn matches_the_solidity_fixture() {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../contracts/test/fixtures/merkle.json");
        let fixture: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        let entry = |e: &serde_json::Value, id: &str| list::Entry {
            key: list::key_of(e[id].as_str().unwrap()).unwrap(),
            amount: U256::from_str(e["amount"].as_str().unwrap()).unwrap(),
        };
        let mut list: Vec<list::Entry> = fixture["entries"].as_array().unwrap().iter().map(|e| entry(e, "account")).collect();
        list.extend(fixture["fill"].as_array().unwrap().iter().map(|e| entry(e, "key")));
        let tree = Tree::build(&list).unwrap();
        assert_eq!(tree.root.to_string(), fixture["root"].as_str().unwrap(), "regenerate with: cargo test -- --ignored write_solidity_fixture");
        for (e, f) in list.iter().zip(fixture["entries"].as_array().unwrap()) {
            let proof: Vec<String> = tree.proof(&e.key).unwrap().1.iter().map(|p| p.to_string()).collect();
            let expected: Vec<String> = f["proof"].as_array().unwrap().iter().map(|p| p.as_str().unwrap().to_string()).collect();
            assert_eq!(proof, expected);
        }
    }

    /// Writes the fixture: `cargo test -- --ignored write_solidity_fixture`.
    #[test]
    #[ignore]
    fn write_solidity_fixture() {
        // addresses the Solidity test can act as (each alone in its shard), and raw keys that share the shard 0xabc
        let accounts = [
            "0xe05fcC23807536bEe418f142D19fa0d21BB0cfF7", // vm.addr(0xA11CE), the signing account
            "0x4D69CbF7cdA2e4e47513Afe79A19F4dD3949Fa13", // the ZKP-app fixture's legacy account
            "0x00000000000000000000000000000000000D1EC7",
            "0x00000000000000000000000000000000000007E4",
            "0x0000000000000000000000000000000000001A57",
        ];
        let mut rows: Vec<(String, String)> =
            accounts.iter().enumerate().map(|(i, a)| (a.to_string(), format!("{}000000000000000000000", i + 1))).collect();
        rows.extend((0..5u64).map(|i| (format!("0xabc{i:061x}"), format!("{}", 1_000_000 + i))));
        // two more shards of raw keys, of 11 and 342 leaves: with the shards above, their leaves' proofs have every
        // length the escrow can meet, 12 (a leaf alone in its shard) to 21 (9 hashes in a shard of 257 to 512 leaves),
        // the last leaves of a level moving up without a sibling. One leaf of each length is an entry with its proof,
        // the others are filler, listed without one.
        let fill: Vec<(String, String)> = (0..11u64)
            .map(|i| (format!("0xdef{i:061x}"), format!("{}", 2_000_000 + i)))
            .chain((0..342u64).map(|i| (format!("0x123{i:061x}"), format!("{}", 3_000_000 + i))))
            .collect();
        let entry = |(a, n): &(String, String)| list::Entry { key: list::key_of(a).unwrap(), amount: U256::from_str(n).unwrap() };
        let list: Vec<list::Entry> = rows.iter().chain(&fill).map(entry).collect();
        let tree = Tree::build(&list).unwrap();
        let proof_of = |key: &B256| tree.proof(key).unwrap().1;
        let mut lengths: Vec<usize> = rows.iter().map(|r| proof_of(&entry(r).key).len()).collect();
        let (mut fill_rows, mut with_proof) = (Vec::new(), Vec::new());
        for r in &fill {
            let len = proof_of(&entry(r).key).len();
            if lengths.contains(&len) {
                fill_rows.push(r);
            } else {
                lengths.push(len);
                with_proof.push(r);
            }
        }
        lengths.sort();
        assert_eq!(lengths.iter().copied().collect::<std::collections::BTreeSet<_>>(), (12..=21).collect(), "a proof length is missing");
        assert!(rows[..5].iter().all(|r| tree.shards[shard_of(&entry(r).key)].len() == 1), "an address shares its shard");
        let entries: Vec<serde_json::Value> = rows
            .iter()
            .chain(with_proof)
            .map(|r| {
                let e = entry(r);
                serde_json::json!({
                    "account": r.0, "key": e.key.to_string(), "amount": r.1,
                    "proof": proof_of(&e.key).iter().map(|p| p.to_string()).collect::<Vec<_>>(),
                })
            })
            .collect();
        let fill_json: Vec<serde_json::Value> =
            fill_rows.iter().map(|(k, n)| serde_json::json!({"key": entry(&(k.clone(), n.clone())).key.to_string(), "amount": n})).collect();
        let fixture = serde_json::json!({
            "root": tree.root.to_string(), "total": tree.total.to_string(), "entries": entries, "fill": fill_json,
        });
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../contracts/test/fixtures/merkle.json");
        std::fs::create_dir_all(Path::new(path).parent().unwrap()).unwrap();
        std::fs::write(path, serde_json::to_string_pretty(&fixture).unwrap() + "\n").unwrap();
    }
}
