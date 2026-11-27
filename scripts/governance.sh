#!/usr/bin/env bash
# The Safe's transactions to the timelock that owns L1Escrow: every privileged action is scheduled, waits at least the
# timelock's delay, and is then executed, both as public events (CallScheduled, CallExecuted).
#
#   governance.sh schedule|execute|cancel <action> [args]
#   governance.sh pause
#   governance.sh accept-ownership
#
# pause is the Safe's call to the escrow itself, as its guardian: it stops all claims at once, without the timelock.
# Claims resume only through the timelock (unpause).
#
# Ownership moves in two steps (Ownable2Step): the timelock schedules and executes transfer-ownership <new owner>,
# which only names the pending owner; the timelock stays the owner until the new owner calls acceptOwnership() on the
# escrow itself (accept-ownership: SEND_KEY is the new owner's key, UNLOCKED=1 sends as the pending owner; a contract
# owner, e.g. another timelock, makes that call itself). A later transfer-ownership replaces the pending owner, and
# transfer-ownership 0x0000000000000000000000000000000000000000 withdraws it.
#
# cancel removes a scheduled operation that has not executed (the Safe is the timelock's canceller), e.g. a correction
# whose execute reverts with BalanceChanged because a claim landed during the delay: its <expected> is fixed when it
# is scheduled, and it could become executable again if a later correction restores that balance. Schedule a new
# correction with the current amount as <expected>, and cancel the stale one with the same action, args and SALT.
#
# Actions (the call the timelock makes):
#   set-root <root.json>                        setRoot(root, total) from the merkle stage's root.json; once only
#   set-entitlement <key> <expected> <amount> [<leafAmount> <proof>]
#                                               setEntitlement; leafAmount and proof (a JSON array of hashes, e.g. from
#                                               `zil-snapshot proof`) for a key that is in the list and has no override
#   sweep <to> <amount>                         sweepUnallocated(to, amount)
#   update-delay <seconds>                      the timelock's own updateDelay(seconds)
#   upgrade <implementation>                    upgradeToAndCall(implementation, "")
#   unpause                                     unpause(): claims resume
#   set-guardian <address>                      setGuardian(address): who can pause
#   transfer-ownership <address>                transferOwnership(address): names the pending owner
#
# Environment: RPC, DEPLOYMENT (deploy.sh's JSON) [deployment.json]; DELAY for schedule [the timelock's minimum
# delay; the first root is scheduled with DELAY=172800, 48 h]; SALT [0x0…0]: a schedule and its execute must use the
# same, and repeating an identical call needs a new one.
# Without SEND_KEY or UNLOCKED it prints the transaction for the Safe ({to, value, data}); SEND_KEY=<key> sends it from
# that key and UNLOCKED=1 sends it as the Safe on a node that impersonates it (anvil), both for rehearsals.
set -euo pipefail

: "${RPC:?RPC is required}"
DEPLOYMENT=${DEPLOYMENT:-deployment.json}
SALT=${SALT:-0x0000000000000000000000000000000000000000000000000000000000000000}
PREDECESSOR=0x0000000000000000000000000000000000000000000000000000000000000000
usage() { sed -n "2,$(( $(grep -n '^set -euo pipefail' "$0" | cut -d: -f1) - 1 ))p" "$0" >&2; exit 2; }
[ $# -ge 1 ] || usage
ESCROW=$(jq -r .escrow "$DEPLOYMENT")
TIMELOCK=$(jq -r .timelock "$DEPLOYMENT")
SAFE=$(jq -r .safe "$DEPLOYMENT")

escrow_call() { cast call --rpc-url "$RPC" "$ESCROW" "$1" | cut -d' ' -f1; }
direct() {   # <sender for UNLOCKED> <calldata>: a call straight to the escrow, not through the timelock
  if [ -n "${SEND_KEY:-}" ]; then
    cast send -q --rpc-url "$RPC" --private-key "$SEND_KEY" "$ESCROW" "$2"
  elif [ "${UNLOCKED:-0}" = 1 ]; then
    cast send -q --rpc-url "$RPC" --unlocked --from "$1" "$ESCROW" "$2"
  else
    jq -n --arg to "$ESCROW" --arg data "$2" '{to: $to, value: "0", data: $data}'
    exit 0
  fi
}
case $1 in
  pause)   # the Safe as guardian
    [ $# = 1 ] || usage
    direct "$SAFE" "$(cast calldata 'pause()')"
    echo "pause: paused=$(escrow_call 'paused()(bool)')"
    exit 0 ;;
  accept-ownership)   # the pending owner
    [ $# = 1 ] || usage
    PENDING=$(escrow_call 'pendingOwner()(address)')
    [ "$PENDING" != 0x0000000000000000000000000000000000000000 ] || { echo "no pending owner" >&2; exit 1; }
    direct "$PENDING" "$(cast calldata 'acceptOwnership()')"
    echo "accept-ownership: owner=$(escrow_call 'owner()(address)')"
    exit 0 ;;
esac
[ $# -ge 2 ] || usage
PHASE=$1 ACTION=$2; shift 2

case $ACTION in
  set-root)
    [ $# = 1 ] || usage
    TARGET=$ESCROW DATA=$(cast calldata 'setRoot(bytes32,uint256)' "$(jq -r .root "$1")" "$(jq -r .total "$1")") ;;
  set-entitlement)
    [ $# = 3 ] || [ $# = 5 ] || usage
    TARGET=$ESCROW
    DATA=$(cast calldata 'setEntitlement(bytes32,uint256,uint256,uint256,bytes32[])' "$1" "$2" "$3" "${4:-0}" \
      "$(echo "${5:-[]}" | jq -c . | tr -d '"')") ;;
  sweep)
    [ $# = 2 ] || usage
    TARGET=$ESCROW DATA=$(cast calldata 'sweepUnallocated(address,uint256)' "$1" "$2") ;;
  update-delay)
    [ $# = 1 ] || usage
    TARGET=$TIMELOCK DATA=$(cast calldata 'updateDelay(uint256)' "$1") ;;
  upgrade)
    [ $# = 1 ] || usage
    TARGET=$ESCROW DATA=$(cast calldata 'upgradeToAndCall(address,bytes)' "$1" 0x) ;;
  unpause)
    [ $# = 0 ] || usage
    TARGET=$ESCROW DATA=$(cast calldata 'unpause()') ;;
  set-guardian)
    [ $# = 1 ] || usage
    TARGET=$ESCROW DATA=$(cast calldata 'setGuardian(address)' "$1") ;;
  transfer-ownership)
    [ $# = 1 ] || usage
    TARGET=$ESCROW DATA=$(cast calldata 'transferOwnership(address)' "$1") ;;
  *) usage ;;
esac

ID=$(cast call --rpc-url "$RPC" "$TIMELOCK" 'hashOperation(address,uint256,bytes,bytes32,bytes32)(bytes32)' \
  "$TARGET" 0 "$DATA" "$PREDECESSOR" "$SALT")
case $PHASE in
  schedule)
    DELAY=${DELAY:-$(cast call --rpc-url "$RPC" "$TIMELOCK" 'getMinDelay()(uint256)' | cut -d' ' -f1)}
    TX=$(cast calldata 'schedule(address,uint256,bytes,bytes32,bytes32,uint256)' "$TARGET" 0 "$DATA" "$PREDECESSOR" "$SALT" "$DELAY") ;;
  execute)
    TX=$(cast calldata 'execute(address,uint256,bytes,bytes32,bytes32)' "$TARGET" 0 "$DATA" "$PREDECESSOR" "$SALT") ;;
  cancel)
    TX=$(cast calldata 'cancel(bytes32)' "$ID") ;;
  *) usage ;;
esac

if [ -n "${SEND_KEY:-}" ]; then
  cast send -q --rpc-url "$RPC" --private-key "$SEND_KEY" "$TIMELOCK" "$TX"
elif [ "${UNLOCKED:-0}" = 1 ]; then
  cast send -q --rpc-url "$RPC" --unlocked --from "$SAFE" "$TIMELOCK" "$TX"
else
  jq -n --arg to "$TIMELOCK" --arg data "$TX" --arg id "$ID" --arg call "$DATA" --arg target "$TARGET" \
    '{to: $to, value: "0", data: $data, operationId: $id, call: {target: $target, data: $call}}'
  exit 0
fi
state() { [ "$(cast call --rpc-url "$RPC" "$TIMELOCK" "$1(bytes32)(bool)" "$ID")" = true ]; }
if state isOperationDone; then STATE=done; elif state isOperation; then STATE=pending; else STATE=none; fi
echo "$PHASE $ACTION: operation $ID ($STATE)"
