#!/usr/bin/env bash
# Deploys the migration's contracts on Ethereum: a TimelockController whose only proposer, executor and canceller is
# the Safe, the L1Escrow implementation and its UUPS proxy (administered by the timelock, the Safe its guardian, who can
# pause the claims without the delay), and ZilToken, which mints the whole supply to the proxy. No root is set: claims open when the Safe schedules the first root through the timelock and
# executes it after the delay (scripts/governance.sh).
#
# The timelock, the implementation, the proxy and the token are created from one deployer in that nonce order, so
# their addresses are known before any of them exists: the implementation needs the token's address, the token the
# proxy's.
#
# Environment:
#   RPC            Ethereum JSON-RPC endpoint
#   DEPLOYER_KEY   private key of the deployer (pays the gas; has no role afterwards)
#   SAFE           the Safe: the timelock's proposer, executor and canceller. It must answer as a Safe (a threshold and
#                  owners, which are printed); code alone does not show one: on mainnet a test key can have code too
#                  (an EIP-7702 delegation)
#   TEST_SAFE      1: SAFE is a test key, not a Safe (rehearse.sh) [0]
#   MIN_DELAY      the timelock's minimum delay in seconds [172800, 48 h]
#   CLAIM_WINDOW   how far ahead an EIP-712 claim's deadline may lie, in seconds [604800, 7 days]; at least the
#                  claim app's 6-day claim lifetime (EscrowConfig.claimLifetime in app/lib/config.dart), or its claims would revert
#   FREEZE_WINDOW  how long the guardian's freeze stops the claims of one key, in seconds [604800, 7 days]; longer than
#                  MIN_DELAY, so that a correction of the key can be scheduled and executed before the freeze ends
#   OUT            where to write the addresses [deployment.json]
#   VERIFY         1: publish the source code on Etherscan and Sourcify afterwards (scripts/verify.sh, which needs
#                  ETHERSCAN_API_KEY; mainnet and Sepolia only) [0]
# Prints the addresses and writes them to OUT as JSON.
#
# The script cannot be resumed. Once its four contracts exist it prints their addresses; if a check fails after that,
# do not run it again, which would create a second token: check the contracts at those addresses instead.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
CONTRACTS=$(cd "$HERE/../contracts" && pwd)
: "${RPC:?RPC is required}" "${DEPLOYER_KEY:?DEPLOYER_KEY is required}" "${SAFE:?SAFE is required}"
MIN_DELAY=${MIN_DELAY:-172800}
CLAIM_WINDOW=${CLAIM_WINDOW:-604800}
FREEZE_WINDOW=${FREEZE_WINDOW:-604800}
OUT=${OUT:-deployment.json}
fail() { echo "CHECK FAILED: $*" >&2; exit 1; }
lower() { tr 'A-F' 'a-f'; }
[ "$CLAIM_WINDOW" -ge 518400 ] || fail "CLAIM_WINDOW $CLAIM_WINDOW is shorter than the claim app's 6-day claim lifetime"
[ "$FREEZE_WINDOW" -gt "$MIN_DELAY" ] \
  || fail "FREEZE_WINDOW $FREEZE_WINDOW is not longer than MIN_DELAY $MIN_DELAY: a frozen key's correction could not be executed in time"
# the contracts are compiled with the optimizer (contracts/foundry.toml): without it L1Escrow nears the 24,576-byte
# limit, and verify.sh compiles with the same settings, so an override (e.g. FOUNDRY_OPTIMIZER=false) is refused
[ "$(cd "$CONTRACTS" && forge config --json | jq -r .optimizer)" = true ] \
  || fail "the optimizer is off: contracts/foundry.toml sets optimizer = true; unset any FOUNDRY_OPTIMIZER override"


DEPLOYER=$(cast wallet address --private-key "$DEPLOYER_KEY")
# the Safe becomes the timelock's only proposer, executor and canceller and the escrow's guardian: an address that is
# not a Safe on this chain (mistyped, a Safe of another chain, a test key) must not get these roles
if [ "${TEST_SAFE:-0}" = 1 ]; then
  echo "warning: $SAFE is not checked to be a Safe (TEST_SAFE=1)" >&2
else
  THRESHOLD=$(cast call --rpc-url "$RPC" "$SAFE" 'getThreshold()(uint256)' 2>/dev/null | cut -d' ' -f1) || true
  OWNERS=$(cast call --rpc-url "$RPC" "$SAFE" 'getOwners()(address[])' 2>/dev/null) || true
  case "$THRESHOLD" in '' | 0 | *[!0-9]*) fail "$SAFE is not a Safe on this chain: it has no threshold (TEST_SAFE=1 for a test key)" ;; esac
  case "$OWNERS" in '' | '[]') fail "$SAFE is not a Safe on this chain: it has no owners (TEST_SAFE=1 for a test key)" ;; esac
  echo "Safe $SAFE: threshold $THRESHOLD of $(($(echo "$OWNERS" | tr -cd , | wc -c) + 1)) owners $OWNERS" >&2
fi

create() {   # <nonce> <contract path:name> [constructor args...] -> address
  local nonce=$1 what=$2; shift 2
  local args=()
  [ $# -gt 0 ] && args=(--constructor-args "$@")
  # the nonce is given, not fetched: a load-balanced RPC can return a stale one, which would resend a used nonce
  local addr
  addr=$(cd "$CONTRACTS" && forge create --broadcast --rpc-url "$RPC" --private-key "$DEPLOYER_KEY" --nonce "$nonce" \
    --json "$what" "${args[@]}" | jq -r .deployedTo)
  # the next deployment's gas estimate must see this contract: wait until the RPC (possibly load-balanced) has its code
  local seen=0
  for _ in $(seq 60); do [ "$(cast code --rpc-url "$RPC" "$addr")" != 0x ] && { seen=1; break; }; sleep 2; done
  [ $seen = 1 ] || fail "no code at $addr on $RPC"
  echo "$addr"
}

# the nonce is read once, before the first transaction: a load-balanced RPC can answer a later read from a node that
# has not seen the last transaction yet, which would shift every predicted address
NONCE=$(cast nonce --block pending --rpc-url "$RPC" "$DEPLOYER")
at() { cast compute-address "$DEPLOYER" --nonce "$1" | awk '{print $NF}'; }
TIMELOCK_AT=$(at "$NONCE"); IMPL_AT=$(at $((NONCE + 1))); PROXY_AT=$(at $((NONCE + 2))); TOKEN_AT=$(at $((NONCE + 3)))

TIMELOCK=$(create "$NONCE" lib/openzeppelin-contracts/contracts/governance/TimelockController.sol:TimelockController \
  "$MIN_DELAY" "[$SAFE]" "[$SAFE]" 0x0000000000000000000000000000000000000000)
[ "$(echo "$TIMELOCK" | lower)" = "$(echo "$TIMELOCK_AT" | lower)" ] \
  || fail "timelock at $TIMELOCK, expected $TIMELOCK_AT (another transaction from the deployer?)"

IMPL=$(create $((NONCE + 1)) src/L1Escrow_v1.sol:L1Escrow "$TOKEN_AT" "$CLAIM_WINDOW" "$FREEZE_WINDOW")
PROXY=$(create $((NONCE + 2)) lib/openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol:ERC1967Proxy \
  "$IMPL" "$(cast calldata 'initialize(address,address)' "$TIMELOCK" "$SAFE")")
TOKEN=$(create $((NONCE + 3)) src/ZilToken.sol:ZilToken "$PROXY")
[ "$(echo "$IMPL $PROXY $TOKEN" | lower)" = "$(echo "$IMPL_AT $PROXY_AT $TOKEN_AT" | lower)" ] \
  || fail "addresses $IMPL $PROXY $TOKEN, expected $IMPL_AT $PROXY_AT $TOKEN_AT (another transaction from the deployer, or one of these still pending: look at the deployer's transactions before deploying again)"

# From here on the four contracts exist, and a check that fails below does not undo them: deploying again would create
# a second token. So their addresses are printed first, and a failed check says so.
echo "created: timelock $TIMELOCK, implementation $IMPL, escrow $PROXY, token $TOKEN" >&2
fail() { echo "CHECK FAILED: $* (the contracts exist at the addresses printed above: do not deploy again, check them)" >&2; exit 1; }
# the checks read what the transactions above wrote: wait until the RPC (possibly load-balanced, with a node that lags)
# has shown the token's supply in the escrow three times in a row
seen=0
for _ in $(seq 60); do
  held=$(cast call --rpc-url "$RPC" "$TOKEN" 'balanceOf(address)(uint256)' "$PROXY" 2>/dev/null | cut -d' ' -f1) || held=
  if [ -n "$held" ] && [ "$held" != 0 ]; then seen=$((seen + 1)); else seen=0; fi
  [ $seen -lt 3 ] || break
  sleep 2
done

# checks: who owns and administers what, and that nothing can be claimed yet
call() {   # a read for the checks below; an RPC error is retried
  local out
  for _ in 1 2 3 4 5; do
    out=$(cast call --rpc-url "$RPC" "$@") && { echo "$out" | cut -d' ' -f1; return; }
    sleep 2
  done
  return 1
}
[ "$(call "$PROXY" 'paused()(bool)')" = false ] || fail "escrow paused"
[ "$(call "$PROXY" 'TOKEN()(address)' | lower)" = "$(echo "$TOKEN" | lower)" ] || fail "escrow token"
[ "$(call "$PROXY" 'DOMAIN()(uint256)')" = "$(cast chain-id --rpc-url "$RPC")" ] || fail "ZK domain"
[ "$(call "$PROXY" 'CLAIM_WINDOW()(uint64)')" = "$CLAIM_WINDOW" ] || fail "claim window"
[ "$(call "$PROXY" 'FREEZE_WINDOW()(uint64)')" = "$FREEZE_WINDOW" ] || fail "freeze window"
[ "$(call "$PROXY" 'root()(bytes32)')" = 0x0000000000000000000000000000000000000000000000000000000000000000 ] || fail "root is set"
[ "$(call "$TOKEN" 'balanceOf(address)(uint256)' "$PROXY")" = "$(call "$TOKEN" 'totalSupply()(uint256)')" ] || fail "escrow holds the supply"
[ "$(call "$TIMELOCK" 'getMinDelay()(uint256)')" = "$MIN_DELAY" ] || fail "timelock delay"
role() { cast keccak "$1"; }
has() { call "$TIMELOCK" 'hasRole(bytes32,address)(bool)' "$1" "$2"; }
for r in PROPOSER_ROLE EXECUTOR_ROLE CANCELLER_ROLE; do
  [ "$(has "$(role $r)" "$SAFE")" = true ] || fail "Safe lacks $r"
done
ADMIN=0x0000000000000000000000000000000000000000000000000000000000000000
[ "$(has $ADMIN "$DEPLOYER")" = false ] || fail "deployer administers the timelock"
[ "$(has $ADMIN "$TIMELOCK")" = true ] || fail "timelock does not administer itself"
GUARDIAN=$(role GUARDIAN_ROLE)
[ "$(call "$PROXY" 'GUARDIAN_ROLE()(bytes32)')" = "$GUARDIAN" ] || fail "escrow GUARDIAN_ROLE"
escrow_has() { call "$PROXY" 'hasRole(bytes32,address)(bool)' "$1" "$2"; }
[ "$(call "$PROXY" 'defaultAdmin()(address)' | lower)" = "$(echo "$TIMELOCK" | lower)" ] || fail "escrow's admin is not the timelock"
[ "$(call "$PROXY" 'pendingDefaultAdmin()(address,uint48)' | head -1)" = 0x0000000000000000000000000000000000000000 ] \
  || fail "escrow has a pending admin"
[ "$(call "$PROXY" 'defaultAdminDelay()(uint48)')" = 0 ] || fail "escrow's admin delay"
[ "$(escrow_has "$GUARDIAN" "$SAFE")" = true ] || fail "Safe is not the escrow's guardian"
[ "$(escrow_has $ADMIN "$SAFE")" = false ] || fail "Safe administers the escrow without the timelock"
[ "$(escrow_has $ADMIN "$DEPLOYER")$(escrow_has "$GUARDIAN" "$DEPLOYER")" = falsefalse ] || fail "deployer has an escrow role"
[ "$(call "$PROXY" 'getRoleAdmin(bytes32)(bytes32)' "$GUARDIAN")" = $ADMIN ] || fail "GUARDIAN_ROLE's admin role"
IMPL_SLOT=0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc
[ "$(cast parse-bytes32-address "$(cast storage --rpc-url "$RPC" "$PROXY" $IMPL_SLOT)" | lower)" = "$(echo "$IMPL" | lower)" ] || fail implementation
cast send -q --rpc-url "$RPC" --private-key "$DEPLOYER_KEY" "$IMPL" 'initialize(address,address)' "$DEPLOYER" "$DEPLOYER" 2>/dev/null \
  && fail "implementation can be initialized"

jq -n --arg timelock "$TIMELOCK" --arg escrow "$PROXY" --arg impl "$IMPL" --arg token "$TOKEN" --arg safe "$SAFE" \
  --argjson minDelay "$MIN_DELAY" --argjson window "$CLAIM_WINDOW" --argjson freeze "$FREEZE_WINDOW" \
  --argjson chainId "$(cast chain-id --rpc-url "$RPC")" \
  '{chainId: $chainId, escrow: $escrow, implementation: $impl, token: $token, timelock: $timelock, safe: $safe,
    minDelay: $minDelay, zkDomain: $chainId, claimWindow: $window, freezeWindow: $freeze}' | tee "$OUT"

if [ "${VERIFY:-0}" = 1 ]; then
  RPC=$RPC DEPLOYMENT=$OUT "$HERE/verify.sh"
fi
