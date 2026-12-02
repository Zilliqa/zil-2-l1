//! One row per state-trie key (keccak256(address)).
//! Inputs: accounts.tsv (key, nonce, balance, kind, storage_records; the snapshot state),
//!         pool_positions.tsv, direct_stake.tsv, escrow_balances.tsv,
//!         address files: any text files (glob patterns); every 0x + 40-hex token recovers key -> address.
//! Rules : only externally owned accounts get entries (a contract can neither sign a claim nor prove a seed phrase):
//!         native balance only for kind == eoa; zero address excluded; contract balances are not entries, and
//!         staking/escrow amounts owed TO a contract are excluded too and listed (excluded_contract_recipients.tsv),
//!         and so is everything held by or owed to an attacker address (ATTACKER_ADDRESSES, kind "attacker").
//! Out   : components.tsv (internal audit file, with addresses where known), snapshot.csv (the published list:
//!         key,amountWei with key = keccak256(address) only),
//!         excluded_contract_recipients.tsv, aggregate_summary.json
use crate::abi::hex;
use crate::fmtjson::{J, commas, escape};
use alloy::primitives::{Address, keccak256};
use anyhow::{Context, Result, anyhow, bail};
use std::collections::{HashMap, HashSet};
use std::io::{BufRead, Write};
use std::path::Path;

const COLS: [&str; 7] = ["balance", "stake", "unbonding", "rewards", "commission", "lst_value", "escrow"];
const ATTACKER_ADDRESSES: [&str; 2] = [
    // 8 Oct 2026 bridge theft: the stolen bridge validator key that signed the forged releases
    "0x29CD9c758239259a15792591a9aa64667a409572",
    // 8 Oct 2026 bridge theft: the attacker's address that received the stolen bridge funds on Ethereum
    "0x72852Ca943cDc2670B05238783ffBcAa0aE26d82",
];
type Key = [u8; 32];

fn kh(addr20: &[u8]) -> Key {
    keccak256(addr20).0
}

fn parse_addr(a: &str) -> Result<[u8; 20]> {
    let v = crate::abi::unhex(a)?;
    v.try_into().map_err(|_| anyhow!("bad address {a}"))
}

fn is_hex(c: u8) -> bool {
    c.is_ascii_hexdigit()
}

/// All non-overlapping matches of `0x[0-9a-fA-F]{40}(?![0-9a-fA-F])` (non-overlapping, left to right).
fn scan_hex40(b: &[u8], mut f: impl FnMut(&[u8])) {
    let mut i = 0;
    while i + 42 <= b.len() {
        if b[i] == b'0' && b[i + 1] == b'x' && b[i + 2..i + 42].iter().all(|&c| is_hex(c)) && (i + 42 == b.len() || !is_hex(b[i + 42])) {
            f(&b[i + 2..i + 42]);
            i += 42;
        } else {
            i += 1;
        }
    }
}

fn add(v: &mut u128, x: u128) -> Result<()> {
    *v = v.checked_add(x).context("u128 overflow")?;
    Ok(())
}

pub fn run(out: &Path, accounts: &Path, addr_files: &[String]) -> Result<()> {
    let zero_key = kh(&[0u8; 20]);
    let mut rows: HashMap<Key, [u128; 7]> = HashMap::new();
    let mut addr_of: HashMap<Key, [u8; 20]> = HashMap::new();
    let mut kind_of: HashMap<Key, String> = HashMap::new();
    let (mut evm, mut scilla) = ((0u64, 0u128), (0u64, 0u128));
    let (mut eoa_n, mut eoa_sum) = (0u64, 0u128);
    let rd = std::io::BufReader::with_capacity(1 << 22, std::fs::File::open(accounts)?);
    for l in rd.split(b'\n') {
        let l = l?;
        let l = std::str::from_utf8(&l)?;
        let f: Vec<&str> = l.split('\t').collect();
        if f.len() != 5 {
            bail!("bad accounts line: {l}");
        }
        let k: Key = crate::abi::unhex(f[0])?.try_into().map_err(|_| anyhow!("bad key {}", f[0]))?;
        let kind = f[3];
        if kind != "eoa" {
            kind_of.insert(k, kind.to_string());
        }
        let b: u128 = f[2].parse()?;
        if b == 0 {
            continue;
        }
        match kind {
            "eoa" => {
                if k == zero_key {
                    continue;
                }
                rows.entry(k).or_default()[0] = b;
                eoa_n += 1;
                add(&mut eoa_sum, b)?;
            }
            "evm" => {
                evm.0 += 1;
                add(&mut evm.1, b)?;
            }
            "scilla" => {
                scilla.0 += 1;
                add(&mut scilla.1, b)?;
            }
            o => bail!("unknown account kind {o}"),
        }
    }
    let mut put = |rows: &mut HashMap<Key, [u128; 7]>, a: &str, col: usize, v: u128| -> Result<()> {
        let a = parse_addr(&a.to_lowercase())?;
        let k = kh(&a);
        if k == zero_key {
            return Ok(());
        }
        addr_of.insert(k, a);
        add(&mut rows.entry(k).or_default()[col], v)
    };
    let tsv = |p: &str| -> Result<Vec<Vec<String>>> {
        Ok(std::fs::read_to_string(out.join(p))
            .with_context(|| p.to_string())?
            .lines()
            .skip(1)
            .map(|l| l.split('\t').map(str::to_string).collect())
            .collect())
    };
    for r in tsv("pool_positions.tsv")? {
        for (col, i) in [(1, 2), (2, 3), (3, 4), (4, 5), (5, 6)] {
            let v: u128 = r[i].parse()?;
            if v != 0 {
                put(&mut rows, &r[0], col, v)?;
            }
        }
    }
    for r in tsv("direct_stake.tsv")? {
        let (s, u): (u128, u128) = (r[2].parse()?, r[3].parse()?);
        if s != 0 {
            put(&mut rows, &r[0], 1, s)?;
        }
        if u != 0 {
            put(&mut rows, &r[0], 2, u)?;
        }
    }
    for r in tsv("escrow_balances.tsv")? {
        put(&mut rows, &r[1], 6, r[2].parse()?)?;
    }
    let mut attackers = HashSet::new();
    for a in ATTACKER_ADDRESSES {
        let a = Address::parse_checksummed(a, None).with_context(|| format!("attacker address {a}"))?.into_array();
        addr_of.insert(kh(&a), a);
        attackers.insert(kh(&a));
    }

    // key -> address recovery from any address-bearing file
    let mut need: HashSet<Key> = rows.keys().filter(|k| !addr_of.contains_key(*k)).copied().collect();
    for pat in addr_files {
        let opts = glob::MatchOptions { require_literal_leading_dot: true, ..Default::default() };
        for p in glob::glob_with(pat, opts)? {
            let p = p?;
            let b = std::fs::read(&p).with_context(|| p.display().to_string())?;
            scan_hex40(&b, |h| {
                let a: [u8; 20] = crate::abi::unhex(&String::from_utf8_lossy(h).to_lowercase()).unwrap().try_into().unwrap();
                let k = kh(&a);
                if need.remove(&k) {
                    addr_of.insert(k, a);
                }
            });
        }
    }

    let mut keys: Vec<&Key> = rows.keys().collect();
    keys.sort_unstable();
    let mut tot = [0u128; 7];
    let (mut n_known, mut n_unknown, mut sum_unknown) = (0u64, 0u64, 0u128);
    let mut excluded = vec![];
    let mut excluded_sum = 0u128;
    let mut fc = std::io::BufWriter::with_capacity(1 << 22, std::fs::File::create(out.join("components.tsv"))?);
    let mut fs = std::io::BufWriter::with_capacity(1 << 22, std::fs::File::create(out.join("snapshot.csv"))?);
    writeln!(fc, "key\taddress\t{}\ttotal", COLS.join("\t"))?;
    for k in keys {
        let r = &rows[k];
        let mut t = 0u128;
        for v in r {
            add(&mut t, *v)?;
        }
        if t == 0 {
            continue;
        }
        let a = addr_of.get(k).map(|a| format!("0x{}", hex(a))).unwrap_or_default();
        let kx = hex(k);
        if let Some(kind) = kind_of.get(k).map(String::as_str).or(attackers.contains(k).then_some("attacker")) {
            add(&mut excluded_sum, t)?;
            excluded.push((kx, a, kind.to_string(), t, *r));
            continue;
        }
        for c in 0..7 {
            add(&mut tot[c], r[c])?;
        }
        if a.is_empty() {
            n_unknown += 1;
            add(&mut sum_unknown, t)?;
        } else {
            n_known += 1;
        }
        let cols: Vec<String> = r.iter().map(u128::to_string).collect();
        writeln!(fc, "0x{kx}\t{a}\t{}\t{t}", cols.join("\t"))?;
        // the published list holds only the state-trie key keccak256(address), never the address: the leaf is
        // the same either way, and the list (and its data hash) doesn't depend on which addresses could be recovered
        writeln!(fs, "0x{kx},{t}")?;
    }
    fc.flush()?;
    fs.flush()?;
    let mut ff = std::io::BufWriter::new(std::fs::File::create(out.join("excluded_contract_recipients.tsv"))?);
    writeln!(ff, "key\taddress\tkind\ttotal_wei\tcomponents")?;
    for (k, a, kind, t, r) in &excluded {
        // json.dumps({c: str(v) for c, v in r.items() if v})
        let mut comp = String::from("{");
        for (i, (c, v)) in COLS.iter().zip(r).filter(|(_, v)| **v != 0).enumerate() {
            if i > 0 {
                comp.push_str(", ");
            }
            escape(&mut comp, c);
            comp.push_str(": ");
            escape(&mut comp, &v.to_string());
        }
        comp.push('}');
        writeln!(ff, "0x{k}\t{a}\t{kind}\t{t}\t{comp}")?;
    }
    ff.flush()?;
    let grand: u128 = tot.iter().sum();
    let mut totals = J::obj();
    for (c, v) in COLS.iter().zip(tot) {
        totals.push(c, J::str(v.to_string()));
    }
    let cb = |x: (u64, u128)| J::obj().kv("accounts", J::int(x.0)).kv("wei", J::str(x.1.to_string())).build();
    let s = J::obj()
        .kv("leaves", J::int(n_known + n_unknown))
        .kv("known_address", J::int(n_known))
        .kv("unknown_address", J::int(n_unknown))
        .kv("unknown_address_wei", J::str(sum_unknown.to_string()))
        .kv("totals_wei", totals.build())
        .kv("grand_total_wei", J::str(grand.to_string()))
        .kv("eoa_accounts_with_balance", J::int(eoa_n))
        .kv("contract_balances_not_in_leaves", J::obj().kv("evm", cb(evm)).kv("scilla", cb(scilla)).build())
        .kv(
            "contract_recipients_excluded",
            J::obj().kv("accounts", J::int(excluded.len() as u64)).kv("wei", J::str(excluded_sum.to_string())).build(),
        )
        .build();
    std::fs::write(out.join("aggregate_summary.json"), s.dump_indent())?;
    let e18 = 10u128.pow(18);
    for (c, v) in COLS.iter().zip(tot) {
        println!("{c:>11} {:>16} ZIL", commas(v / e18));
    }
    println!(
        "{:>11} {:>16} ZIL  leaves {} (unknown address {} = {} ZIL)",
        "TOTAL",
        commas(grand / e18),
        commas(n_known + n_unknown),
        commas(n_unknown),
        commas(sum_unknown / e18)
    );
    println!("excluded contract recipients: {} ({} ZIL)", excluded.len(), commas(excluded_sum / e18));
    let _ = eoa_sum;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn excludes_attacker_addresses() {
        let dir = std::env::temp_dir().join(format!("zil-snapshot-{}-aggregate", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let key = |a: &str| hex(&kh(&parse_addr(&a.to_lowercase()).unwrap()));
        let holder = "0x00000000000000000000000000000000000000aa";
        let pool = "0x00000000000000000000000000000000000000bb";
        let [validator, recipient] = ATTACKER_ADDRESSES;
        let write = |name: &str, text: String| std::fs::write(dir.join(name), text).unwrap();
        write("accounts.tsv", format!("{}\t0\t100\teoa\t0\n{}\t0\t7\teoa\t0\n", key(holder), key(validator)));
        write(
            "pool_positions.tsv",
            format!("address\tpool\tstake\tunbonding\trewards\tcommission\tlst_value\n{recipient}\t{pool}\t5\t0\t0\t0\t0\n"),
        );
        write("direct_stake.tsv", "control_address\tbls_key\tstake\tunbonding\tcontrol_has_code\n".to_string());
        write("escrow_balances.tsv", format!("key\taddress\tescrow_wei\tsources\n0x{}\t{validator}\t3\tDeposited\n", key(validator)));
        run(&dir, &dir.join("accounts.tsv"), &[]).unwrap();
        let read = |name: &str| std::fs::read_to_string(dir.join(name)).unwrap();
        assert_eq!(read("snapshot.csv"), format!("0x{},100\n", key(holder)));
        let excluded = read("excluded_contract_recipients.tsv");
        let line = |a: &str, total: u32, parts: &str| format!("0x{}\t{}\tattacker\t{total}\t{{{parts}}}", key(a), a.to_lowercase());
        assert!(excluded.lines().any(|l| l == line(validator, 10, r#""balance": "7", "escrow": "3""#)), "{excluded}");
        assert!(excluded.lines().any(|l| l == line(recipient, 5, r#""stake": "5""#)), "{excluded}");
        assert_eq!(excluded.lines().count(), 3, "{excluded}");
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
