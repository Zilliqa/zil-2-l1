#!/usr/bin/env bash
# Upgrades the L1Escrow proxy of a deployment (deploy.sh's JSON) to a new implementation (upgrade.sh -h prints this
# help). Three steps, around the Safe's timelock calls:
#
#   upgrade.sh deploy             deploys the new implementation, after a dry run on a fork of the chain; records it
#                                 in DEPLOYMENT (.upgrades) and, with VERIFY=1, publishes its source on Etherscan and
#                                 Sourcify (verify.sh) as for the first deployment
#   governance.sh schedule upgrade <implementation>, then after the timelock's delay
#   governance.sh execute upgrade <implementation>
#                                 the Safe's transactions; both run `upgrade.sh check` first
#   upgrade.sh finish <implementation>
#                                 once executed: checks the proxy's implementation, records it in DEPLOYMENT and, on
#                                 Etherscan, links the proxy to it, so "Read/Write as Proxy" shows its ABI
#
#   upgrade.sh check <implementation>
#                                 the dry run on its own: on a local fork (anvil) of the chain as it is now, the
#                                 timelock (the escrow's admin now) upgrades the proxy; the escrow's state (root, outstanding, balance, pause,
#                                 token, windows, the timelock's admin role, the Safe's guardian role, KEYS'
#                                 overrides) must read the same afterwards, and the timelock must still be able to
#                                 upgrade it again. Nothing is sent to the chain.
#
# The implementation is built from this checkout: run deploy from the commit that holds the fix (and VERIFY from the
# same one). Its constructor takes the token and the two windows, as the first implementation's: the token is the
# deployment's, the windows are the deployment's unless set.
#
# Environment:
#   RPC            Ethereum JSON-RPC endpoint
#   DEPLOYMENT     deploy.sh's JSON, updated in place [deployment.json]
#   SAFE           the guardian whose role the dry run compares [the deployment's Safe]; set it as for governance.sh
#                  once the guardian role has moved
#   DEPLOYER_KEY   for deploy: the key that pays for the implementation's deployment (has no role)
#   CONTRACT       for deploy: the implementation, path:name in contracts/ [src/L1Escrow_v2.sol:L1Escrow, which adds
#                  the guardian's claimFor to the deployed src/L1Escrow_v1.sol]
#   CLAIM_WINDOW, FREEZE_WINDOW
#                  for deploy: the new implementation's immutables [the deployment's claimWindow, freezeWindow]
#   KEYS           account keys (keccak256 of the address, space-separated) whose override and freeze the dry run
#                  compares too, e.g. corrected or claimed ones [none]
#   ALLOW_CHANGES  1: the dry run reports a changed view instead of failing, for an upgrade that changes one on purpose;
#                  it does not relax the window rules: the new implementation's CLAIM_WINDOW must be at least 6 days
#                  and its FREEZE_WINDOW at least the timelock's delay plus FREEZE_MARGIN
#   FREEZE_MARGIN  the time governance.sh leaves to execute a lowering before its key's freeze ends, in seconds
#                  [86400, 1 day]
#   CONFIRM        for deploy: 1 deploys without the prompt (after the dry run, it shows what it will deploy and
#                  asks to type "deploy") [0]
#   VERIFY         for deploy: 1 publishes the source (verify.sh; ETHERSCAN_API_KEY, mainnet and Sepolia only) [0]
#   ETHERSCAN_API_KEY
#                  for finish: links the proxy on Etherscan, on mainnet and Sepolia (skipped without it)
#   FORK_PORT      the dry run's anvil port [8547]
set -euo pipefail

help() { sed -n "2,$(( $(grep -n '^set -euo pipefail' "$0" | cut -d: -f1) - 1 ))p" "$0" | sed -E 's/^# ?//'; }
usage() { echo "upgrade.sh: $*. upgrade.sh -h for help" >&2; exit 2; }
case "${1:-}" in
  -h | --help | help) help; exit 0 ;;
  '') help >&2; exit 2 ;;
  check | finish) [ $# = 2 ] || usage "$1 takes one argument, the new implementation's address: upgrade.sh $1 <implementation>" ;;
  deploy) [ $# = 1 ] || usage "deploy takes no arguments; its settings are environment variables" ;;
  *) usage "unknown command $1: deploy, check or finish" ;;
esac
HERE=$(cd "$(dirname "$0")" && pwd)
CONTRACTS=$(cd "$HERE/../contracts" && pwd)
[ -n "${RPC:-}" ] || { echo "upgrade.sh: RPC is required (upgrade.sh -h lists the settings)" >&2; exit 2; }
DEPLOYMENT=$(realpath "${DEPLOYMENT:-deployment.json}")
FORK_PORT=${FORK_PORT:-8547}
fail() { echo "UPGRADE FAILED: $*" >&2; exit 1; }
lower() { tr 'A-F' 'a-f'; }
[ -f "$DEPLOYMENT" ] || fail "no deployment at $DEPLOYMENT (DEPLOYMENT=...)"
get() { jq -er ".$1" "$DEPLOYMENT"; }
ESCROW=$(get escrow) TOKEN=$(get token) SAFE=${SAFE:-$(get safe)}
CHAIN=$(cast chain-id --rpc-url "$RPC")
[ "$(get chainId)" = "$CHAIN" ] || fail "$DEPLOYMENT is for chain $(get chainId), the RPC is chain $CHAIN"
# the timelock that upgrades: the escrow's admin as the chain says now (the deployment's timelock until the admin moves)
TIMELOCK=$(cast call --rpc-url "$RPC" "$ESCROW" 'defaultAdmin()(address)')
[ "$1" = finish ] || cast call --rpc-url "$RPC" "$TIMELOCK" 'getMinDelay()(uint256)' >/dev/null 2>&1 \
  || fail "the escrow's admin $TIMELOCK is not a timelock: upgrade.sh checks an upgrade through a timelock only"
IMPL_SLOT=0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc
implementation() { cast parse-bytes32-address "$(cast storage --rpc-url "$1" "$ESCROW" $IMPL_SLOT)" | lower; }
is_address() { [[ $1 =~ ^0x[0-9a-fA-F]{40}$ ]] || fail "not an address: $1"; }

# the views the dry run compares before and after the upgrade; one that reverts reads as "reverts" (a function the
# implementation does not have), so a view that one side has and the other has not counts as a change
VIEWS=('root()(bytes32)' 'outstanding()(uint256)' 'unallocated()(uint256)' 'paused()(bool)' 'TOKEN()(address)'
  'DOMAIN()(uint256)' 'CLAIM_WINDOW()(uint64)' 'FREEZE_WINDOW()(uint64)' 'GUARDIAN_ROLE()(bytes32)'
  'defaultAdmin()(address)' 'pendingDefaultAdmin()(address,uint48)' 'defaultAdminDelay()(uint48)'
  'eip712Domain()(bytes1,string,string,uint256,address,bytes32,uint256[])')
ADMIN_ROLE=0x0000000000000000000000000000000000000000000000000000000000000000   # DEFAULT_ADMIN_ROLE
GUARDIAN_ROLE=$(cast keccak GUARDIAN_ROLE)
has_role() {   # <rpc> <role> <account>
  cast call --rpc-url "$1" "$ESCROW" 'hasRole(bytes32,address)(bool)' "$2" "$3" 2>/dev/null || echo reverts
}
state() {   # <rpc> -> one line per view, the two roles, then per key
  local rpc=$1 v k
  for v in "${VIEWS[@]}"; do
    echo "${v%%(*}: $(cast call --rpc-url "$rpc" "$ESCROW" "$v" 2>/dev/null | tr '\n' ' ' || echo reverts)"
  done
  echo "the timelock is an admin: $(has_role "$rpc" $ADMIN_ROLE "$TIMELOCK")"
  echo "the Safe is a guardian: $(has_role "$rpc" "$GUARDIAN_ROLE" "$SAFE")"
  echo "token balance: $(cast call --rpc-url "$rpc" "$TOKEN" 'balanceOf(address)(uint256)' "$ESCROW")"
  for k in ${KEYS:-}; do
    echo "key $k: $(cast call --rpc-url "$rpc" "$ESCROW" 'overrideOf(bytes32)(uint256,bool)' "$k" | tr '\n' ' ')" \
      "frozen until $(cast call --rpc-url "$rpc" "$ESCROW" 'frozenUntil(bytes32)(uint64)' "$k")"
  done
}

FORK_PID=
fork() {   # starts anvil on a fork of RPC at its latest block; FORK is its URL
  FORK=http://127.0.0.1:$FORK_PORT
  cast chain-id --rpc-url "$FORK" >/dev/null 2>&1 && fail "port $FORK_PORT is in use (FORK_PORT=...)"
  anvil --fork-url "$RPC" --port "$FORK_PORT" --silent --chain-id "$CHAIN" & FORK_PID=$!
  trap 'kill $FORK_PID 2>/dev/null || true' EXIT
  for _ in $(seq 60); do cast chain-id --rpc-url "$FORK" >/dev/null 2>&1 && return; sleep 1; done
  fail "anvil did not start on a fork of $RPC"
}
as_timelock() {   # <calldata to the escrow>: the timelock's call, on the fork
  cast rpc --rpc-url "$FORK" anvil_impersonateAccount "$TIMELOCK" >/dev/null
  cast rpc --rpc-url "$FORK" anvil_setBalance "$TIMELOCK" 0xde0b6b3a7640000 >/dev/null
  cast send -q --rpc-url "$FORK" --unlocked --from "$TIMELOCK" "$ESCROW" "$1"
}
dry_run() {   # <implementation>, deployed on the fork (it may exist only there): the upgrade, as the timelock executes it
  local impl previous before after
  impl=$(echo "$1" | lower)
  [ "$(cast code --rpc-url "$FORK" "$impl")" != 0x ] || fail "no code at $impl"
  [ "$(cast call --rpc-url "$FORK" "$impl" 'proxiableUUID()(bytes32)' 2>/dev/null)" = $IMPL_SLOT ] \
    || fail "$impl is not a UUPS implementation (proxiableUUID)"
  [ "$(cast call --rpc-url "$FORK" "$impl" 'TOKEN()(address)' 2>/dev/null | lower)" = "$(echo "$TOKEN" | lower)" ] \
    || fail "$impl is not built for the deployment's token $TOKEN"
  # the windows are immutables of the implementation: the same rules as deploy.sh's, whatever ALLOW_CHANGES says
  local claim freeze delay
  claim=$(cast call --rpc-url "$FORK" "$impl" 'CLAIM_WINDOW()(uint64)' | cut -d' ' -f1)
  freeze=$(cast call --rpc-url "$FORK" "$impl" 'FREEZE_WINDOW()(uint64)' | cut -d' ' -f1)
  [[ ${FREEZE_MARGIN:-86400} =~ ^[0-9]+$ ]] || fail "FREEZE_MARGIN is a number of seconds, not $FREEZE_MARGIN"
  delay=$(cast call --rpc-url "$FORK" "$TIMELOCK" 'getMinDelay()(uint256)' | cut -d' ' -f1)
  [ "$claim" -ge 518400 ] || fail "$impl's CLAIM_WINDOW is $claim s, shorter than the claim app's 6-day claim lifetime: its claims would revert"
  [ "$freeze" -ge $((delay + ${FREEZE_MARGIN:-86400})) ] \
    || fail "$impl's FREEZE_WINDOW is $freeze s, shorter than the timelock's delay of $delay s plus FREEZE_MARGIN ${FREEZE_MARGIN:-86400} s: a frozen key's correction could not execute before its freeze ends"
  previous=$(implementation "$FORK")
  [ "$impl" != "$previous" ] || fail "the escrow already runs $impl"
  before=$(state "$FORK")
  as_timelock "$(cast calldata 'upgradeToAndCall(address,bytes)' "$impl" 0x)" || fail "the timelock's upgrade to $impl reverts"
  [ "$(implementation "$FORK")" = "$impl" ] || fail "the proxy does not run $impl after the upgrade"
  after=$(state "$FORK")
  echo "dry run: the escrow at $ESCROW, upgraded from $previous to $impl (VERSION $(cast call --rpc-url "$RPC" "$ESCROW" \
    'VERSION()(uint64)' 2>/dev/null || echo ?) -> $(cast call --rpc-url "$FORK" "$ESCROW" 'VERSION()(uint64)' 2>/dev/null || echo ?))"
  if [ "$before" != "$after" ]; then
    # diff exits 1 when the two differ, which would end the script here (set -e, pipefail)
    diff <(echo "$before") <(echo "$after") | sed -n 's/^</  before:/p; s/^>/  after: /p' >&2 || true
    [ "${ALLOW_CHANGES:-0}" = 1 ] || fail "the escrow's state reads differently after the upgrade (ALLOW_CHANGES=1 if intended)"
    echo "dry run: state changed as above (ALLOW_CHANGES=1)"
  else
    echo "dry run: the escrow's state reads the same ($(echo "$after" | wc -l) values)"
  fi
  # the new implementation must keep the proxy upgradeable by the timelock: back to the previous one, on the fork
  as_timelock "$(cast calldata 'upgradeToAndCall(address,bytes)' "$previous" 0x)" \
    || fail "after the upgrade, the timelock can no longer upgrade the escrow"
  [ "$(implementation "$FORK")" = "$previous" ] || fail "the timelock could not upgrade the escrow again"
  echo "dry run: the timelock can still upgrade the escrow afterwards"
}

case $1 in
  check)
    is_address "$2"
    fork
    dry_run "$2" ;;

  deploy)
    : "${DEPLOYER_KEY:?DEPLOYER_KEY is required}"
    CONTRACT=${CONTRACT:-src/L1Escrow_v2.sol:L1Escrow}
    CLAIM_WINDOW=${CLAIM_WINDOW:-$(get claimWindow)} FREEZE_WINDOW=${FREEZE_WINDOW:-$(get freezeWindow)}
    ARGS=("$TOKEN" "$CLAIM_WINDOW" "$FREEZE_WINDOW")
    ENCODED=$(cast abi-encode 'constructor(address,uint64,uint64)' "${ARGS[@]}")
    DEPLOYER=$(cast wallet address --private-key "$DEPLOYER_KEY")
    COMMIT=$(git -C "$CONTRACTS" rev-parse HEAD)
    [ -z "$(git -C "$CONTRACTS" status --porcelain -- .)" ] \
      || echo "warning: contracts/ has uncommitted changes; verify.sh must run on exactly this source" >&2
    # the nonce is read once and given, as in deploy.sh: a load-balanced RPC can return a stale one
    NONCE=$(cast nonce --block pending --rpc-url "$RPC" "$DEPLOYER")
    IMPL_AT=$(cast compute-address "$DEPLOYER" --nonce "$NONCE" | awk '{print $NF}' | lower)
    create() {   # <rpc> -> the implementation's address
      (cd "$CONTRACTS" && forge create --broadcast --rpc-url "$1" --private-key "$DEPLOYER_KEY" --nonce "$NONCE" \
        --json "$CONTRACT" --constructor-args "${ARGS[@]}") | jq -er .deployedTo | lower
    }

    echo "== dry run on a fork of chain $CHAIN: $CONTRACT from $COMMIT, deployed by $DEPLOYER at $IMPL_AT"
    fork
    cast rpc --rpc-url "$FORK" anvil_setBalance "$DEPLOYER" 0xde0b6b3a7640000 >/dev/null
    [ "$(create "$FORK")" = "$IMPL_AT" ] || fail "the fork's deployment is not at $IMPL_AT"
    FORK_CODE=$(cast code --rpc-url "$FORK" "$IMPL_AT")
    dry_run "$IMPL_AT"
    # UUPS implementations hold their own address in their code (an immutable): compared without it
    CURRENT_IMPL=$(implementation "$RPC")
    own_code() { cast code --rpc-url "$1" "$2" | lower | sed "s/$(echo "${2#0x}" | lower)/<self>/g"; }
    [ "$(own_code "$FORK" "$IMPL_AT")" != "$(own_code "$RPC" "$CURRENT_IMPL")" ] \
      || echo "warning: the new implementation's code is the same as the current implementation's ($CURRENT_IMPL): this upgrade changes nothing" >&2
    {
      echo "about to deploy the new implementation on chain $CHAIN: $CONTRACT from commit $COMMIT, at $IMPL_AT"
      echo "  deployer $DEPLOYER (balance $(cast balance --ether --rpc-url "$RPC" "$DEPLOYER") ETH), claim window $CLAIM_WINDOW s, freeze window $FREEZE_WINDOW s"
      echo "  it has no role until the Safe schedules and executes governance.sh upgrade $IMPL_AT"
    } >&2
    if [ "${CONFIRM:-0}" != 1 ]; then
      [ -t 0 ] || fail "no confirmation: run it in a terminal and type deploy at the prompt, or set CONFIRM=1"
      read -r -p "type deploy to go ahead: " answer
      [ "$answer" = deploy ] || fail "not confirmed: nothing was sent"
    fi

    echo "== deploying on chain $CHAIN"
    IMPL=$(create "$RPC") || fail "the deployment failed"
    [ "$IMPL" = "$IMPL_AT" ] || fail "implementation at $IMPL, expected $IMPL_AT (another transaction from the deployer?)"
    # wait until the RPC (possibly load-balanced) has its code
    seen=0
    for _ in $(seq 60); do [ "$(cast code --rpc-url "$RPC" "$IMPL")" != 0x ] && { seen=1; break; }; sleep 2; done
    [ $seen = 1 ] || fail "no code at $IMPL on $RPC"
    # the same code as the dry run's, so the dry run holds for it; and nobody can take it over
    [ "$(cast code --rpc-url "$RPC" "$IMPL")" = "$FORK_CODE" ] || fail "$IMPL's code differs from the dry run's"
    cast send -q --rpc-url "$RPC" --private-key "$DEPLOYER_KEY" "$IMPL" 'initialize(address,address)' "$DEPLOYER" "$DEPLOYER" \
      2>/dev/null && fail "the implementation can be initialized"
    jq --arg impl "$IMPL" --arg contract "$CONTRACT" --arg args "$ENCODED" --arg commit "$COMMIT" \
      --argjson window "$CLAIM_WINDOW" --argjson freeze "$FREEZE_WINDOW" \
      '.upgrades = (.upgrades // []) + [{implementation: $impl, contract: $contract, constructorArgs: $args,
        claimWindow: $window, freezeWindow: $freeze, commit: $commit, executed: false}]' "$DEPLOYMENT" > "$DEPLOYMENT.tmp"
    mv "$DEPLOYMENT.tmp" "$DEPLOYMENT"
    echo "implementation $IMPL, recorded in $DEPLOYMENT"
    if [ "${VERIFY:-0}" = 1 ]; then
      kill "$FORK_PID" 2>/dev/null || true
      RPC=$RPC DEPLOYMENT=$DEPLOYMENT IMPLEMENTATION=$IMPL "$HERE/verify.sh"
    fi
    echo "next: governance.sh schedule upgrade $IMPL; after the delay, governance.sh execute upgrade $IMPL;" \
      "then upgrade.sh finish $IMPL" ;;

  finish)
    is_address "$2"
    IMPL=$(echo "$2" | lower)
    jq -e --arg impl "$IMPL" '.upgrades // [] | any(.implementation == $impl)' "$DEPLOYMENT" >/dev/null \
      || fail "$IMPL is not one of $DEPLOYMENT's upgrades (upgrade.sh deploy records them)"
    [ "$(implementation "$RPC")" = "$IMPL" ] || fail "the escrow runs $(implementation "$RPC"), not $IMPL: has the upgrade executed?"
    jq --arg impl "$IMPL" '.upgrades |= map(.executed = (.implementation == $impl))' "$DEPLOYMENT" > "$DEPLOYMENT.tmp"
    mv "$DEPLOYMENT.tmp" "$DEPLOYMENT"
    echo "the escrow runs $IMPL (VERSION $(cast call --rpc-url "$RPC" "$ESCROW" 'VERSION()(uint64)')), recorded in $DEPLOYMENT"
    if [ -n "${ETHERSCAN_API_KEY:-}" ] && { [ "$CHAIN" = 1 ] || [ "$CHAIN" = 11155111 ]; }; then
      RPC=$RPC DEPLOYMENT=$DEPLOYMENT LINK_ONLY=1 "$HERE/verify.sh"
    else
      echo "not linked on Etherscan (ETHERSCAN_API_KEY, mainnet or Sepolia)"
    fi ;;

  *) usage "unknown command $1" ;;
esac
