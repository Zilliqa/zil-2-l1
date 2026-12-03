#!/usr/bin/env bash
# The Safe's transactions to the timelock that administers L1Escrow (its default admin, DEFAULT_ADMIN_ROLE): every
# privileged action is scheduled, waits at least the timelock's delay, and is then executed, both as public events (CallScheduled, CallExecuted).
#
#   governance.sh schedule|execute|cancel <action> [args]
#   governance.sh pause
#   governance.sh freeze <key>
#   governance.sh accept-admin
#
# pause is the Safe's call to the escrow itself, as a guardian (GUARDIAN_ROLE): it stops all claims at once, without the timelock.
# Claims resume only through the timelock (unpause).
#
# freeze is the guardian's call too: it stops the claims of one key at once, for the escrow's FREEZE_WINDOW, while
# every other key keeps claiming. It is for a correction that lowers the key's entitlement: scheduled in public, the
# correction would otherwise be outrun by a claim. Send the freeze and the correction's schedule in one Safe
# transaction. No call ends a freeze: it runs out, or the key's correction ends it when it executes, and only a
# correction lets the guardian freeze the key again.
#
# The admin role has one holder and moves in two steps (OpenZeppelin's default admin rules): the timelock schedules and
# executes transfer-admin <new admin>, which only names the pending admin; the timelock stays the admin until the new
# admin calls acceptDefaultAdminTransfer() on the escrow itself, once the escrow's admin delay (defaultAdminDelay, 0 at
# deployment) has passed (accept-admin: SEND_KEY is the new admin's key, UNLOCKED=1 sends as the pending admin; a
# contract admin, e.g. another timelock, makes that call itself). A later transfer-admin replaces the pending admin,
# and cancel-admin-transfer withdraws it. grantRole and revokeRole cannot move the admin role. Renouncing it
# leaves the escrow without an admin for good (no root, correction, sweep, upgrade or unpause): it takes a
# transfer-admin 0x0000000000000000000000000000000000000000, then the admin's own renounceRole after the admin delay.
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
#   upgrade <implementation>                    upgradeToAndCall(implementation, ""): an implementation that
#                                               upgrade.sh deploy deployed; schedule and execute first run upgrade.sh
#                                               check, the upgrade's dry run on a fork (KEYS, ALLOW_CHANGES)
#   unpause                                     unpause(): claims resume
#   transfer-admin <address>                    beginDefaultAdminTransfer(address): names the pending admin
#   cancel-admin-transfer                       cancelDefaultAdminTransfer(): withdraws the pending admin
#   grant-role guardian <address>               grantRole(GUARDIAN_ROLE, address): who can pause and freeze (there can
#                                               be several)
#   revoke-role guardian <address>              revokeRole(GUARDIAN_ROLE, address); replacing a guardian is a grant
#                                               and a revoke
#
# schedule set-entitlement only takes a correction that matches the key's entitlement as it is now. The escrow cannot
# tell a key that is not in the list from a listed key passed without its leaf: that correction would replace the leaf,
# leave its amount in `outstanding` for good, and still execute after the key has claimed, paying both. So:
#   - <expected> must be the key's unclaimed amount now: its override's amount; otherwise its leaf's; otherwise 0.
#   - A key without an override takes <leafAmount> and <proof> if it is in the list (the escrow checks them), and is
#     passed without them only if it is not in the list. That is looked up in LIST with zil-snapshot; the list's root
#     must be the escrow's, so corrections are scheduled once the root is set.
# A legacy account that has claimed is paid a correction only on a new proof from the ZKP app, for another destination:
# the escrow does not pay the proof it claimed with again (ProofAlreadyPaid).
#
# Environment: RPC, DEPLOYMENT (deploy.sh's JSON) [deployment.json]; DELAY for schedule [the timelock's minimum
# delay; the first root is scheduled with DELAY=172800, 48 h]; SALT [0x0…0]: a schedule and its execute must use the
# same, and repeating an identical call needs a new one. LIST, for scheduling a correction of a key that has no
# override and is passed without a leaf: the migration list, as its published files (a directory, as zil-snapshot
# merkle or fetch writes it) or as the list itself (snapshot.csv); ZIL_SNAPSHOT, the binary that reads it
# [../snapshot/target/release/zil-snapshot, built with cargo build --release in snapshot/].
# Without SEND_KEY or UNLOCKED it prints the transaction for the Safe ({to, value, data}); SEND_KEY=<key> sends it from
# that key and UNLOCKED=1 sends it as the Safe on a node that impersonates it (anvil), both for rehearsals.
set -euo pipefail

: "${RPC:?RPC is required}"
DEPLOYMENT=${DEPLOYMENT:-deployment.json}
SALT=${SALT:-0x0000000000000000000000000000000000000000000000000000000000000000}
PREDECESSOR=0x0000000000000000000000000000000000000000000000000000000000000000
ZIL_SNAPSHOT=${ZIL_SNAPSHOT:-$(cd "$(dirname "$0")" && pwd)/../snapshot/target/release/zil-snapshot}
usage() { sed -n "2,$(( $(grep -n '^set -euo pipefail' "$0" | cut -d: -f1) - 1 ))p" "$0" >&2; exit 2; }
die() { echo "governance.sh: $*" >&2; exit 1; }
[ $# -ge 1 ] || usage
ESCROW=$(jq -r .escrow "$DEPLOYMENT")
TIMELOCK=$(jq -r .timelock "$DEPLOYMENT")
SAFE=$(jq -r .safe "$DEPLOYMENT")

role() {   # guardian -> the role's bytes32; the admin role moves with transfer-admin
  case $1 in
    guardian) cast keccak GUARDIAN_ROLE ;;
    admin) die "the admin role moves with transfer-admin and accept-admin, not grant-role or revoke-role" ;;
    *) die "<role> is guardian, not $1" ;;
  esac
}
escrow_call() { cast call --rpc-url "$RPC" "$ESCROW" "$@" | cut -d' ' -f1; }
is_key() { [[ $1 =~ ^0x[0-9a-fA-F]{64}$ ]] || die "<key> is keccak256(address), 32 bytes (cast keccak <address>), not $1"; }
word() { cast abi-encode 'f(uint256)' "$1"; }   # an amount as cast reads it (decimal, hex, 1e21), as one 32-byte word
check_correction() {   # <key> <expected> <amount> [<leafAmount> <proof>]: see "schedule set-entitlement" above
  local key=$1 expected=$2 leaf=${4:-0} proof override current listed
  proof=$(echo "${5:-[]}" | jq -c . | tr -d '"')
  is_key "$key"
  [ "$(escrow_call 'root()(bytes32)')" != 0x0000000000000000000000000000000000000000000000000000000000000000 ] \
    || die "the escrow has no root yet: corrections are scheduled once it is set"
  override=$(cast call --rpc-url "$RPC" "$ESCROW" 'overrideOf(bytes32)(uint256,bool)' "$key")
  if [ "$(echo "$override" | sed -n 2p)" = true ]; then
    current=$(echo "$override" | sed -n 1p | cut -d' ' -f1)
  elif [ "$(word "$leaf")" != "$(word 0)" ]; then
    current=$(cast call --rpc-url "$RPC" "$ESCROW" 'claimable(bytes32,uint256,bytes32[])(uint256)' "$key" "$leaf" "$proof" \
      | cut -d' ' -f1)
    [ "$(word "$current")" = "$(word "$leaf")" ] || die "<leafAmount> and <proof> are not the leaf of $key in the escrow's list"
  else
    [ -n "${LIST:-}" ] || die "$key has no override: LIST is needed to check that it is not in the list"
    [ -x "$ZIL_SNAPSHOT" ] || die "no zil-snapshot at $ZIL_SNAPSHOT: build it (cd snapshot && cargo build --release) or set ZIL_SNAPSHOT"
    listed=$("$ZIL_SNAPSHOT" proof "$key" "$LIST" --escrow "$ESCROW" --eth-rpc "$RPC" | jq -r .amount) \
      || die "could not look $key up in $LIST: is it the list whose root the escrow holds?"
    [ "$listed" = 0 ] || die "$key is in the list with $listed: pass that as <leafAmount>, with its <proof> (zil-snapshot proof)"
    current=0
  fi
  [ "$(word "$expected")" = "$(word "$current")" ] \
    || die "<expected> is $expected, but the unclaimed amount of $key is $current now"
}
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
  freeze)   # the Safe as guardian
    [ $# = 2 ] || usage
    is_key "$2"
    direct "$SAFE" "$(cast calldata 'freeze(bytes32)' "$2")"
    echo "freeze: $2 frozen until $(date -u -d "@$(escrow_call 'frozenUntil(bytes32)(uint64)' "$2")" '+%Y-%m-%d %H:%M UTC')"
    exit 0 ;;
  accept-admin)   # the pending admin
    [ $# = 1 ] || usage
    PENDING=$(cast call --rpc-url "$RPC" "$ESCROW" 'pendingDefaultAdmin()(address,uint48)' | sed -n 1p)
    [ "$PENDING" != 0x0000000000000000000000000000000000000000 ] || die "no pending admin"
    direct "$PENDING" "$(cast calldata 'acceptDefaultAdminTransfer()')"
    echo "accept-admin: admin=$(escrow_call 'defaultAdmin()(address)')"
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
    [ "$PHASE" != schedule ] || check_correction "$@"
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
    [ "$PHASE" = cancel ] || RPC=$RPC DEPLOYMENT=$DEPLOYMENT "$(dirname "$0")/upgrade.sh" check "$1" >&2 \
      || die "the upgrade's dry run failed"
    TARGET=$ESCROW DATA=$(cast calldata 'upgradeToAndCall(address,bytes)' "$1" 0x) ;;
  unpause)
    [ $# = 0 ] || usage
    TARGET=$ESCROW DATA=$(cast calldata 'unpause()') ;;
  transfer-admin)
    [ $# = 1 ] || usage
    TARGET=$ESCROW DATA=$(cast calldata 'beginDefaultAdminTransfer(address)' "$1") ;;
  cancel-admin-transfer)
    [ $# = 0 ] || usage
    TARGET=$ESCROW DATA=$(cast calldata 'cancelDefaultAdminTransfer()') ;;
  grant-role|revoke-role)
    [ $# = 2 ] || usage
    TARGET=$ESCROW DATA=$(cast calldata "${ACTION%-role}Role(bytes32,address)" "$(role "$1")" "$2") ;;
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
