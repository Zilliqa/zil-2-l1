//! ABI helpers (alloy dyn-abi): selectors, calldata, decoding, keccak keys.
use alloy::dyn_abi::{DynSolType, DynSolValue};
use alloy::primitives::{Address, U256, keccak256};
use anyhow::{Context, Result, anyhow};
use num_bigint::{BigInt, Sign};

pub fn sel(sig: &str) -> [u8; 4] {
    keccak256(sig.as_bytes())[..4].try_into().unwrap()
}

/// `"0x" + selector + abi.encode(args)`.
pub fn calldata(sig: &str, args: &[DynSolValue]) -> String {
    let mut b = sel(sig).to_vec();
    if !args.is_empty() {
        b.extend(DynSolValue::Tuple(args.to_vec()).abi_encode_params());
    }
    format!("0x{}", hex(&b))
}

pub fn topic(sig: &str) -> String {
    format!("0x{}", hex(keccak256(sig.as_bytes()).as_slice()))
}

pub fn hex(b: &[u8]) -> String {
    const H: &[u8; 16] = b"0123456789abcdef";
    let mut s = String::with_capacity(b.len() * 2);
    for x in b {
        s.push(H[(x >> 4) as usize] as char);
        s.push(H[(x & 15) as usize] as char);
    }
    s
}

pub fn unhex(s: &str) -> Result<Vec<u8>> {
    let h = s.strip_prefix("0x").unwrap_or(s);
    alloy::primitives::hex::decode(h).with_context(|| format!("bad hex {s}"))
}

/// Decode a return value given a list of Solidity types, e.g. `&["uint256", "(address,bytes)[]"]`.
pub fn dec(types: &[&str], hexdata: &serde_json::Value) -> Result<Vec<DynSolValue>> {
    let s = hexdata.as_str().ok_or_else(|| anyhow!("result is not a string: {hexdata}"))?;
    let data = unhex(s)?;
    let ty = DynSolType::parse(&format!("({})", types.join(",")))?;
    match ty.abi_decode_sequence(&data).with_context(|| format!("decode {types:?} from {s}"))? {
        DynSolValue::Tuple(v) => Ok(v),
        v => Ok(vec![v]),
    }
}

pub fn addr_arg(a: &str) -> Result<DynSolValue> {
    Ok(DynSolValue::Address(a.parse::<Address>().with_context(|| format!("bad address {a}"))?))
}

/// State-trie key: keccak256 of the 20-byte address, as "0x..." lowercase.
pub fn addr_key(a: &str) -> Result<String> {
    Ok(format!("0x{}", hex(keccak256(unhex(a)?).as_slice())))
}

pub fn u256_to_big(u: &U256) -> BigInt {
    BigInt::from_bytes_be(Sign::Plus, &u.to_be_bytes::<32>())
}

// ---- DynSolValue accessors (eth_abi returns ints, lowercase address strings, bytes, tuples)

pub fn as_uint(v: &DynSolValue) -> Result<BigInt> {
    match v {
        DynSolValue::Uint(u, _) => Ok(u256_to_big(u)),
        DynSolValue::Int(i, _) => {
            let neg = i.is_negative();
            let m = u256_to_big(&i.unsigned_abs());
            Ok(if neg { -m } else { m })
        }
        _ => Err(anyhow!("not an integer: {v:?}")),
    }
}

pub fn as_addr(v: &DynSolValue) -> Result<String> {
    match v {
        DynSolValue::Address(a) => Ok(format!("0x{}", hex(a.as_slice()))),
        _ => Err(anyhow!("not an address: {v:?}")),
    }
}

pub fn as_bytes(v: &DynSolValue) -> Result<Vec<u8>> {
    match v {
        DynSolValue::Bytes(b) => Ok(b.clone()),
        _ => Err(anyhow!("not bytes: {v:?}")),
    }
}

pub fn as_seq(v: &DynSolValue) -> Result<&[DynSolValue]> {
    match v {
        DynSolValue::Tuple(t) | DynSolValue::Array(t) | DynSolValue::FixedArray(t) => Ok(t),
        _ => Err(anyhow!("not a sequence: {v:?}")),
    }
}

pub fn keccak_hex_nopfx(b: &[u8]) -> String {
    hex(keccak256(b).as_slice())
}
