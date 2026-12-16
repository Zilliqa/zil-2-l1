use alloy::primitives::{Address, B256, U256, keccak256};
use anyhow::{Context as _, bail};

use crate::{eip712, groth16};

/// What a claim must satisfy besides its own signature or proof: the escrow it is bound to, the escrow's settings, the
/// migration list its leaf must be in and the relayer's minimum. All of it is checked locally, before any RPC call.
#[derive(Debug, Clone)]
pub struct Rules {
    /// The migration list's Merkle root: the escrow's, read at startup (it is set once).
    pub root: B256,
    /// The smallest entitlement the relayer sponsors, in wei.
    pub min_entitlement: U256,
    pub chain_id: u64,
    pub escrow: Address,
    /// How far ahead an EIP-712 claim's deadline may lie, in seconds: the escrow's CLAIM_WINDOW.
    pub claim_window: u64,
    /// The `domain` a ZKP-app proof must carry: the escrow's DOMAIN.
    pub zk_domain: U256,
}

/// The leaf a claim carries: its amount and Merkle proof. The escrow ignores it once the key has an
/// override; the relayer always checks it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Leaf {
    pub amount: U256,
    pub proof: Vec<B256>,
}

impl Leaf {
    /// Whether this leaf of `key` is in the migration list with `root`: L1Escrow's leaf
    /// `keccak256(bytes.concat(keccak256(abi.encode(key, amount))))` and OpenZeppelin's sorted-pair `MerkleProof`.
    pub fn proves(&self, key: B256, root: B256) -> bool {
        let mut encoded = [0u8; 64];
        encoded[..32].copy_from_slice(key.as_slice());
        encoded[32..].copy_from_slice(&self.amount.to_be_bytes::<32>());
        let mut node = keccak256(keccak256(encoded));
        for sibling in &self.proof {
            let (a, b) = if node <= *sibling {
                (node, *sibling)
            } else {
                (*sibling, node)
            };
            node = keccak256([a.as_slice(), b.as_slice()].concat());
        }
        node == root
    }
}

/// L1Escrow's relayable claims; both carry the account's leaf.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClaimFormat {
    /// `claim(address,uint64,bytes,uint256,bytes32[])`
    Eip712,
    /// `claim(uint256[2],uint256[2][2],uint256[2],uint256[4],uint256,bytes32[])`
    Groth16,
}

impl ClaimFormat {
    pub fn from_calldata(data: &[u8]) -> anyhow::Result<Self> {
        let selector: [u8; 4] = data
            .get(..4)
            .and_then(|prefix| prefix.try_into().ok())
            .context("transaction calldata missing 4-byte selector")?;

        match selector {
            eip712::SELECTOR => Ok(Self::Eip712),
            groth16::SELECTOR => Ok(Self::Groth16),
            _ => bail!(
                "unsupported claim selector; expected an EIP-712 or Groth16 claim call of the escrow"
            ),
        }
    }

    /// The claim's account and the address it pays.
    pub fn extract_accounts(self, data: &[u8]) -> anyhow::Result<(Address, Address)> {
        match self {
            Self::Eip712 => eip712::extract_accounts(data),
            Self::Groth16 => groth16::extract_accounts(data),
        }
    }

    pub fn extract_leaf(self, data: &[u8]) -> anyhow::Result<Leaf> {
        match self {
            Self::Eip712 => eip712::extract_leaf(data),
            Self::Groth16 => groth16::extract_leaf(data),
        }
    }

    /// A ZK claim's public inputs; a signed claim has none.
    pub fn public_inputs(self, data: &[u8]) -> anyhow::Result<Option<[U256; 4]>> {
        match self {
            Self::Eip712 => Ok(None),
            Self::Groth16 => groth16::public_inputs(data).map(Some),
        }
    }

    pub fn validate_calldata(self, data: &[u8], rules: &Rules) -> anyhow::Result<()> {
        match self {
            Self::Eip712 => eip712::validate_calldata(data, rules),
            Self::Groth16 => groth16::validate_calldata(data, rules.zk_domain),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The fixture `zil-snapshot` writes and the Solidity and Dart tests check too.
    #[test]
    fn proves_the_fixture_leaves() {
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../contracts/test/fixtures/merkle.json"
        );
        let fixture: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        let root: B256 = fixture["root"].as_str().unwrap().parse().unwrap();
        let entries = fixture["entries"].as_array().unwrap();
        assert!(!entries.is_empty());
        for entry in entries {
            let key: B256 = entry["key"].as_str().unwrap().parse().unwrap();
            let leaf = Leaf {
                amount: entry["amount"].as_str().unwrap().parse().unwrap(),
                proof: entry["proof"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|h| h.as_str().unwrap().parse().unwrap())
                    .collect(),
            };
            assert!(leaf.proves(key, root));
            assert!(!leaf.proves(key, B256::repeat_byte(1)));
            assert!(
                !Leaf {
                    amount: leaf.amount + U256::from(1),
                    ..leaf.clone()
                }
                .proves(key, root)
            );
        }
    }
}
