use alloy::{
    primitives::{Address, U256},
    sol,
    sol_types::SolCall,
};
use rust_rapidsnark::groth16_verify_wrapper;

use crate::claim_format::Leaf;

sol! {
    /// L1Escrow's ZK claim: the ZKP app's proof and the legacy account's leaf.
    function claim(
            uint256[2] calldata pA,
            uint256[2][2] calldata pB,
            uint256[2] calldata pC,
            uint256[4] calldata pubSignals,
            uint256 leafAmount,
            bytes32[] calldata proof
    );
}

pub(crate) const SELECTOR: [u8; 4] = claimCall::SELECTOR;

const VKEY: &str = include_str!("../groth16_final.vkey"); // extracted from the ZKP app

/// The legacy account the proof is for, and the destination it commits to.
pub(crate) fn extract_accounts(calldata: &[u8]) -> anyhow::Result<(Address, Address)> {
    let c = claimCall::abi_decode_validate(calldata)?;
    let sender = Address::from_word(c.pubSignals[0].into());
    let destination = Address::from_word(c.pubSignals[1].into());
    Ok((sender, destination))
}

pub(crate) fn extract_leaf(calldata: &[u8]) -> anyhow::Result<Leaf> {
    let c = claimCall::abi_decode_validate(calldata)?;
    Ok(Leaf { amount: c.leafAmount, proof: c.proof })
}

/// The proof's public inputs, [oldAddress, newAddress, domain, isHardened]: what the escrow records a paid proof by.
pub(crate) fn public_inputs(calldata: &[u8]) -> anyhow::Result<[U256; 4]> {
    Ok(claimCall::abi_decode_validate(calldata)?.pubSignals)
}

pub(crate) fn validate_calldata(calldata: &[u8], zk_domain: U256) -> anyhow::Result<()> {
    let c = claimCall::abi_decode_validate(calldata)?;
    #[allow(non_snake_case)]
    let (pA, pB, pC, pubSignals) = (c.pA, c.pB, c.pC, c.pubSignals);

    let proof = serde_json::json!({
        "pi_a": [pA[0].to_string(), pA[1].to_string(), "1"],
        "pi_b": [
            [pB[0][1].to_string(), pB[0][0].to_string()],
            [pB[1][1].to_string(), pB[1][0].to_string()],
            ["1", "0"],
        ],
        "pi_c": [pC[0].to_string(), pC[1].to_string(), "1"],
        "protocol": "groth16",
        "curve": "bn128",
    });
    let domain = pubSignals[2];
    anyhow::ensure!(domain == zk_domain, "domain {domain} is invalid, expected {zk_domain}");

    let inputs = serde_json::json!(
        pubSignals
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>()
    );

    let valid = groth16_verify_wrapper(&proof.to_string(), &inputs.to_string(), VKEY)?;
    anyhow::ensure!(valid, "failed groth16 check");
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::str::FromStr;

    use alloy::{
        network::TransactionBuilder,
        primitives::{Address, B256, keccak256},
        rpc::types::TransactionRequest,
        sol_types::SolValue,
    };

    use super::*;
    use crate::{ClaimFormat, MAX_RPC_BODY_BYTES, claim_format::Rules, validate_send_transaction};

    /// The call the ZKP app produces: its proof without a leaf.
    mod zkp_app {
        alloy::sol! {
            function claim(uint256[2] calldata pA, uint256[2][2] calldata pB, uint256[2] calldata pC, uint256[4] calldata pubSignals);
        }
    }

    fn rules(escrow: Address) -> Rules {
        Rules { root: B256::ZERO, min_entitlement: U256::ZERO, chain_id: 1, escrow, claim_window: 7 * 86_400, zk_domain: U256::from(0x8001) }
    }

    /// The ZKP app's proof below, for SOURCE -> DESTINATION and domain 32769.
    // 0xcf1c946110ad51b1a2e626006736729bb6aa8da81d2b6f50c4e5659640ff4505c20c0fe01cf3e6ef79253666ad947220b05345dc3a6df062c94564b3dc3d943a1933e59e18ddba15f3fc3eef43815fc22e77346d5f05a21fd01a00a9de44d96b063ca9a0195d98bfc70e7f966f574fe91141085d88f83000b04ca5e6ad06ffcdb761af071a344d11b708b30d11928aaa7455005fe1c5e682a7c41e6a7686259c00ce382927389057c7e65c0733f46de3d2dd65295e4e6a7395e7811dfe2fa0083cb5ed41125daffad3572ed861cd24bd25d75d9e8641f212fb1d58f3bd2fab1a9b253d24294c58c89f4292eab4389cca78852e8f6646f633432c8935bd77bd1c12873572000000000000000000000000680ffaeb3f8d74072d1a202d57ac8df8fada5fdf0000000000000000000000000ca4cc82200c60da9da0ddef4e7c58b1b9464fd700000000000000000000000000000000000000000000000000000000000080010000000000000000000000000000000000000000000000000000000000000001
    const VALID_LEGACY_CALLDATA: &str = concat!(
        "0xcf1c9461",
        "10ad51b1a2e626006736729bb6aa8da81d2b6f50c4e5659640ff4505c20c0fe0",
        "1cf3e6ef79253666ad947220b05345dc3a6df062c94564b3dc3d943a1933e59e",
        "18ddba15f3fc3eef43815fc22e77346d5f05a21fd01a00a9de44d96b063ca9a0",
        "195d98bfc70e7f966f574fe91141085d88f83000b04ca5e6ad06ffcdb761af07",
        "1a344d11b708b30d11928aaa7455005fe1c5e682a7c41e6a7686259c00ce3829",
        "27389057c7e65c0733f46de3d2dd65295e4e6a7395e7811dfe2fa0083cb5ed41",
        "125daffad3572ed861cd24bd25d75d9e8641f212fb1d58f3bd2fab1a9b253d24",
        "294c58c89f4292eab4389cca78852e8f6646f633432c8935bd77bd1c12873572",
        "000000000000000000000000680ffaeb3f8d74072d1a202d57ac8df8fada5fdf",
        "0000000000000000000000000ca4cc82200c60da9da0ddef4e7c58b1b9464fd7",
        "0000000000000000000000000000000000000000000000000000000000008001",
        "0000000000000000000000000000000000000000000000000000000000000001",
    );

    const SOURCE: &str = "0x680ffaeb3f8d74072d1a202d57ac8df8fada5fdf";
    const DESTINATION: &str = "0x0ca4cc82200c60da9da0ddef4e7c58b1b9464fd7";

    fn hex(hex: &str) -> Vec<u8> {
        alloy::hex::decode(hex.strip_prefix("0x").unwrap_or(hex)).unwrap()
    }

    /// The escrow's ZK claim: the ZKP app's proof with `leaf` appended, as the claim app encodes it.
    fn escrow_claim(leaf: &Leaf) -> Vec<u8> {
        let c = zkp_app::claimCall::abi_decode_validate(&hex(VALID_LEGACY_CALLDATA)).unwrap();
        claimCall { pA: c.pA, pB: c.pB, pC: c.pC, pubSignals: c.pubSignals, leafAmount: leaf.amount, proof: leaf.proof.clone() }
            .abi_encode()
    }

    fn a_leaf() -> Leaf {
        Leaf { amount: U256::from(5u64), proof: vec![B256::repeat_byte(7)] }
    }

    #[test]
    fn accepts_the_zkp_apps_proof_and_extracts_its_accounts_and_leaf() {
        let data = escrow_claim(&a_leaf());
        let format = ClaimFormat::from_calldata(&data).unwrap();
        assert_eq!(format, ClaimFormat::Groth16);
        assert!(format.validate_calldata(&data, &rules(Address::ZERO)).is_ok());
        let accounts = (Address::from_str(SOURCE).unwrap(), Address::from_str(DESTINATION).unwrap());
        assert_eq!(format.extract_accounts(&data).unwrap(), accounts);
        assert_eq!(format.extract_leaf(&data).unwrap(), a_leaf());
    }

    /// A paid proof is public: anyone can send it again. Counted by account, that would use up the allowance of the
    /// holder's new proof, which is how a correction of a legacy account that has claimed is claimed.
    #[test]
    fn a_zk_claims_allowance_is_counted_by_its_public_inputs() {
        let (source, destination) = (Address::from_str(SOURCE).unwrap(), Address::from_str(DESTINATION).unwrap());
        // a list of this one leaf: its hash is the root
        let leaf = Leaf { amount: U256::from(1_000u64), proof: vec![] };
        let mut encoded = [0u8; 64];
        encoded[..32].copy_from_slice(keccak256(source).as_slice());
        encoded[32..].copy_from_slice(&leaf.amount.to_be_bytes::<32>());
        let rules = Rules { root: keccak256(keccak256(encoded)), ..rules(Address::ZERO) };

        let data = escrow_claim(&leaf);
        let request = TransactionRequest::default().with_from(source).with_to(destination).with_input(data.clone());
        let validated = validate_send_transaction(request, &rules).unwrap();
        let inputs = [
            U256::from_be_slice(source.as_slice()),
            U256::from_be_slice(destination.as_slice()),
            U256::from(0x8001),
            U256::from(1),
        ];
        assert_eq!(validated.proof_inputs, Some(inputs));
        // the escrow's own record of a paid proof: keccak256(abi.encode(pubSignals))
        assert_eq!(validated.allowance, keccak256(inputs.abi_encode()));
        assert_ne!(validated.allowance, validated.claimant);

        let allowance = |data: &[u8]| keccak256(public_inputs(data).unwrap().abi_encode());
        // other proof bytes for the same public inputs share the allowance (pA is the claim's first word)
        let mut other_bytes = data.clone();
        other_bytes[4 + 31] ^= 1;
        assert_eq!(allowance(&other_bytes), validated.allowance);
        // another destination has its own (pubSignals[1] is the claim's 10th word)
        let mut other_destination = data;
        other_destination[4 + 9 * 32 + 31] ^= 1;
        assert_ne!(allowance(&other_destination), validated.allowance);
    }

    #[test]
    fn rejects_a_tampered_public_signal_and_another_domain() {
        // pubSignals[3] (isHardened) is the claim's 12th word
        let mut data = escrow_claim(&a_leaf());
        data[4 + 11 * 32 + 31] ^= 1;
        assert!(validate_calldata(&data, U256::from(0x8001)).is_err());

        // a proof for 32769 is refused by an escrow that expects another domain
        let data = escrow_claim(&a_leaf());
        assert!(validate_calldata(&data, U256::from(1)).is_err());
    }

    #[test]
    fn rejects_malformed_calldata() {
        assert!(validate_calldata(&[0; 4], U256::from(0x8001)).is_err());
        assert!(validate_calldata(&[], U256::from(0x8001)).is_err());
        // the ZKP app's own call is not the escrow's claim
        assert!(ClaimFormat::from_calldata(&hex(VALID_LEGACY_CALLDATA)).is_err());

        let mut malformed = SELECTOR.to_vec();
        malformed.extend_from_slice(&[0; 13 * 32]);
        let format = ClaimFormat::from_calldata(&malformed).unwrap();
        assert_eq!(format, ClaimFormat::Groth16);
        assert!(format.validate_calldata(&malformed, &rules(Address::repeat_byte(0x56))).is_err());
    }

    /// The largest claims, as the app sends them, fit the body limit.
    #[test]
    fn the_largest_requests_fit_the_body_limit() {
        let account = format!("{:#x}", Address::repeat_byte(0xab));
        let data = escrow_claim(&Leaf { amount: U256::MAX, proof: vec![B256::repeat_byte(7); 40] });
        let request = serde_json::json!({
            "jsonrpc": "2.0", "id": 1, "method": "zil_sendTransaction",
            "params": [{"from": account, "to": account, "data": alloy::hex::encode_prefixed(&data)}],
        })
        .to_string();
        assert!(request.len() <= MAX_RPC_BODY_BYTES as usize);
    }
}
