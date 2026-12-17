use std::time::{SystemTime, UNIX_EPOCH};

use alloy::{
    dyn_abi::Eip712Domain,
    primitives::{Address, B256, Bytes, Signature, U256},
    sol,
    sol_types::{SolCall, SolStruct},
};

use crate::claim_format::{Leaf, Rules};

/// The escrow's EIP-712 domain name.
const DOMAIN_NAME: &str = "L1Escrow";

sol! {
    struct Claim {
        address account;
        uint64 deadline;
    }

    /// L1Escrow's EIP-712 claim, which carries the account's leaf.
    function claim(address account, uint64 deadline, bytes calldata signature, uint256 leafAmount, bytes32[] calldata proof);
}

pub(crate) const SELECTOR: [u8; 4] = claimCall::SELECTOR;

/// (account, deadline, signature)
fn decode(data: &[u8]) -> anyhow::Result<(Address, u64, Bytes)> {
    let c = claimCall::abi_decode_validate(data)?;
    Ok((c.account, c.deadline, c.signature))
}

/// The signing account, which the claim also pays.
pub(crate) fn extract_accounts(data: &[u8]) -> anyhow::Result<(Address, Address)> {
    let (account, _, _) = decode(data)?;
    Ok((account, account))
}

pub(crate) fn extract_leaf(data: &[u8]) -> anyhow::Result<Leaf> {
    let c = claimCall::abi_decode_validate(data)?;
    Ok(Leaf {
        amount: c.leafAmount,
        proof: c.proof,
    })
}

pub(crate) fn validate_calldata(data: &[u8], rules: &Rules) -> anyhow::Result<()> {
    let (account, deadline, signature) = decode(data)?;

    // fair deadline: in the future, and within the window the escrow accepts
    let now = SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs();
    anyhow::ensure!(
        deadline > now && deadline <= now.saturating_add(rules.claim_window),
        "invalid deadline"
    );

    let signature = parse_signature(&signature)?;
    let digest = claim_digest(account, deadline, rules);
    let recovered = signature
        .recover_address_from_prehash(&digest)
        .map_err(|err| anyhow::anyhow!("could not recover EIP-712 claim signer: {err}"))?;
    if recovered != account {
        anyhow::bail!("EIP-712 claim signature does not match the claim account");
    }
    Ok(())
}

fn parse_signature(bytes: &[u8]) -> anyhow::Result<Signature> {
    anyhow::ensure!(
        bytes.len() == 65 && matches!(bytes[64], 27 | 28),
        "EIP-712 signature must be 65 bytes with v 27 or 28"
    );
    let signature = Signature::try_from(bytes)?;
    if signature.normalize_s().is_some() {
        anyhow::bail!("EIP-712 signature has a non-canonical high s value");
    }
    Ok(signature)
}

fn claim_digest(account: Address, deadline: u64, rules: &Rules) -> B256 {
    let domain = Eip712Domain::new(
        Some(DOMAIN_NAME.into()),
        Some("1".into()),
        Some(U256::from(rules.chain_id)),
        Some(rules.escrow),
        None,
    );

    Claim { account, deadline }.eip712_signing_hash(&domain)
}

#[cfg(test)]
mod tests {
    use std::{str::FromStr, time::Duration};

    use super::*;
    use crate::{ClaimFormat, validate_send_transaction};
    use alloy::{
        network::TransactionBuilder,
        primitives::keccak256,
        rpc::types::TransactionRequest,
        signers::{Signer, local::PrivateKeySigner},
    };

    fn rules(escrow: Address) -> Rules {
        Rules {
            root: B256::ZERO,
            min_entitlement: U256::ZERO,
            chain_id: 1,
            escrow,
            claim_window: 7 * 86_400,
            zk_domain: U256::from(0x8001),
        }
    }

    fn signer(key: u8) -> PrivateKeySigner {
        PrivateKeySigner::from_str(&format!("{key:064x}")).unwrap()
    }

    fn in_an_hour() -> u64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .saturating_add(Duration::from_hours(1))
            .as_secs()
    }

    fn encode(account: Address, deadline: u64, signature: Vec<u8>, leaf: &Leaf) -> Bytes {
        claimCall {
            account,
            deadline,
            signature: signature.into(),
            leafAmount: leaf.amount,
            proof: leaf.proof.clone(),
        }
        .abi_encode()
        .into()
    }

    async fn encode_claim(
        signer: &PrivateKeySigner,
        account: Address,
        deadline: u64,
        rules: &Rules,
        leaf: &Leaf,
    ) -> Bytes {
        let signature = signer
            .sign_hash(&claim_digest(account, deadline, rules))
            .await
            .unwrap();
        encode(account, deadline, signature.as_bytes().to_vec(), leaf)
    }

    fn a_leaf() -> Leaf {
        Leaf {
            amount: U256::from(1_000u64),
            proof: vec![B256::repeat_byte(1), B256::repeat_byte(2)],
        }
    }

    #[tokio::test]
    async fn accepts_a_claim_with_a_matching_signature_and_a_long_window() {
        let signer = signer(1);
        let account = signer.address();
        let rules = rules(Address::repeat_byte(0x57));
        let five_days = in_an_hour() + 5 * 86_400;
        let data = encode_claim(&signer, account, five_days, &rules, &a_leaf()).await;

        let format = ClaimFormat::from_calldata(&data).unwrap();
        assert_eq!(format, ClaimFormat::Eip712);
        assert!(format.validate_calldata(&data, &rules).is_ok());
        assert_eq!(format.extract_accounts(&data).unwrap(), (account, account));
        assert_eq!(format.extract_leaf(&data).unwrap(), a_leaf());

        // a shorter window than the deadline refuses it
        let short = Rules {
            claim_window: 3600,
            ..rules.clone()
        };
        assert!(format.validate_calldata(&data, &short).is_err());
    }

    #[tokio::test]
    async fn rejects_a_tampered_compact_or_foreign_signature() {
        let signer = signer(1);
        let account = signer.address();
        let rules = rules(Address::repeat_byte(0x56));
        let deadline = in_an_hour();
        let signature = signer
            .sign_hash(&claim_digest(account, deadline, &rules))
            .await
            .unwrap();
        let format = ClaimFormat::Eip712;

        let mut tampered = signature.as_bytes().to_vec();
        tampered[0] ^= 1;
        assert!(
            format
                .validate_calldata(&encode(account, deadline, tampered, &a_leaf()), &rules)
                .is_err()
        );
        // 64-byte (ERC-2098) signatures: the escrow's ECDSA.recover rejects them
        let compact = encode(
            account,
            deadline,
            signature.as_erc2098().to_vec(),
            &a_leaf(),
        );
        assert!(format.validate_calldata(&compact, &rules).is_err());

        let data = encode(account, deadline, signature.as_bytes().to_vec(), &a_leaf());
        assert!(format.validate_calldata(&data, &rules).is_ok());
        let other_chain = Rules {
            chain_id: 2,
            ..rules.clone()
        };
        assert!(format.validate_calldata(&data, &other_chain).is_err());
        let other_escrow = Rules {
            escrow: Address::repeat_byte(0x78),
            ..rules.clone()
        };
        assert!(format.validate_calldata(&data, &other_escrow).is_err());
        let other_account = encode(
            Address::repeat_byte(0x99),
            deadline,
            signature.as_bytes().to_vec(),
            &a_leaf(),
        );
        assert!(format.validate_calldata(&other_account, &rules).is_err());
    }

    #[test]
    fn rejects_malformed_calldata() {
        assert!(ClaimFormat::from_calldata(&[]).is_err());
        assert!(ClaimFormat::from_calldata(&[0; 4]).is_err());

        let format = ClaimFormat::from_calldata(&SELECTOR).unwrap();
        assert!(
            format
                .validate_calldata(&SELECTOR, &rules(Address::repeat_byte(0x56)))
                .is_err()
        );
    }

    /// `rules` with a list of `account`'s leaf of `amount` and one other node, and `amount` as the minimum.
    fn with_list_of(rules: Rules, account: Address, amount: U256, sibling: B256) -> Rules {
        let mut encoded = [0u8; 64];
        encoded[..32].copy_from_slice(keccak256(account).as_slice());
        encoded[32..].copy_from_slice(&amount.to_be_bytes::<32>());
        let node = keccak256(keccak256(encoded));
        let (a, b) = if node <= sibling {
            (node, sibling)
        } else {
            (sibling, node)
        };
        Rules {
            root: keccak256([a.as_slice(), b.as_slice()].concat()),
            min_entitlement: amount,
            ..rules
        }
    }

    #[tokio::test]
    async fn validates_send_transaction_fields() {
        let signer = signer(1);
        let account = signer.address();
        let (amount, sibling) = (U256::from(1_000u64), B256::repeat_byte(7));
        let rules = with_list_of(rules(Address::repeat_byte(0x56)), account, amount, sibling);
        let data = encode_claim(
            &signer,
            account,
            in_an_hour(),
            &rules,
            &Leaf {
                amount,
                proof: vec![sibling],
            },
        )
        .await;
        let transaction = TransactionRequest::default()
            .with_from(account)
            .with_to(account)
            .with_input(data.clone());

        let validated = validate_send_transaction(transaction.clone(), &rules).unwrap();
        assert_eq!(validated.sender, account);
        assert_eq!(validated.claimant, keccak256(account));
        // a signed claim's allowance is the account's (its claimant), and it has no proof inputs
        assert_eq!(validated.proof_inputs, None);
        assert_eq!(validated.calldata, data);
        assert_eq!(validated.accepted_hash, keccak256(&data));

        let wrong_from = transaction.clone().with_from(Address::repeat_byte(0x99));
        assert!(validate_send_transaction(wrong_from, &rules).is_err());
        let wrong_to = transaction.clone().with_to(Address::repeat_byte(0x78));
        assert!(validate_send_transaction(wrong_to, &rules).is_err());
        let wrong_data = transaction.with_input(vec![]);
        assert!(validate_send_transaction(wrong_data, &rules).is_err());
    }

    #[tokio::test]
    async fn a_claim_needs_a_listed_leaf_at_the_minimum_before_any_rpc_call() {
        let signer = signer(1);
        let account = signer.address();
        let (amount, sibling) = (U256::from(1_000u64), B256::repeat_byte(7));
        let rules = with_list_of(rules(Address::repeat_byte(0x57)), account, amount, sibling);

        let request = |leaf: &Leaf| {
            let signer = signer.clone();
            let rules = rules.clone();
            let leaf = leaf.clone();
            async move {
                let data = encode_claim(&signer, account, in_an_hour(), &rules, &leaf).await;
                TransactionRequest::default()
                    .with_from(account)
                    .with_to(account)
                    .with_input(data)
            }
        };
        let listed = Leaf {
            amount,
            proof: vec![sibling],
        };
        let validated = validate_send_transaction(request(&listed).await, &rules).unwrap();
        assert_eq!(validated.leaf, listed);

        // the claim is signed with `rules`; it is checked against `checked`
        let error = |leaf: Leaf, checked: Rules| {
            let request = request(&leaf);
            async move {
                validate_send_transaction(request.await, &checked)
                    .err()
                    .unwrap()
                    .to_string()
            }
        };
        // a key that is not in the list (any fresh key), or a leaf with another amount
        assert!(
            error(
                Leaf {
                    amount,
                    proof: vec![]
                },
                rules.clone()
            )
            .await
            .contains("not in the migration list")
        );
        let other_amount = Leaf {
            amount: amount + U256::from(1),
            proof: vec![sibling],
        };
        assert!(
            error(other_amount, rules.clone())
                .await
                .contains("not in the migration list")
        );
        let other_root = Rules {
            root: B256::repeat_byte(9),
            ..rules.clone()
        };
        assert!(
            error(listed.clone(), other_root)
                .await
                .contains("not in the migration list")
        );
        // a listed leaf below the minimum
        let higher = Rules {
            min_entitlement: amount + U256::from(1),
            ..rules.clone()
        };
        assert!(
            error(listed, higher)
                .await
                .contains("below the relayer's minimum")
        );
    }
}
