#!/usr/bin/env bash
# Publishes the source code of a deployment (deploy.sh's JSON) on Etherscan and Sourcify: the timelock, the L1Escrow
# implementation (with the Groth16 verifier it inherits), the escrow's ERC1967 proxy and ZilToken. Run it from the
# commit that was deployed, so the build matches the deployed bytecode.
#
# Before submitting anything, `forge verify-bytecode` compares each contract's creation and runtime bytecode with
# this build; a contract that does not match exactly stops the script, so nothing is published as a partial match.
# A contract that a verifier already has is skipped there.
#
# Environment:
#   RPC                Ethereum JSON-RPC endpoint of the chain the deployment is on (mainnet or Sepolia)
#   ETHERSCAN_API_KEY  Etherscan API key (one key covers mainnet and Sepolia)
#   DEPLOYMENT         deploy.sh's JSON [deployment.json]
#   VERIFIERS          where to publish, of "etherscan sourcify" [etherscan sourcify]
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
CONTRACTS=$(cd "$HERE/../contracts" && pwd)
: "${RPC:?RPC is required}" "${ETHERSCAN_API_KEY:?ETHERSCAN_API_KEY is required}"
DEPLOYMENT=$(realpath "${DEPLOYMENT:-deployment.json}")
VERIFIERS=${VERIFIERS:-etherscan sourcify}
fail() { echo "VERIFY FAILED: $*" >&2; exit 1; }

CHAIN=$(cast chain-id --rpc-url "$RPC")
case "$CHAIN" in
  1 | 11155111) ;;
  *) fail "chain $CHAIN: only Ethereum mainnet (1) and Sepolia (11155111) have Etherscan and Sourcify" ;;
esac
[ "$(jq -r .chainId "$DEPLOYMENT")" = "$CHAIN" ] || fail "$DEPLOYMENT is for chain $(jq -r .chainId "$DEPLOYMENT"), the RPC is chain $CHAIN"
get() { jq -er ".$1" "$DEPLOYMENT"; }
TIMELOCK=$(get timelock) IMPL=$(get implementation) PROXY=$(get escrow) TOKEN=$(get token) SAFE=$(get safe)
MIN_DELAY=$(get minDelay) CLAIM_WINDOW=$(get claimWindow)

# address | contract | ABI-encoded constructor arguments, as deploy.sh created them
CONTRACT_LIST=(
  "$TIMELOCK|lib/openzeppelin-contracts/contracts/governance/TimelockController.sol:TimelockController|$(cast abi-encode \
    'constructor(uint256,address[],address[],address)' "$MIN_DELAY" "[$SAFE]" "[$SAFE]" 0x0000000000000000000000000000000000000000)"
  "$IMPL|src/L1Escrow_v1.sol:L1Escrow|$(cast abi-encode 'constructor(address,uint64)' "$TOKEN" "$CLAIM_WINDOW")"
  "$PROXY|lib/openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol:ERC1967Proxy|$(cast abi-encode \
    'constructor(address,bytes)' "$IMPL" "$(cast calldata 'initialize(address,address)' "$TIMELOCK" "$SAFE")")"
  "$TOKEN|src/ZilToken.sol:ZilToken|$(cast abi-encode 'constructor(address)' "$PROXY")"
)

cd "$CONTRACTS"
forge build -q
export ETHERSCAN_API_KEY

echo "== checking the deployed bytecode against this build (nothing is published yet)"
for c in "${CONTRACT_LIST[@]}"; do
  IFS='|' read -r addr name args <<< "$c"
  report=$(forge verify-bytecode "$addr" "$name" --rpc-url "$RPC" --constructor-args "$args" \
    --etherscan-api-key "$ETHERSCAN_API_KEY" --json) || fail "$name at $addr: forge verify-bytecode failed"
  # one result per bytecode type (creation, runtime); each must be a full match
  echo "$report" | jq -e 'all(.[]; .match_type == "full")' > /dev/null \
    || fail "$name at $addr does not fully match this build: $(echo "$report" | jq -c '[.[] | {bytecode_type, match_type}]')"
  echo "$name at $addr: full match"
done

for v in $VERIFIERS; do
  echo "== publishing on $v"
  for c in "${CONTRACT_LIST[@]}"; do
    IFS='|' read -r addr name args <<< "$c"
    forge verify-contract "$addr" "$name" --chain "$CHAIN" --verifier "$v" --constructor-args "$args" \
      --watch --retries 10 --delay 15 || fail "$name at $addr on $v"
  done
done
echo "published on: $VERIFIERS. On Etherscan, mark $PROXY as a proxy (\"Is this a proxy?\") to show the escrow's functions."
