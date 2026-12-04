#!/usr/bin/env bash
# Publishes the source code of a deployment (deploy.sh's JSON) on Etherscan and Sourcify: the timelock, the L1Escrow
# implementation (with the Groth16 verifier it inherits), the escrow's ERC1967 proxy and ZilToken, and on Etherscan
# links the proxy to the implementation it runs. Run it from the commit that was deployed, so the build matches the
# deployed bytecode. With IMPLEMENTATION, it publishes only that implementation, one that upgrade.sh deployed later
# (run it from that implementation's commit, recorded in DEPLOYMENT); with LINK_ONLY=1, it only links the proxy on
# Etherscan to the implementation it runs now (upgrade.sh finish, once an upgrade has executed).
#
# Before submitting anything, it compiles each contract from the exact input it would submit (forge's standard JSON
# input, with solc as foundry.toml pins it) and compares the result plus the constructor arguments, byte for byte,
# with the contract's deployment transaction (found through Etherscan). The bytecode ends with the compiler's metadata
# hash, which covers the exact sources and settings, so an exact match is what Etherscan needs for an exact match and
# Sourcify for a full one; any difference stops the script before anything is published.
#
#   verify.sh          publishes, with the settings below as environment variables (it takes no arguments)
#   verify.sh -h       prints this help and does nothing else
#
# Environment:
#   RPC                Ethereum JSON-RPC endpoint of the chain the deployment is on (mainnet or Sepolia)
#   ETHERSCAN_API_KEY  Etherscan API key (one key covers mainnet and Sepolia); needed for Sourcify too, since the
#                      contracts' creation transactions are looked up on Etherscan
#   DEPLOYMENT         deploy.sh's JSON [deployment.json]
#   VERIFIERS          where to publish, of "etherscan sourcify" [etherscan sourcify]
#   IMPLEMENTATION     publish only this implementation, one of DEPLOYMENT's upgrades [unset: the whole deployment]
#   LINK_ONLY          1: publish nothing, only link the proxy on Etherscan to its current implementation [0]
set -euo pipefail

help() { sed -n "2,$(( $(grep -n '^set -euo pipefail' "$0" | cut -d: -f1) - 1 ))p" "$0" | sed -E 's/^# ?//'; }
case "${1:-}" in -h | --help | help) help; exit 0 ;; esac
[ $# = 0 ] || { echo "verify.sh takes no arguments: its settings are environment variables (verify.sh -h)" >&2; exit 2; }

HERE=$(cd "$(dirname "$0")" && pwd)
CONTRACTS=$(cd "$HERE/../contracts" && pwd)
for v in RPC ETHERSCAN_API_KEY; do
  [ -n "${!v:-}" ] || { echo "verify.sh: $v is required (verify.sh -h lists the settings)" >&2; exit 2; }
done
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

# the implementation the proxy runs now: the one Etherscan's "Read/Write as Proxy" must show
CURRENT_IMPL=$(cast parse-bytes32-address "$(cast storage --rpc-url "$RPC" "$PROXY" \
  0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc)")

link_proxy() {   # on Etherscan: the proxy's page offers "Read as Proxy" / "Write as Proxy" with its implementation's ABI
  local guid result
  guid=$(curl -fsS -X POST "https://api.etherscan.io/v2/api?chainid=$CHAIN&module=contract&action=verifyproxycontract&apikey=$ETHERSCAN_API_KEY" \
    --data-urlencode "address=$PROXY" --data-urlencode "expectedimplementation=$CURRENT_IMPL" | jq -er .result) \
    || fail "Etherscan refused to link the proxy $PROXY"
  result=
  for _ in $(seq 20); do
    sleep 5
    result=$(curl -fsS "https://api.etherscan.io/v2/api?chainid=$CHAIN&module=contract&action=checkproxyverification&guid=$guid&apikey=$ETHERSCAN_API_KEY" | jq -r .result)
    [[ "$result" == *"successfully updated"* ]] && break
  done
  [[ "$result" == *"successfully updated"* ]] || fail "Etherscan did not link the proxy $PROXY: $result"
  echo "Etherscan: $PROXY is linked to its implementation $CURRENT_IMPL (Read/Write as Proxy)"
}
if [ "${LINK_ONLY:-0}" = 1 ]; then
  link_proxy
  exit 0
fi

# address | contract | ABI-encoded constructor arguments, as deploy.sh (or upgrade.sh) created them
CONTRACT_LIST=(
  "$TIMELOCK|lib/openzeppelin-contracts/contracts/governance/TimelockController.sol:TimelockController|$(cast abi-encode \
    'constructor(uint256,address[],address[],address)' "$MIN_DELAY" "[$SAFE]" "[$SAFE]" 0x0000000000000000000000000000000000000000)"
  "$IMPL|src/L1Escrow_v1.sol:L1Escrow|$(cast abi-encode 'constructor(address,uint64,uint64)' "$TOKEN" \
    "$CLAIM_WINDOW" "$FREEZE_WINDOW")"
  "$PROXY|lib/openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol:ERC1967Proxy|$(cast abi-encode \
    'constructor(address,bytes)' "$IMPL" "$(cast calldata 'initialize(address,address)' "$TIMELOCK" "$SAFE")")"
  "$TOKEN|src/ZilToken.sol:ZilToken|$(cast abi-encode 'constructor(address)' "$PROXY")"
)
if [ -n "${IMPLEMENTATION:-}" ]; then
  UPGRADE=$(jq -ec --arg impl "$(echo "$IMPLEMENTATION" | tr 'A-F' 'a-f')" \
    '.upgrades // [] | map(select(.implementation == $impl)) | first' "$DEPLOYMENT") \
    || fail "$IMPLEMENTATION is not one of $DEPLOYMENT's upgrades (upgrade.sh deploy records them)"
  [ "$(git -C "$HERE" rev-parse HEAD)" = "$(echo "$UPGRADE" | jq -r .commit)" ] \
    || echo "warning: this checkout is not $(echo "$UPGRADE" | jq -r .commit), the commit $IMPLEMENTATION was deployed from" >&2
  CONTRACT_LIST=("$(echo "$UPGRADE" | jq -r '"\(.implementation)|\(.contract)|\(.constructorArgs)"')")
fi

cd "$CONTRACTS"
forge build -q
SOLC_VERSION=$(sed -n 's/^solc_version = "\(.*\)"/\1/p' foundry.toml)
SOLC=
for d in "$HOME/.local/share/svm" "$HOME/.svm"; do
  [ -x "$d/$SOLC_VERSION/solc-$SOLC_VERSION" ] && { SOLC=$d/$SOLC_VERSION/solc-$SOLC_VERSION; break; }
done
[ -n "$SOLC" ] || fail "solc $SOLC_VERSION not found (forge build installs it)"
export ETHERSCAN_API_KEY

creation_tx() {   # <address> -> its creation transaction's hash, from Etherscan, which indexes it a while after it is mined
  local tx
  for _ in $(seq 30); do
    tx=$(curl -fsS "https://api.etherscan.io/v2/api?chainid=$CHAIN&module=contract&action=getcontractcreation&contractaddresses=$1&apikey=$ETHERSCAN_API_KEY" \
      | jq -er '.result[0].txHash' 2>/dev/null) && { echo "$tx"; return; }
    sleep 10
  done
  return 1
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
  tx=$(creation_tx "$addr") || fail "$name at $addr: Etherscan has not indexed its creation transaction after 5 minutes"
  [ "$(cast tx --rpc-url "$RPC" "$tx" input | lower)" = "0x$(echo "$built${args#0x}" | lower)" ] \
    || fail "$name at $addr: its deployment ($tx) is not what the submitted source compiles to with these arguments"
  echo "$name at $addr: the submitted source compiles to its deployment ($tx)"
done

SOLC_LONG=$("$SOLC" --version | sed -n 's/^Version: \([0-9.]*+commit\.[0-9a-f]*\).*/\1/p')
# Sourcify through its v2 API (forge 1.2's client uses the retired one), with the same standard JSON input as the
# check above; an exact match is required, a partial one fails the script
sourcify() {   # <address> <path:Contract>
  local addr=$1 name=$2 req job= status match
  req=$(forge verify-contract --show-standard-json-input "$addr" "$name" --chain "$CHAIN" \
    | jq --arg v "$SOLC_LONG" --arg c "$name" --arg tx "$(creation_tx "$addr")" \
      '{stdJsonInput: ., compilerVersion: $v, contractIdentifier: $c, creationTransactionHash: $tx}')
  # through stdin: the escrow's input (~280 KB) is longer than a single command-line argument may be
  case "$(curl -fsS "https://sourcify.dev/server/v2/contract/$CHAIN/$addr" | jq -r '.match // empty')" in
    exact_match)
      echo "$name at $addr: exact match on Sourcify (already)"
      return ;;
    match)
      # Sourcify matches a fresh deployment of an unmodified OpenZeppelin contract (the timelock, the proxy) with
      # another source of the same bytecode within a minute, as a partial match, and does not replace that with an
      # exact one ("already_verified"). For our own contracts only an exact match is acceptable.
      [[ $name == lib/openzeppelin-contracts/* ]] \
        || fail "$name at $addr on Sourcify: only a partial match, which Sourcify does not replace"
      echo "$name at $addr: partial match on Sourcify (another source of OpenZeppelin's bytecode; Sourcify keeps it)"
      return ;;
  esac
  # Sourcify refuses a submission now and then (a busy server, or a creation transaction it has not seen yet): retried
  local response=
  for _ in $(seq 6); do
    response=$(echo "$req" | curl -sS -X POST -H 'content-type: application/json' --data-binary @- \
      "https://sourcify.dev/server/v2/verify/$CHAIN/$addr") || response=
    job=$(echo "$response" | jq -er .verificationId 2>/dev/null) && break
    sleep 20
  done
  [ -n "$job" ] || fail "$name at $addr: Sourcify refused the submission: $response"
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
        # submitted even when Etherscan already shows the contract as verified: for a contract whose bytecode it has
        # seen at another address, that is only a Similar Match, which is not this contract's own verification and
        # with which Etherscan refuses to link the proxy. A contract with its own verification answers "already
        # verified", and forge exits 0
        forge verify-contract "$addr" "$name" --chain "$CHAIN" --verifier etherscan --constructor-args "$args" \
          --skip-is-verified-check --watch --retries 10 --delay 15 || fail "$name at $addr on Etherscan" ;;
      sourcify) sourcify "$addr" "$name" ;;
      *) fail "unknown verifier $v" ;;
    esac
  done
done
# the proxy is linked to the implementation it runs; an upgrade's implementation, before the upgrade executes, is not it
if [[ " $VERIFIERS " == *" etherscan "* ]]; then
  if [ -z "${IMPLEMENTATION:-}" ] || [ "$(echo "$CURRENT_IMPL" | tr 'A-F' 'a-f')" = "$(echo "$IMPLEMENTATION" | tr 'A-F' 'a-f')" ]; then
    link_proxy
  else
    echo "Etherscan: the proxy still runs $CURRENT_IMPL; upgrade.sh finish links it once the upgrade has executed"
  fi
fi
[ -n "$VERIFIERS" ] && echo "published on: $VERIFIERS"
