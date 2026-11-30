//! The Zilliqa 2 JSON-RPC methods the stages use, answered offline: account state from the checkpoint (only at the
//! block whose state it holds, `eth_call` executed with revm), blocks and logs from a zq2 SQLite database.
use crate::abi::{hex, unhex};
use crate::checkpoint::{self, Code};
use anyhow::{Context, Result, bail, ensure};
use revm::bytecode::Bytecode;
use revm::context::result::ExecutionResult;
use revm::context::{BlockEnv, CfgEnv, TxEnv};
use revm::context_interface::block::BlobExcessGasAndPrice;
use revm::database_interface::{DatabaseRef, WrapDatabaseRef};
use revm::primitives::hardfork::SpecId;
use revm::primitives::{Address, B256, KECCAK_EMPTY, TxKind, U256, keccak256};
use revm::state::AccountInfo;
use revm::{Context as Evm, ExecuteEvm, MainBuilder, MainContext};
use rusqlite::{Connection, OpenFlags, OptionalExtension};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::convert::Infallible;
use std::path::Path;
use std::sync::Mutex;

const CHAIN_ID: u64 = 32769;

pub struct Local {
    block: u64,
    env: BlockEnv,
    db: Mutex<Connection>,
    first: u64,
    last: u64,
    accounts: HashMap<B256, (u64, u128, u32)>,
    codes: Vec<(B256, Bytecode)>,
    storage: HashMap<B256, U256>,
}

fn quantity(v: &Value) -> Result<u64> {
    let s = v.as_str().with_context(|| format!("not a quantity: {v}"))?;
    Ok(u64::from_str_radix(s.trim_start_matches("0x"), 16)?)
}

fn address(v: &Value) -> Result<Address> {
    Ok(v.as_str().with_context(|| format!("not an address: {v}"))?.parse()?)
}

type EvmLog = (Address, Vec<B256>, Vec<u8>);

struct Cursor<'a>(&'a [u8]);

impl<'a> Cursor<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8]> {
        ensure!(self.0.len() >= n, "truncated receipt logs");
        let (a, b) = self.0.split_at(n);
        self.0 = b;
        Ok(a)
    }
    fn len(&mut self) -> Result<usize> {
        Ok(u64::from_le_bytes(self.take(8)?.try_into()?) as usize)
    }
    fn vec(&mut self) -> Result<&'a [u8]> {
        let n = self.len()?;
        self.take(n)
    }
}

/// zq2's receipt logs (bincode `legacy()` of `Vec<Log>`); Scilla logs are `None`.
fn decode_logs(b: &[u8]) -> Result<Vec<Option<EvmLog>>> {
    let mut c = Cursor(b);
    let mut logs = vec![];
    for _ in 0..c.len()? {
        let tag = u32::from_le_bytes(c.take(4)?.try_into()?);
        let addr = Address::try_from(c.vec()?)?;
        logs.push(match tag {
            0 => {
                let topics = (0..c.len()?).map(|_| Ok(B256::try_from(c.vec()?)?)).collect::<Result<_>>()?;
                Some((addr, topics, c.vec()?.to_vec()))
            }
            1 => {
                c.vec()?;
                for _ in 0..c.len()? * 3 {
                    c.vec()?;
                }
                None
            }
            t => bail!("unknown log tag {t}"),
        });
    }
    ensure!(c.0.is_empty(), "receipt logs: {} trailing bytes", c.0.len());
    Ok(logs)
}

impl Local {
    pub fn new(db: &Path, ckpt: &Path, block: u64) -> Result<Self> {
        let conn = Connection::open_with_flags(db, OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX)
            .with_context(|| format!("database {}", db.display()))?;
        let (number, hash) = checkpoint::epoch_parent(ckpt)?;
        ensure!(number == block, "{} holds the state of block {number}, not {block}", ckpt.display());
        let (h, ts, gas_limit): (Vec<u8>, Vec<u8>, u64) = conn
            .query_row("SELECT block_hash, timestamp, gas_limit FROM blocks WHERE height = ?1 AND is_canonical", [block], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })
            .optional()?
            .with_context(|| format!("block {block} is not in the database"))?;
        ensure!(h == hash, "the checkpoint's block {block} is 0x{}, the database's 0x{}", hex(&hash), hex(&h));
        let (first, last, n): (u64, u64, u64) =
            conn.query_row("SELECT min(height), max(height), count(*) FROM blocks WHERE is_canonical", [], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })?;
        ensure!(n == last - first + 1, "the database's canonical blocks {first}..={last} have gaps");
        ensure!(first <= crate::FIRST_STATE, "the database's canonical blocks start at {first}, after block {}", crate::FIRST_STATE);
        println!("database blocks {first}..={last}; checkpoint block {block} 0x{}", hex(&hash));
        let env = BlockEnv {
            number: U256::from(block),
            timestamp: U256::from(u64::from_be_bytes(ts.get(..8).context("block timestamp")?.try_into()?)),
            gas_limit,
            difficulty: U256::from(1),
            prevrandao: Some(B256::ZERO),
            blob_excess_gas_and_price: Some(BlobExcessGasAndPrice::new_with_spec(0, SpecId::PRAGUE)),
            ..Default::default()
        };
        let mut accounts = HashMap::new();
        let mut codes = vec![(KECCAK_EMPTY, Bytecode::default())];
        let mut storage = HashMap::new();
        checkpoint::read(ckpt, |a| matches!(&a.code, Code::Evm(c) if !c.is_empty()), |key, a, _, recs| {
            let code = match a.code {
                Code::Evm(c) if !c.is_empty() => {
                    let c = Bytecode::new_raw(c.into());
                    codes.push((c.hash_slow(), c));
                    codes.len() as u32 - 1
                }
                _ => 0,
            };
            accounts.insert(B256::try_from(key.as_slice())?, (a.nonce, a.balance, code));
            for (k, v) in recs {
                storage.insert(B256::try_from(k.as_slice())?, U256::try_from_be_slice(&v).context("storage value")?);
            }
            Ok(())
        })?;
        println!("checkpoint accounts {}, contracts {}, storage records {}", accounts.len(), codes.len() - 1, storage.len());
        Ok(Self { block, env, db: Mutex::new(conn), first, last, accounts, codes, storage })
    }

    pub fn handle(&self, body: &Value) -> Value {
        match body {
            Value::Array(reqs) => Value::Array(reqs.iter().map(|r| self.one(r)).collect()),
            r => self.one(r),
        }
    }

    fn one(&self, req: &Value) -> Value {
        let id = req["id"].clone();
        match self.dispatch(req["method"].as_str().unwrap_or_default(), &req["params"]) {
            Ok(Ok(v)) => json!({"jsonrpc": "2.0", "id": id, "result": v}),
            Ok(Err(e)) => json!({"jsonrpc": "2.0", "id": id, "error": e}),
            Err(e) => json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32603, "message": format!("{e:#}")}}),
        }
    }

    fn dispatch(&self, method: &str, p: &Value) -> Result<Result<Value, Value>> {
        Ok(Ok(match method {
            "eth_chainId" => json!(format!("{CHAIN_ID:#x}")),
            "eth_getBlockByNumber" => {
                let n = quantity(&p[0])?;
                let h = self.block_hash(n)?.with_context(|| format!("block {n} is not in the database"))?;
                json!({"number": format!("{n:#x}"), "hash": h.to_string()})
            }
            "eth_getBalance" => {
                self.at(&p[1])?;
                json!(format!("{:#x}", self.accounts.get(&keccak256(address(&p[0])?)).map_or(0, |a| a.1)))
            }
            "eth_getCode" => {
                self.at(&p[1])?;
                let code = self.accounts.get(&keccak256(address(&p[0])?)).map_or(0, |a| a.2);
                json!(format!("0x{}", hex(self.codes[code as usize].1.original_byte_slice())))
            }
            "eth_getStorageAt" => {
                self.at(&p[2])?;
                let slot = U256::from_str_radix(p[1].as_str().context("slot")?.trim_start_matches("0x"), 16)?;
                json!(B256::from(self.slot(address(&p[0])?, slot)).to_string())
            }
            "eth_call" => {
                self.at(&p[1])?;
                return self.call(&p[0]);
            }
            "eth_getLogs" => self.logs(&p[0])?,
            m => bail!("unsupported method {m}"),
        }))
    }

    fn at(&self, b: &Value) -> Result<()> {
        let n = quantity(b)?;
        ensure!(n == self.block, "only the state of block {} (the checkpoint's) is available, not {n}", self.block);
        Ok(())
    }

    fn slot(&self, a: Address, index: U256) -> U256 {
        let mut k = [0u8; 52];
        k[..20].copy_from_slice(a.as_slice());
        k[20..].copy_from_slice(&index.to_be_bytes::<32>());
        self.storage.get(&keccak256(k)).copied().unwrap_or_default()
    }

    fn block_hash(&self, n: u64) -> Result<Option<B256>> {
        let db = self.db.lock().unwrap();
        let h: Option<Vec<u8>> = db
            .prepare_cached("SELECT block_hash FROM blocks WHERE height = ?1 AND is_canonical")?
            .query_row([n], |r| r.get(0))
            .optional()?;
        Ok(h.map(|h| B256::from_slice(&h)))
    }

    fn call(&self, tx: &Value) -> Result<Result<Value, Value>> {
        let data = unhex(tx.get("data").and_then(Value::as_str).unwrap_or("0x"))?;
        let gas = match tx.get("gas") {
            Some(g) => quantity(g)?,
            None => self.env.gas_limit,
        };
        let mut cfg = CfgEnv::new_with_spec(SpecId::PRAGUE);
        cfg.chain_id = CHAIN_ID;
        cfg.disable_eip3607 = true;
        cfg.disable_nonce_check = true;
        cfg.disable_balance_check = true;
        cfg.disable_base_fee = true;
        cfg.disable_block_gas_limit = true;
        cfg.tx_gas_limit_cap = Some(u64::MAX);
        let mut evm = Evm::mainnet().with_db(WrapDatabaseRef(self)).with_cfg(cfg).with_block(self.env.clone()).build_mainnet();
        let res = evm.transact_one(TxEnv {
            caller: tx.get("from").map(address).transpose()?.unwrap_or_default(),
            kind: TxKind::Call(address(&tx["to"])?),
            data: data.into(),
            gas_limit: gas,
            chain_id: Some(CHAIN_ID),
            ..Default::default()
        });
        Ok(match res {
            Ok(ExecutionResult::Success { output, .. }) => Ok(json!(format!("0x{}", hex(output.data())))),
            Ok(ExecutionResult::Revert { output, .. }) => {
                Err(json!({"code": 3, "message": "execution reverted", "data": format!("0x{}", hex(&output))}))
            }
            Ok(ExecutionResult::Halt { reason, .. }) => Err(json!({"code": -32000, "message": format!("{reason:?}")})),
            Err(e) => Err(json!({"code": -32603, "message": e.to_string()})),
        })
    }

    fn logs(&self, f: &Value) -> Result<Value> {
        let (from, to) = (quantity(&f["fromBlock"])?, quantity(&f["toBlock"])?);
        ensure!(self.first <= from && to <= self.last, "logs of blocks {from}..={to}: the database holds {}..={}", self.first, self.last);
        let want: HashSet<Address> = match &f["address"] {
            Value::Array(a) => a.iter().map(address).collect::<Result<_>>()?,
            a => [address(a)?].into(),
        };
        let db = self.db.lock().unwrap();
        let mut st = db.prepare_cached(
            "SELECT b.height, b.block_hash, r.tx_hash, r.tx_index, r.logs FROM receipts r CROSS JOIN blocks b \
             ON b.block_hash = r.block_hash WHERE b.is_canonical AND b.height BETWEEN ?1 AND ?2",
        )?;
        let mut rows = st.query([from, to])?;
        let mut receipts = vec![];
        while let Some(r) = rows.next()? {
            let logs = decode_logs(r.get_ref(4)?.as_blob_or_null()?.unwrap_or(&[0; 8]))?;
            let n = logs.len();
            let hits: Vec<(usize, EvmLog)> =
                logs.into_iter().enumerate().filter_map(|(i, l)| l.filter(|l| want.contains(&l.0)).map(|l| (i, l))).collect();
            receipts.push((r.get::<_, u64>(0)?, r.get::<_, u64>(3)?, n, hits, r.get::<_, Vec<u8>>(1)?, r.get::<_, Vec<u8>>(2)?));
        }
        receipts.sort_unstable_by_key(|r| (r.0, r.1));
        let mut out = vec![];
        let (mut block, mut index) = (u64::MAX, 0);
        for (height, tx_index, n, hits, block_hash, tx_hash) in receipts {
            if height != block {
                (block, index) = (height, 0);
            }
            for (i, (addr, topics, data)) in hits {
                out.push(json!({
                    "address": addr.to_string(),
                    "topics": topics.iter().map(B256::to_string).collect::<Vec<_>>(),
                    "data": format!("0x{}", hex(&data)),
                    "blockNumber": format!("{height:#x}"),
                    "blockHash": format!("0x{}", hex(&block_hash)),
                    "transactionHash": format!("0x{}", hex(&tx_hash)),
                    "transactionIndex": format!("{tx_index:#x}"),
                    "logIndex": format!("{:#x}", index + i),
                    "removed": false,
                }));
            }
            index += n;
        }
        Ok(Value::Array(out))
    }
}

impl DatabaseRef for Local {
    type Error = Infallible;

    fn basic_ref(&self, a: Address) -> Result<Option<AccountInfo>, Infallible> {
        Ok(self.accounts.get(&keccak256(a)).map(|&(nonce, balance, code)| {
            let (hash, code) = &self.codes[code as usize];
            AccountInfo::new(U256::from(balance), nonce, *hash, code.clone())
        }))
    }

    fn code_by_hash_ref(&self, hash: B256) -> Result<Bytecode, Infallible> {
        Ok(self.codes.iter().find(|(h, _)| *h == hash).map(|(_, c)| c.clone()).unwrap_or_default())
    }

    fn storage_ref(&self, a: Address, index: U256) -> Result<U256, Infallible> {
        Ok(self.slot(a, index))
    }

    fn block_hash_ref(&self, n: u64) -> Result<B256, Infallible> {
        Ok(self.block_hash(n).ok().flatten().unwrap_or_default())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bytes(b: &[u8]) -> Vec<u8> {
        [&(b.len() as u64).to_le_bytes()[..], b].concat()
    }

    fn evm(a: u8, topics: &[u8], data: &[u8]) -> Vec<u8> {
        let mut v = [0u32.to_le_bytes().to_vec(), bytes(&[a; 20]), (topics.len() as u64).to_le_bytes().to_vec()].concat();
        for t in topics {
            v.extend(bytes(&[*t; 32]));
        }
        [v, bytes(data)].concat()
    }

    fn scilla(a: u8) -> Vec<u8> {
        [1u32.to_le_bytes().to_vec(), bytes(&[a; 20]), bytes(b"Event"), 1u64.to_le_bytes().to_vec(), bytes(b"v"), bytes(b"Uint128"), bytes(b"1")]
            .concat()
    }

    fn blob(logs: &[Vec<u8>]) -> Vec<u8> {
        [(logs.len() as u64).to_le_bytes().to_vec(), logs.concat()].concat()
    }

    #[test]
    fn decodes_evm_and_scilla_logs() {
        let logs = decode_logs(&blob(&[evm(1, &[7, 8], b"data"), scilla(2), evm(3, &[], b"")])).unwrap();
        assert_eq!(logs.len(), 3);
        assert_eq!(logs[0], Some((Address::repeat_byte(1), vec![B256::repeat_byte(7), B256::repeat_byte(8)], b"data".to_vec())));
        assert_eq!(logs[1], None);
        assert_eq!(logs[2], Some((Address::repeat_byte(3), vec![], vec![])));
        assert!(decode_logs(&[blob(&[scilla(2)]), vec![0]].concat()).is_err());
        assert!(decode_logs(&blob(&[[2u32.to_le_bytes().to_vec(), bytes(&[0; 20])].concat()])).is_err());
    }

    #[test]
    fn log_index_counts_every_log_of_the_block() {
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch(
            "CREATE TABLE blocks (block_hash BLOB, height INTEGER, is_canonical BOOLEAN);
             CREATE TABLE receipts (tx_hash BLOB, block_hash BLOB, tx_index INTEGER, logs BLOB);",
        )
        .unwrap();
        for (hash, height, canonical) in [(1u8, 1u64, true), (2, 2, true), (9, 1, false)] {
            db.execute("INSERT INTO blocks VALUES (?1, ?2, ?3)", rusqlite::params![vec![hash; 32], height, canonical]).unwrap();
        }
        for (tx, block, index, logs) in [
            (11u8, 1u8, 1u64, blob(&[evm(0xb, &[1], b""), evm(0xa, &[2], b"")])),
            (10, 1, 0, blob(&[scilla(0xa), evm(0xa, &[3], b"")])),
            (20, 2, 0, blob(&[evm(0xa, &[4], b"")])),
            (90, 9, 0, blob(&[evm(0xa, &[5], b"")])),
        ] {
            db.execute("INSERT INTO receipts VALUES (?1, ?2, ?3, ?4)", rusqlite::params![vec![tx; 32], vec![block; 32], index, logs])
                .unwrap();
        }
        let local = Local {
            block: 2,
            env: BlockEnv::default(),
            db: Mutex::new(db),
            first: 1,
            last: 2,
            accounts: HashMap::new(),
            codes: vec![],
            storage: HashMap::new(),
        };
        let a = Address::repeat_byte(0xa).to_string();
        let logs = local.logs(&json!({"fromBlock": "0x1", "toBlock": "0x2", "address": [a]})).unwrap();
        let got: Vec<(&str, &str, &str, &str)> = logs
            .as_array()
            .unwrap()
            .iter()
            .map(|l| {
                let s = |k: &str| l[k].as_str().unwrap();
                (s("blockNumber"), s("transactionIndex"), s("logIndex"), l["topics"][0].as_str().unwrap())
            })
            .collect();
        let t = |b: u8| B256::repeat_byte(b).to_string();
        assert_eq!(
            got,
            [("0x1", "0x0", "0x1", t(3).as_str()), ("0x1", "0x1", "0x3", t(2).as_str()), ("0x2", "0x0", "0x0", t(4).as_str())]
        );
        assert!(local.logs(&json!({"fromBlock": "0x0", "toBlock": "0x2", "address": a})).is_err());
    }
}
