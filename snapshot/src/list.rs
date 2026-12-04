//! The migration list as `snapshot.csv` holds it: one `account,amountWei` row per account, where `account` is an
//! address or its key keccak256(address) (the Zilliqa 2 state-trie key). Read by the Merkle tree of L1Escrow (`merkle`)
//! and the holders' `proof`.

use alloy::primitives::{keccak256, Address, B256, U256};
use anyhow::{bail, Context, Result};
use std::{collections::HashSet, path::Path, str::FromStr};

pub struct Entry {
    pub key: B256,
    pub amount: U256,
}

/// Every entry in file order; refuses a malformed row or a duplicate key. Blank lines and `#` comments are skipped.
pub fn read(csv: &Path) -> Result<Vec<Entry>> {
    let text = std::fs::read_to_string(csv).with_context(|| format!("reading {}", csv.display()))?;
    parse(&text)
}

pub fn parse(text: &str) -> Result<Vec<Entry>> {
    let mut entries = Vec::new();
    let mut keys = HashSet::new();
    for (i, line) in text.lines().enumerate() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let (account, amount) = line.split_once(',').with_context(|| format!("line {}: expected account,amount", i + 1))?;
        let key = key_of(account).with_context(|| format!("line {}", i + 1))?;
        if !keys.insert(key) {
            bail!("line {}: duplicate account key {key}", i + 1);
        }
        let amount = U256::from_str(amount.trim()).with_context(|| format!("line {}: bad amount {amount}", i + 1))?;
        entries.push(Entry { key, amount });
    }
    Ok(entries)
}

/// The key of an account (keccak256 of its 20-byte address), given as an EVM address (0x…), a legacy Zilliqa address
/// (zil1…, the same 20 bytes in bech32) or as the key itself.
pub fn key_of(account: &str) -> Result<B256> {
    let account = account.trim();
    if account.len() == 66 {
        return Ok(B256::from_str(account)?);
    }
    Ok(keccak256(address_of(account)?))
}

/// The 20-byte address of a 0x… or a zil1… account.
pub fn address_of(account: &str) -> Result<Address> {
    let account = account.trim();
    if account.to_lowercase().starts_with("zil1") {
        return zil1_to_address(account);
    }
    match account.len() {
        42 => Ok(Address::from_str(account)?),
        _ => bail!("bad account {account}: expected an address (0x… or zil1…) or a 32-byte key"),
    }
}

/// Decodes a bech32 zil1… address: lowercase or uppercase, the "zil" prefix, 20 bytes and a valid checksum.
pub fn zil1_to_address(address: &str) -> Result<Address> {
    const CHARSET: &[u8; 32] = b"qpzry9x8gf2tvdw0s3jn54khce6mua7l";
    const GENERATORS: [u32; 5] = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];
    fn polymod(values: &[u8]) -> u32 {
        values.iter().fold(1u32, |checksum, &v| {
            let top = checksum >> 25;
            let mut c = ((checksum & 0x1ff_ffff) << 5) ^ u32::from(v);
            for (i, g) in GENERATORS.iter().enumerate() {
                if (top >> i) & 1 == 1 {
                    c ^= g;
                }
            }
            c
        })
    }
    if address != address.to_lowercase() && address != address.to_uppercase() {
        bail!("{address}: a bech32 address is all lowercase or all uppercase");
    }
    let lower = address.to_lowercase();
    // 20 bytes = 32 five-bit values, plus a checksum of 6
    let data = match lower.strip_prefix("zil1") {
        Some(d) if d.len() == 32 + 6 => d,
        _ => bail!("{address}: expected zil1 followed by 38 characters"),
    };
    let values = data
        .bytes()
        .map(|c| CHARSET.iter().position(|&x| x == c).map(|p| p as u8))
        .collect::<Option<Vec<u8>>>()
        .with_context(|| format!("{address}: a character outside the bech32 alphabet"))?;
    let hrp = b"zil";
    let mut checked: Vec<u8> = hrp.iter().map(|c| c >> 5).collect();
    checked.push(0);
    checked.extend(hrp.iter().map(|c| c & 31));
    checked.extend(&values);
    if polymod(&checked) != 1 {
        bail!("{address}: bad checksum");
    }
    // 32 five-bit values are 160 bits exactly
    let mut bytes = Vec::with_capacity(20);
    let (mut acc, mut bits) = (0u32, 0u32);
    for &v in &values[..32] {
        acc = (acc << 5) | u32::from(v);
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            bytes.push((acc >> bits) as u8);
            acc &= (1 << bits) - 1;
        }
    }
    Ok(Address::from_slice(&bytes))
}

pub fn total(entries: &[Entry]) -> Result<U256> {
    entries.iter().try_fold(U256::ZERO, |t, e| t.checked_add(e.amount).context("entitlement total overflow"))
}

#[cfg(test)]
mod tests {
    use super::*;

    // the claim app's test vector (app/test/widget_test.dart)
    const ZIL1: &str = "zil1dq8l46el346qwtg6yqk40tydlrad5h7lu9dq9z";
    const HEX: &str = "0x680ffaeb3f8d74072d1a202d57ac8df8fada5fdf";

    #[test]
    fn zil1_and_0x_give_the_same_address_and_key() {
        assert_eq!(address_of(ZIL1).unwrap(), Address::from_str(HEX).unwrap());
        assert_eq!(address_of(&ZIL1.to_uppercase()).unwrap(), Address::from_str(HEX).unwrap());
        assert_eq!(key_of(ZIL1).unwrap(), key_of(HEX).unwrap());
        assert_eq!(key_of(HEX).unwrap(), keccak256(Address::from_str(HEX).unwrap()));
    }

    #[test]
    fn refuses_a_bad_zil1_address() {
        for bad in [
            "zil1dq8l46el346qwtg6yqk40tydlrad5h7lu9dq9q", // checksum
            "zil1dq8l46el346qwtg6yqk40tydlrad5h7lu9dq9Z", // mixed case
            "zil1dq8l46el346qwtg6yqk40tydlrad5h7lu9dq9",  // length
            "zil1dq8l46el346qwtg6yqk40tydlrad5h7lu9dqbz", // 'b' is not in the bech32 alphabet
        ] {
            assert!(address_of(bad).is_err(), "{bad} was accepted");
        }
    }
}
