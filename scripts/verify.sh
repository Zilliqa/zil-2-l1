#!/usr/bin/env bash
# Publishes the source code of a deployment (deploy.sh's JSON) on Etherscan and Sourcify: the timelock, the L1Escrow
# implementation (with the Groth16 verifier it inherits), the escrow's ERC1967 proxy and ZilToken, and on Etherscan
# links the proxy to the implementation. Run it from the commit that was deployed, so the build matches the deployed
# bytecode.
#
# Before submitting anything, it compiles each contract from the exact input it would submit (forge's standard JSON
# input, with solc as foundry.toml pins it) and compares the result plus the constructor arguments, byte for byte,
# with the contract's deployment transaction (found through Etherscan). The bytecode ends with the compiler's metadata
# hash, which covers the exact sources and settings, so an exact match is what Etherscan needs for an exact match and
# Sourcify for a full one; any difference stops the script before anything is published.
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
VERIFIERS=${VERIFIERS-etherscan sourcify}
fail() { echo "VERIFY FAILED: $*" >&2; exit 1; }

CHAIN=$(cast chain-id --rpc-url "$RPC")
case "$CHAIN" in
  1 | 11155111) ;;
  *) fail "chain $CHAIN: only Ethereum mainnet (1) and Sepolia (11155111) have Etherscan and Sourcify" ;;
esac
[ "$(jq -r .chainId "$DEPLOYMENT")" = "$CHAIN" ] || fail "$DEPLOYMENT is for chain $(jq -r .chainId "$DEPLOYMENT"), the RPC is chain $CHAIN"
get() { jq -er ".$1" "$DEPLOYMENT"; }
TIMELOCK=$(get timelock) IMPL=$(get implementation) PROXY=$(get escrow) TOKEN=$(get token) SAFE=$(get safe)
MIN_DELAY=$(get minDelay) CLAIM_WINDOW=$(get claimWindow) FREEZE_WINDOW=$(get freezeWindow)

# address | contract | ABI-encoded constructor arguments, as deploy.sh created them
CONTRACT_LIST=(
  "$TIMELOCK|lib/openzeppelin-contracts/contracts/governance/TimelockController.sol:TimelockController|$(cast abi-encode \
    'constructor(uint256,address[],address[],address)' "$MIN_DELAY" "[$SAFE]" "[$SAFE]" 0x0000000000000000000000000000000000000000)"
  "$IMPL|src/L1Escrow_v1.sol:L1Escrow|$(cast abi-encode 'constructor(address,uint64,uint64)' "$TOKEN" \
    "$CLAIM_WINDOW" "$FREEZE_WINDOW")"
  "$PROXY|lib/openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol:ERC1967Proxy|$(cast abi-encode \
    'constructor(address,bytes)' "$IMPL" "$(cast calldata 'initialize(address,address)' "$TIMELOCK" "$SAFE")")"
  "$TOKEN|src/ZilToken.sol:ZilToken|$(cast abi-encode 'constructor(address)' "$PROXY")"
)

cd "$CONTRACTS"
forge build -q
SOLC_VERSION=$(sed -n 's/^solc_version = "\(.*\)"/\1/p' foundry.toml)
SOLC=
for d in "$HOME/.local/share/svm" "$HOME/.svm"; do
  [ -x "$d/$SOLC_VERSION/solc-$SOLC_VERSION" ] && { SOLC=$d/$SOLC_VERSION/solc-$SOLC_VERSION; break; }
done
[ -n "$SOLC" ] || fail "solc $SOLC_VERSION not found (forge build installs it)"
export ETHERSCAN_API_KEY

creation_tx() {   # <address> -> its creation transaction's hash, from Etherscan
  curl -fsS "https://api.etherscan.io/v2/api?chainid=$CHAIN&module=contract&action=getcontractcreation&contractaddresses=$1&apikey=$ETHERSCAN_API_KEY" \
    | jq -er '.result[0].txHash'
}

echo "== compiling what would be submitted and comparing it with the deployments (nothing is published yet)"
lower() { tr 'A-F' 'a-f'; }
for c in "${CONTRACT_LIST[@]}"; do
  IFS='|' read -r addr name args <<< "$c"
  file=${name%%:*} contract=${name##*:}
  input_json=$(forge verify-contract --show-standard-json-input "$addr" "$name" --chain "$CHAIN") \
    || fail "$name: forge could not build its verification input"
  built=$(echo "$input_json" | jq '.settings.outputSelection = {"*": {"*": ["evm.bytecode.object"]}}' | "$SOLC" --standard-json \
    | jq -er --arg f "$file" --arg c "$contract" '.contracts[$f][$c].evm.bytecode.object') || fail "$name: solc failed"
  tx=$(creation_tx "$addr") || fail "$name at $addr: Etherscan does not know its creation transaction yet; try again in a minute"
  [ "$(cast tx --rpc-url "$RPC" "$tx" input | lower)" = "0x$(echo "$built${args#0x}" | lower)" ] \
    || fail "$name at $addr: its deployment ($tx) is not what the submitted source compiles to with these arguments"
  echo "$name at $addr: the submitted source compiles to its deployment ($tx)"
done

SOLC_LONG=$("$SOLC" --version | sed -n 's/^Version: \([0-9.]*+commit\.[0-9a-f]*\).*/\1/p')
# Sourcify through its v2 API (forge 1.2's client uses the retired one), with the same standard JSON input as the
# check above; an exact match is required, a partial one fails the script
sourcify() {   # <address> <path:Contract>
  local addr=$1 name=$2 req job status match
  req=$(forge verify-contract --show-standard-json-input "$addr" "$name" --chain "$CHAIN" \
    | jq --arg v "$SOLC_LONG" --arg c "$name" --arg tx "$(creation_tx "$addr")" \
      '{stdJsonInput: ., compilerVersion: $v, contractIdentifier: $c, creationTransactionHash: $tx}')
  # through stdin: the escrow's input (~280 KB) is longer than a single command-line argument may be
  job=$(echo "$req" | curl -fsS -X POST -H 'content-type: application/json' --data-binary @- \
    "https://sourcify.dev/server/v2/verify/$CHAIN/$addr" | jq -er .verificationId) || fail "$name at $addr: Sourcify refused the submission"
  for _ in $(seq 60); do
    status=$(curl -fsS "https://sourcify.dev/server/v2/verify/$job")
    [ "$(echo "$status" | jq -r .isJobCompleted)" = true ] && break
    sleep 5
  done
  match=$(echo "$status" | jq -r '.contract.match // empty')
  [ "$match" = exact_match ] \
    || fail "$name at $addr on Sourcify: ${match:-no match} $(echo "$status" | jq -c '.error // empty')"
  echo "$name at $addr: exact match on Sourcify"
}

for v in $VERIFIERS; do
  echo "== publishing on $v"
  for c in "${CONTRACT_LIST[@]}"; do
    IFS='|' read -r addr name args <<< "$c"
    case "$v" in
      etherscan)
        forge verify-contract "$addr" "$name" --chain "$CHAIN" --verifier etherscan --constructor-args "$args" \
          --watch --retries 10 --delay 15 || fail "$name at $addr on Etherscan" ;;
      sourcify) sourcify "$addr" "$name" ;;
      *) fail "unknown verifier $v" ;;
    esac
  done
done
if [[ " $VERIFIERS " == *" etherscan "* ]]; then
  # link the proxy to its implementation, so its page offers "Read as Proxy" / "Write as Proxy" with the escrow's ABI
  guid=$(curl -fsS -X POST "https://api.etherscan.io/v2/api?chainid=$CHAIN&module=contract&action=verifyproxycontract&apikey=$ETHERSCAN_API_KEY" \
    --data-urlencode "address=$PROXY" --data-urlencode "expectedimplementation=$IMPL" | jq -er .result) \
    || fail "Etherscan refused to link the proxy $PROXY"
  result=
  for _ in $(seq 20); do
    sleep 5
    result=$(curl -fsS "https://api.etherscan.io/v2/api?chainid=$CHAIN&module=contract&action=checkproxyverification&guid=$guid&apikey=$ETHERSCAN_API_KEY" | jq -r .result)
    [[ "$result" == *"successfully updated"* ]] && break
  done
  [[ "$result" == *"successfully updated"* ]] || fail "Etherscan did not link the proxy $PROXY: $result"
  echo "Etherscan: $PROXY is linked to its implementation (Read/Write as Proxy)"
fi
[ -n "$VERIFIERS" ] && echo "published on: $VERIFIERS"
