#!/usr/bin/env bash
# Deploys the migration's contracts on Ethereum: a TimelockController whose only proposer, executor and canceller is
# the Safe, the L1Escrow implementation and its UUPS proxy (administered by the timelock, the Safe its guardian, who can
# pause the claims without the delay), and ZilToken, which mints the whole supply to the proxy. No root is set: claims open when the Safe schedules the first root through the timelock and
# executes it after the delay (scripts/governance.sh).
#
#   deploy.sh          deploys, with the settings below as environment variables (it takes no arguments)
#   deploy.sh -h       prints this help and does nothing else
#
# Before its first transaction it prints the chain, the deployer, the Safe and the settings, and deploys only after a
# confirmation: typing "deploy" at the prompt, or CONFIRM=1 (for scripts).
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
#   MIN_DELAY      the timelock's minimum delay in seconds [172800, 48 h]; on Ethereum mainnet (chain 1, other than
#                  a local anvil) it must be at least 48 h, unless SHORT_DELAY=1
#   CLAIM_WINDOW   how far ahead an EIP-712 claim's deadline may lie, in seconds [604800, 7 days]; at least the
#                  claim app's 6-day claim lifetime (EscrowConfig.claimLifetime in app/lib/config.dart), or its claims would revert
#   FREEZE_WINDOW  how long the guardian's freeze stops the claims of one key, in seconds [604800, 7 days]; at least
#                  MIN_DELAY plus FREEZE_MARGIN, so that a correction of the key can be scheduled and executed before
#                  the freeze ends
#   FREEZE_MARGIN  the time governance.sh leaves to execute a lowering before its key's freeze ends, in seconds
#                  [86400, 1 day]
#   DEPLOYMENT     where to write the addresses, the file that governance.sh, verify.sh and upgrade.sh read
#                  [deployment.json] (OUT is accepted as an older name)
#   VERIFY         1: publish the source code on Etherscan and Sourcify afterwards (scripts/verify.sh, which needs
#                  ETHERSCAN_API_KEY; mainnet and Sepolia only) [0]
#   CONFIRM        1: deploy without the prompt [0]
# Prints the addresses and writes them to DEPLOYMENT as JSON. Amounts and windows are in seconds; addresses are 0x….
#
# If the script stops (a failed transaction, an RPC error, a check that fails), run it again with the same settings.
# Before its first transaction it records the deployer's nonce and the settings in DEPLOYMENT.incomplete, and a later run
# continues from that record: a nonce makes an address once, so it creates only the contracts that do not exist yet,
# never a second set, and then repeats the checks. It continues only with the contracts the deployment was begun with:
# the record holds a hash of their build, and a run from other code is refused. A check that fails every time means
# the deployment is wrong: do not use it; find and fix the cause, then remove DEPLOYMENT.incomplete and run the script again.
# Removing DEPLOYMENT.incomplete abandons the deployment it records (its contracts stay on the chain, unused), and the next
# run deploys a new set. An existing DEPLOYMENT is a complete deployment and is not overwritten. The deployer must send no
# other transaction until the deployment is complete: its next four nonces are the four contracts.
set -euo pipefail

help() { sed -n "2,$(( $(grep -n '^set -euo pipefail' "$0" | cut -d: -f1) - 1 ))p" "$0" | sed -E 's/^# ?//'; }
case "${1:-}" in -h | --help | help) help; exit 0 ;; esac
[ $# = 0 ] || { echo "deploy.sh takes no arguments: its settings are environment variables (deploy.sh -h)" >&2; exit 2; }
HERE=$(cd "$(dirname "$0")" && pwd)
CONTRACTS=$(cd "$HERE/../contracts" && pwd)
for v in RPC DEPLOYER_KEY SAFE; do
  [ -n "${!v:-}" ] || { echo "deploy.sh: $v is required (deploy.sh -h lists the settings)" >&2; exit 2; }
done
MIN_DELAY=${MIN_DELAY:-172800}
CLAIM_WINDOW=${CLAIM_WINDOW:-604800}
FREEZE_WINDOW=${FREEZE_WINDOW:-604800}
DEPLOYMENT=${DEPLOYMENT:-${OUT:-deployment.json}}
OUT=$DEPLOYMENT
# the settings' form, before anything else: a malformed one would fail only after the confirmation
bad() { echo "deploy.sh: $*" >&2; exit 2; }
[[ $SAFE =~ ^0x[0-9a-fA-F]{40}$ ]] || bad "SAFE is an address, 0x and 40 hex digits, not $SAFE"
if [[ ${SAFE#0x} =~ [a-f] && ${SAFE#0x} =~ [A-F] ]]; then
  [ "$(cast to-check-sum-address "$SAFE")" = "$SAFE" ] || bad "SAFE $SAFE has a wrong checksum (EIP-55): a mistyped address?"
fi
[[ $DEPLOYER_KEY =~ ^0x[0-9a-fA-F]{64}$ ]] || bad "DEPLOYER_KEY is a private key, 0x and 64 hex digits"
for v in MIN_DELAY CLAIM_WINDOW FREEZE_WINDOW; do
  [[ ${!v} =~ ^[0-9]+$ ]] || bad "$v is a number of seconds, not ${!v}"
done
RECORD=$DEPLOYMENT.incomplete
fail() { echo "CHECK FAILED: $*" >&2; exit 1; }
[ ! -e "$OUT" ] || fail "$OUT exists: that deployment is complete (scripts/verify.sh publishes its source). Move the file away to deploy another one"
lower() { tr 'A-F' 'a-f'; }
[ "$CLAIM_WINDOW" -ge 518400 ] || fail "CLAIM_WINDOW $CLAIM_WINDOW is shorter than the claim app's 6-day claim lifetime"
# a lowering freezes its key for FREEZE_WINDOW and must execute after the delay with a margin to spare (FREEZE_MARGIN,
# governance.sh's rule): the freeze window has to cover both
FREEZE_MARGIN=${FREEZE_MARGIN:-86400}
[[ $FREEZE_MARGIN =~ ^[0-9]+$ ]] || bad "FREEZE_MARGIN is a number of seconds, not $FREEZE_MARGIN"
[ "$FREEZE_WINDOW" -ge $((MIN_DELAY + FREEZE_MARGIN)) ] \
  || fail "FREEZE_WINDOW $FREEZE_WINDOW is shorter than MIN_DELAY $MIN_DELAY plus FREEZE_MARGIN $FREEZE_MARGIN: a frozen key's lowering could not execute in time; at least $((MIN_DELAY + FREEZE_MARGIN))"
# the contracts are compiled with the optimizer (contracts/foundry.toml): without it L1Escrow nears the 24,576-byte
# limit, and verify.sh compiles with the same settings, so an override (e.g. FOUNDRY_OPTIMIZER=false) is refused
[ "$(cd "$CONTRACTS" && forge config --json | jq -r .optimizer)" = true ] \
  || fail "the optimizer is off: contracts/foundry.toml sets optimizer = true; unset any FOUNDRY_OPTIMIZER override"


# what this checkout builds: a deployment that stopped is continued only with the same contracts
BUILD=$(cd "$CONTRACTS" && forge build -q >&2 && jq -r .bytecode.object out/TimelockController.sol/TimelockController.json \
  out/L1Escrow_v1.sol/L1Escrow.json out/ERC1967Proxy.sol/ERC1967Proxy.json out/ZilToken.sol/ZilToken.json | sha256sum | cut -d' ' -f1)
COMMIT=$(git -C "$HERE" rev-parse HEAD 2>/dev/null) || COMMIT=unknown
[ -z "$(git -C "$HERE/.." status --porcelain -- contracts 2>/dev/null)" ] || COMMIT="$COMMIT with uncommitted changes in contracts/"
echo "contracts: commit $COMMIT, build ${BUILD:0:16}" >&2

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

# The deployment is recorded before its first transaction, and a later run continues it (see the top of this file).
CHAIN=$(cast chain-id --rpc-url "$RPC")
CLIENT=$(cast client --rpc-url "$RPC" 2>/dev/null || echo unknown)
if [ "$CHAIN" = 1 ] && [[ $CLIENT != anvil* ]] && [ "$MIN_DELAY" -lt 172800 ] && [ "${SHORT_DELAY:-0}" != 1 ]; then
  fail "MIN_DELAY $MIN_DELAY on Ethereum mainnet: the timelock's delay is the time anyone has to see a governance action before it executes; at least 172800 (48 h), or SHORT_DELAY=1"
fi
# what is about to happen, and the operator's go
{
  echo "about to deploy (or continue the deployment in $OUT.incomplete, if it exists):"
  echo "  chain          $CHAIN ($CLIENT)"
  echo "  deployer       $DEPLOYER, balance $(cast balance --ether --rpc-url "$RPC" "$DEPLOYER") ETH, nonce $(cast nonce --block pending --rpc-url "$RPC" "$DEPLOYER")"
  echo "  Safe           $SAFE"
  echo "  MIN_DELAY      $MIN_DELAY s ($((MIN_DELAY / 3600)) h)"
  echo "  CLAIM_WINDOW   $CLAIM_WINDOW s ($((CLAIM_WINDOW / 86400)) days)"
  echo "  FREEZE_WINDOW  $FREEZE_WINDOW s ($((FREEZE_WINDOW / 86400)) days)"
  echo "  DEPLOYMENT     $OUT"
  echo "  contracts      commit $COMMIT, build ${BUILD:0:16}"
} >&2
if [ "${CONFIRM:-0}" != 1 ]; then
  [ -t 0 ] || fail "no confirmation: run it in a terminal and type deploy at the prompt, or set CONFIRM=1"
  read -r -p "type deploy to go ahead: " answer
  [ "$answer" = deploy ] || fail "not confirmed: nothing was sent"
fi
settings() {   # <nonce> -> what identifies this deployment
  jq -n --arg deployer "$DEPLOYER" --arg safe "$SAFE" --arg build "$BUILD" --argjson chainId "$CHAIN" --argjson nonce "$1" \
    --argjson minDelay "$MIN_DELAY" --argjson window "$CLAIM_WINDOW" --argjson freeze "$FREEZE_WINDOW" \
    '{chainId: $chainId, deployer: ($deployer | ascii_downcase), nonce: $nonce, safe: ($safe | ascii_downcase),
      minDelay: $minDelay, claimWindow: $window, freezeWindow: $freeze, build: $build}'
}
if [ -e "$RECORD" ]; then
  NONCE=$(jq -r .nonce "$RECORD" 2>/dev/null) || NONCE=
  case "$NONCE" in '' | *[!0-9]*) fail "$RECORD is damaged: it is not the JSON this script wrote. It records a deployment that may be half done, so restore it rather than remove it. If it cannot be restored, look at the deployer's transactions before removing it: a deployment whose token exists must not be repeated" ;; esac
  [ "$(jq -r .build "$RECORD")" = "$BUILD" ] \
    || fail "this checkout does not build the contracts that the deployment in $RECORD was begun with (commit $(jq -r .commit "$RECORD")). Run the script from that code, or remove $RECORD to abandon that deployment"
  [ "$(settings "$NONCE" | jq -cS .)" = "$(jq -cS 'del(.commit)' "$RECORD")" ] \
    || fail "$RECORD records a deployment that was begun with other settings: $(jq -c . "$RECORD"). Run the script with those, or remove the file to abandon that deployment"
  echo "continuing the deployment begun at the deployer's nonce $NONCE ($RECORD)" >&2
else
  # the nonce is read once, before the first transaction: a load-balanced RPC can answer a later read from a node that
  # has not seen the last transaction yet, which would shift every address
  NONCE=$(cast nonce --block pending --rpc-url "$RPC" "$DEPLOYER")
  settings "$NONCE" | jq --arg commit "$COMMIT" '. + {commit: $commit}' > "$RECORD.tmp"
  mv "$RECORD.tmp" "$RECORD"
fi
stop() { echo "STOPPED: $*" >&2; exit 1; }
AGAIN="Run this script again with the same settings: it continues this deployment and creates only what is missing"
at() { cast compute-address "$DEPLOYER" --nonce "$1" | awk '{print $NF}'; }
has_code() {   # <address>: the RPC shows code there; an RPC error is not a yes
  local code
  code=$(cast code --rpc-url "$RPC" "$1" 2>/dev/null) || return 1
  [ -n "$code" ] && [ "$code" != 0x ]
}
create() {   # <nonce> <contract path:name> [constructor args...] -> address
  local nonce=$1 what=$2; shift 2
  local addr made args=()
  addr=$(at "$nonce")
  [ -n "$addr" ] || stop "could not compute the address for the deployer's nonce $nonce. $AGAIN"
  # an earlier run of this deployment has created it: the deployer's nonce makes this address once
  if has_code "$addr"; then echo "$addr"; return; fi
  if [ "$(cast nonce --rpc-url "$RPC" "$DEPLOYER" 2>/dev/null || echo 0)" -gt "$nonce" ]; then
    # the nonce is used, yet the RPC shows no contract: a node that lags, so look again for a minute
    for _ in $(seq 30); do has_code "$addr" && { echo "$addr"; return; }; sleep 2; done
    stop "the deployer's nonce $nonce is used, but no contract is at $addr: another transaction of the deployer took the nonce, or the creation reverted. This deployment cannot be completed. Remove $RECORD and run the script again: it deploys a new set, and the contracts made so far stay unused"
  fi
  [ $# -gt 0 ] && args=(--constructor-args "$@")
  # the nonce is given, not fetched: a load-balanced RPC can return a stale one, which would resend a used nonce
  made=$(cd "$CONTRACTS" && forge create --broadcast --rpc-url "$RPC" --private-key "$DEPLOYER_KEY" --nonce "$nonce" \
    --json "$what" "${args[@]}" | jq -r .deployedTo) || made=
  [ "$(echo "$made" | lower)" = "$(echo "$addr" | lower)" ] \
    || stop "${what##*:} was not created at $addr (if its transaction is still pending, wait for it). $AGAIN"
  # the next deployment's gas estimate must see this contract: wait until the RPC (possibly load-balanced) has its code
  for _ in $(seq 60); do has_code "$addr" && { echo "$addr"; return; }; sleep 2; done
  stop "the RPC does not show ${what##*:} at $addr yet. $AGAIN"
}

# the implementation needs the token's address before the token exists
TOKEN_AT=$(at $((NONCE + 3)))
TIMELOCK=$(create "$NONCE" lib/openzeppelin-contracts/contracts/governance/TimelockController.sol:TimelockController \
  "$MIN_DELAY" "[$SAFE]" "[$SAFE]" 0x0000000000000000000000000000000000000000)
IMPL=$(create $((NONCE + 1)) src/L1Escrow_v1.sol:L1Escrow "$TOKEN_AT" "$CLAIM_WINDOW" "$FREEZE_WINDOW")
PROXY=$(create $((NONCE + 2)) lib/openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol:ERC1967Proxy \
  "$IMPL" "$(cast calldata 'initialize(address,address)' "$TIMELOCK" "$SAFE")")
TOKEN=$(create $((NONCE + 3)) src/ZilToken.sol:ZilToken "$PROXY")

# The four contracts exist. A check that fails below does not undo them, and running the script again repeats the checks.
echo "deployed: timelock $TIMELOCK, implementation $IMPL, escrow $PROXY, token $TOKEN" >&2
fail() {
  echo "CHECK FAILED: $*. The four contracts exist, at the addresses above, and $OUT is not written. Run this script again with the same settings: it creates nothing and repeats the checks. If the same check fails every time, the deployment is wrong: do not use it. Find and fix the cause first (a new set would fail the same way), then remove $RECORD and run the script again: it deploys a new set, and these contracts stay unused" >&2
  exit 1
}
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
# the implementation itself refuses initialize: a simulated call reverts with InvalidInitialization() (0xf92ee8a9).
# Nothing is sent, and an RPC error is not taken for that revert
locked=0
for _ in 1 2 3 4 5; do
  out=$(cast call --rpc-url "$RPC" --from "$DEPLOYER" "$IMPL" 'initialize(address,address)' "$DEPLOYER" "$DEPLOYER" 2>&1) \
    && fail "implementation can be initialized"
  case "$out" in *f92ee8a9* | *InvalidInitialization*) locked=1; break ;; esac
  sleep 2
done
[ $locked = 1 ] || fail "could not check that the implementation refuses initialize ($(echo "$out" | tr '\n' ' ' | cut -c1-200))"

jq -n --arg timelock "$TIMELOCK" --arg escrow "$PROXY" --arg impl "$IMPL" --arg token "$TOKEN" --arg safe "$SAFE" \
  --argjson minDelay "$MIN_DELAY" --argjson window "$CLAIM_WINDOW" --argjson freeze "$FREEZE_WINDOW" \
  --argjson chainId "$(cast chain-id --rpc-url "$RPC")" \
  '{chainId: $chainId, escrow: $escrow, implementation: $impl, token: $token, timelock: $timelock, safe: $safe,
    minDelay: $minDelay, zkDomain: $chainId, claimWindow: $window, freezeWindow: $freeze}' | tee "$OUT"
rm -f "$RECORD"

if [ "${VERIFY:-0}" = 1 ]; then
  RPC=$RPC DEPLOYMENT=$OUT "$HERE/verify.sh" || {
    echo "The deployment is complete and recorded in $OUT. Only publishing the source failed. Do not run this script again: run $HERE/verify.sh again, with the same RPC and ETHERSCAN_API_KEY and with DEPLOYMENT=$OUT" >&2
    exit 1
  }
fi
