#!/usr/bin/env bash
# The Safe's transactions to the timelock that administers L1Escrow (its default admin, DEFAULT_ADMIN_ROLE): every
# privileged action is scheduled, waits at least the timelock's delay, and is then executed, both as public events (CallScheduled, CallExecuted).
#
#   governance.sh schedule|execute|cancel <action> [args]   a timelock operation (actions below)
#   governance.sh pause                                     the guardian's call: stops all claims at once
#   governance.sh freeze <account>                          the guardian's call: stops one key's claims at once
#   governance.sh claim-for <address|file>...               the guardian's call: claims for EVM accounts, each paid
#                                                           to its own address (escrow VERSION 2)
#   governance.sh accept-admin                              the call of a pending admin that is not a timelock
#   governance.sh -h                                        this help
#
# <account> is a key (keccak256 of the address, 0x + 64 hex digits), an EVM address (0x…) or a legacy Zilliqa address
# (zil1…); an address is turned into its key by zil-snapshot (ZIL_SNAPSHOT), which prints both, to check before signing.
#
# A timelock operation takes two Safe transactions: schedule, then, once the delay has passed, execute, with the same
# action, arguments and SALT. The script refuses a phase that would revert: scheduling an operation that is scheduled
# or done, executing one that is not scheduled or not yet executable (it says from when), cancelling one that is not
# pending. Amounts are in wei (1 ZIL = 10^18 wei); the script prints them in ZIL as well, to check before signing.
#
# pause is the Safe's call to the escrow itself, as a guardian (GUARDIAN_ROLE): it stops all claims at once, without the timelock.
# Claims resume only through the timelock (unpause).
#
# freeze is the guardian's call too: it stops the claims of one key at once, for the escrow's FREEZE_WINDOW, while
# every other key keeps claiming. It is for a correction that lowers the key's entitlement: scheduled in public, the
# correction would otherwise be outrun by a claim. Send the freeze and the correction's schedule in one Safe
# transaction (schedule set-entitlement does that for a lowering, see below). No call ends a freeze: it runs out, or
# the key's correction ends it when it executes, and only a correction lets the guardian freeze the key again. That
# limit is deliberate: the guardian freezes at once, without the timelock's public delay, so if it could freeze a key
# again whenever a freeze ran out, it could block any holder's claims for good on its own. With one freeze per
# correction, the guardian alone can block a key for FREEZE_WINDOW at most; anything longer is a correction, scheduled
# in public through the timelock.
#
# claim-for is the guardian's call too (VERSION 2 of the escrow): it claims for EVM accounts whose holders asked for
# it, e.g. exchanges that do not claim themselves, and pays each its entitlement at its own address, as if it had
# claimed directly. The guardian chooses when, never to whom. Its arguments are 0x… addresses, or files that list one
# address a line (# starts a comment). Each address's leaf (its amount and Merkle proof) is looked up in LIST, whose
# root must be the escrow's. Addresses that cannot be paid now are left out, with the reason: claimed (or corrected
# to 0), frozen, not in the list and without a correction, or listed a second time. A 32-byte key is refused: the
# escrow pays an address, which a key does not reveal. The rest go out in Safe transactions of BATCH addresses
# each [100], one claimFor call each; each is estimated, and refused if it needs more than MAX_GAS [14000000], which
# leaves room for the Safe's own gas under Ethereum's limit of 16,777,216 gas per transaction (EIP-7825): lower
# BATCH then. An address that has claimed or been frozen by the time a transaction is mined is skipped there
# (ClaimSkipped), the others are still paid. ONLY FOR EVM ACCOUNTS whose holder uses the same key on Ethereum: the
# 0x… form of a legacy (zil1…) account has no Ethereum key, the ZIL paid to it would be lost, and neither the escrow
# nor this script can tell the two apart. A zil1… address is refused: a legacy account claims with the ZKP app.
#
# Who governs, and how it changes. The operations go to the escrow's admin as the chain says now (defaultAdmin), which
# must be a timelock; the deployment's timelock only until the admin moves. They are sent by SAFE (below): the
# timelock's proposer schedules, its executor executes, its canceller cancels, and a guardian pauses, freezes and
# claims for EVM accounts (claim-for); the
# script refuses a transaction whose sender lacks that role, since it would revert. Governance is replaced in one of
# two ways:
#   - new holders of the timelock's roles, the timelock staying the escrow's admin (the usual way, e.g. a voting
#     contract as proposer): the timelock administers its own roles, so grant-role and revoke-role proposer, executor
#     and canceller are operations of the timelock on itself. Grant the new holder each role, execute those grants,
#     then revoke the old holder's (the timelock cannot list a role's holders: a revocation that leaves a role without a
#     holder stops that role for good). From then on, SAFE is the new holder;
#   - a new timelock as the escrow's admin: the admin role has one holder and moves in two steps (OpenZeppelin's
#     default admin rules). The current timelock schedules and executes transfer-admin <new timelock>, which only names
#     the pending admin; the new timelock then schedules and executes accept-admin, its own call to
#     acceptDefaultAdminTransfer() (SAFE is the new timelock's proposer and executor), once the escrow's admin delay
#     (defaultAdminDelay, 0 at deployment) has passed. Until then the current timelock stays the admin; a later
#     transfer-admin replaces the pending admin, and cancel-admin-transfer withdraws it.
# A pending admin that is not a timelock (a key, or a Safe) accepts with its own call instead, governance.sh
# accept-admin: SEND_KEY is its key, UNLOCKED=1 sends as it on anvil, and otherwise the script prints the transaction
# for it. grantRole and revokeRole cannot move the escrow's admin role. Renouncing it leaves the escrow without an
# admin for good (no root, correction, sweep, upgrade or unpause): it takes a transfer-admin
# 0x0000000000000000000000000000000000000000, then the admin's own renounceRole after the admin delay.
#
# cancel removes a scheduled operation that has not executed (SAFE, the timelock's canceller), e.g. a correction
# whose execute reverts with BalanceChanged because a claim landed during the delay: its <expected> is fixed when it
# is scheduled, and it could become executable again if a later correction restores that balance. Schedule a new
# correction with the current amount as <expected>, and cancel the stale one with the same action, args and SALT.
# Cancelling a lowering does not end its key's freeze: the key stays frozen until the freeze runs out, and the freeze
# stays used up until a correction of the key executes (a later lowering needs one that keeps the amount first).
#
# Actions (the call the timelock makes):
#   set-root <root.json>                        setRoot(root, total) from the merkle stage's root.json; once only
#   set-entitlement <account> <expected> <amount>   (amounts in wei)
#                                               setEntitlement: the key's entitlement becomes <amount>; the key's leaf
#                                               (its amount and Merkle proof) is looked up in LIST
#   sweep <to> <amount>                         sweepUnallocated(to, amount), amount in wei
#   update-delay <seconds>                      the timelock's own updateDelay(seconds)
#   upgrade <implementation>                    upgradeToAndCall(implementation, ""): an implementation that
#                                               upgrade.sh deploy deployed; schedule and execute first run upgrade.sh
#                                               check, the upgrade's dry run on a fork (KEYS, ALLOW_CHANGES)
#   unpause                                     unpause(): claims resume
#   transfer-admin <address>                    beginDefaultAdminTransfer(address): names the pending admin
#   cancel-admin-transfer                       cancelDefaultAdminTransfer(): withdraws the pending admin
#   accept-admin                                acceptDefaultAdminTransfer(), through the pending admin, a new timelock:
#                                               it takes over the escrow's admin role
#   grant-role <role> <address>                 grantRole: guardian, the escrow's role, who can pause, freeze and
#                                               claim for EVM accounts; or
#                                               proposer, executor or canceller, the timelock's roles, granted by the
#                                               timelock itself. Each role can have several holders. A proposer cannot
#                                               cancel: grant it canceller as well. Executor to
#                                               0x0000000000000000000000000000000000000000: anyone can execute an
#                                               operation once it is ready
#   revoke-role <role> <address>                revokeRole, the same roles; replacing a holder is a grant, executed,
#                                               then a revoke
#
# set-entitlement passes the key's leaf from LIST (its amount and proof, or 0 and no proof for a key that is not in
# the list), so schedule, execute and cancel always build the same call. The escrow cannot tell a key that is not in
# the list from a listed key passed without its leaf: that correction would replace the leaf, leave its amount in
# `outstanding` for good, and still execute after the key has claimed, paying both; looking the leaf up in the list
# rules that out. LIST's root must be the escrow's, so corrections are scheduled once the root is set. schedule only
# takes a correction that matches the key's entitlement as it is now: <expected> must be the key's unclaimed amount,
# its override's if it has one, otherwise its leaf's, otherwise 0.
#
# A lowering (<amount> below <expected>) is protected by a freeze, so that a claim cannot outrun it during the delay:
#   - the key is not frozen: schedule outputs one Safe transaction of two calls, the guardian's freeze and then the
#     timelock's schedule (with SEND_KEY or UNLOCKED it sends both, in that order); its DELAY must be shorter than the
#     escrow's freeze window, or the freeze would end before the correction can execute;
#   - the key is frozen until after the correction can execute: schedule outputs the schedule alone; so when the
#     guardian and the proposer are different accounts, the guardian freezes the key first (governance.sh freeze),
#     and the proposer then schedules the lowering;
#   - the key's freeze is used up (it ran out, or ends before the correction can execute): schedule refuses, since the
#     escrow allows another freeze only after a correction of the key. Schedule and execute a correction that keeps
#     the current amount (<amount> = <expected>) first; the key can claim during its delay. Then lower it, frozen.
# The correction must execute before the freeze ends: schedule requires its DELAY plus FREEZE_MARGIN (in seconds, for
# signing and sending the execute) [86400, 1 day] to end before the freeze does, and says by when to act.
# NO_FREEZE=1 schedules a lowering without the freeze: the key can claim its current amount during the delay, and
# the correction then reverts (BalanceChanged).
# A legacy account that has claimed is paid a correction only on a new proof from the ZKP app, for another destination:
# the escrow does not pay the proof it claimed with again (ProofAlreadyPaid).
#
# Environment: RPC (of the deployment's chain, which is checked), DEPLOYMENT (deploy.sh's JSON) [deployment.json];
# SAFE, the account that sends the transactions: the timelock's proposer, executor or canceller for an operation, a
# guardian for pause, freeze and claim-for [the deployment's Safe]; set it once those roles have moved to another account;
# TIMELOCK, the timelock an operation goes to [the escrow's admin; for accept-admin, the pending admin]: set it only
# to cancel, or execute, an operation still pending on a timelock that is no longer the admin (the script says so);
# DELAY, in seconds, for schedule: this operation's delay [the timelock's minimum delay], at least that minimum
# (MIN_DELAY in deploy.sh) and at most 30 days unless LONG_DELAY=1; FREEZE_MARGIN, in seconds [86400, 1 day]: the time
# left to execute a lowering before its key's freeze ends (see set-entitlement), and the margin update-delay keeps:
# update-delay refuses a delay over 30 days, or one whose sum with FREEZE_MARGIN exceeds the escrow's freeze window,
# unless LONG_DELAY=1; SALT [0x0…0]: a schedule and its execute must use the same, and repeating an identical call
# needs a new one. For upgrade, the dry run's settings (upgrade.sh -h): FORK_PORT, KEYS, ALLOW_CHANGES. LIST, for set-entitlement: the migration list, as its published
# files (a directory, as zil-snapshot merkle or fetch writes it) or as the list itself (snapshot.csv); ZIL_SNAPSHOT,
# the binary that reads it and turns addresses into keys [../snapshot/target/release/zil-snapshot, built with cargo
# build --release in snapshot/].
# For claim-for: LIST and ZIL_SNAPSHOT as for set-entitlement; BATCH, the addresses per Safe transaction [100];
# MAX_GAS, the most gas one claimFor call may need [14000000].
# Output: without SEND_KEY or UNLOCKED it prints, as JSON, the transaction for the Safe: chainId and safe (the
# sender, to check that it is the right Safe on the right chain), and to, value and data, which are what to enter in the Safe app; call
# (what the timelock will call) and operationId are for information. A frozen lowering is one Safe transaction of two
# calls ({calls: [...]}), sent as one batch in that order (e.g. the Safe app's Transaction Builder). After a schedule
# it says from when the operation is executable. claim-for prints one Safe transaction per batch instead:
# {note, chainId, safe, transactions: [{to, value, data, accounts, total}, ...]}, each entry sent on its own, with
# accounts (how many it pays) and total (in wei) for information. SEND_KEY=<key> sends the transaction from that key and UNLOCKED=1 as
# the Safe on a node that impersonates it (anvil), both for rehearsals only.
set -euo pipefail

help() { sed -n "2,$(( $(grep -n '^set -euo pipefail' "$0" | cut -d: -f1) - 1 ))p" "$0" | sed -E 's/^# ?//'; }
usage() { echo "governance.sh: $*. governance.sh -h for help" >&2; exit 2; }
case "${1:-}" in
  -h | --help | help) help; exit 0 ;;
  '') help >&2; exit 2 ;;
  pause | freeze | accept-admin | claim-for) ;;
  schedule | execute | cancel) [ $# -ge 2 ] || usage "$1 needs an action: $1 <action> [args] (the actions are listed in governance.sh -h)" ;;
  *) usage "unknown command $1: schedule, execute or cancel <action>, or pause, freeze, claim-for or accept-admin" ;;
esac
[ -n "${RPC:-}" ] || { echo "governance.sh: RPC is required (governance.sh -h lists the settings)" >&2; exit 2; }
DEPLOYMENT=${DEPLOYMENT:-deployment.json}
SALT=${SALT:-0x0000000000000000000000000000000000000000000000000000000000000000}
PREDECESSOR=0x0000000000000000000000000000000000000000000000000000000000000000
ZIL_SNAPSHOT=${ZIL_SNAPSHOT:-$(cd "$(dirname "$0")" && pwd)/../snapshot/target/release/zil-snapshot}
die() { echo "governance.sh: $*" >&2; exit 1; }
[ -f "$DEPLOYMENT" ] || die "no deployment file at $DEPLOYMENT: set DEPLOYMENT to deploy.sh's JSON"
ESCROW=$(jq -r .escrow "$DEPLOYMENT")
SAFE=${SAFE:-$(jq -r .safe "$DEPLOYMENT")}
CHAIN=$(cast chain-id --rpc-url "$RPC") || die "the RPC $RPC does not answer"
[ "$CHAIN" = "$(jq -r .chainId "$DEPLOYMENT")" ] \
  || die "the RPC is chain $CHAIN, but $DEPLOYMENT is a deployment on chain $(jq -r .chainId "$DEPLOYMENT")"
[ "$(cast code --rpc-url "$RPC" "$ESCROW")" != 0x ] || die "no escrow at $ESCROW on chain $CHAIN: is $DEPLOYMENT this chain's deployment?"
[ "$1" = accept-admin ] || [[ $SAFE =~ ^0x[0-9a-fA-F]{40}$ ]] || die "SAFE is the address of the account that sends the transactions, not $SAFE"
# the escrow's admin as the chain says now: the timelock the operations go to (see "Who governs" in governance.sh -h)
ADMIN=$(cast call --rpc-url "$RPC" "$ESCROW" 'defaultAdmin()(address)')
is_timelock() { cast call --rpc-url "$RPC" "$1" 'getMinDelay()(uint256)' >/dev/null 2>&1; }
GUARDIAN_ROLE=$(cast keccak GUARDIAN_ROLE)
is_guardian() { [ "$(cast call --rpc-url "$RPC" "$ESCROW" 'hasRole(bytes32,address)(bool)' "$GUARDIAN_ROLE" "$1")" = true ]; }
need_guardian() {   # SAFE sends a guardian's call
  is_guardian "$SAFE" || die "$SAFE is not a guardian of the escrow: its pause, freeze or claim-for would revert. SAFE=<a guardian> sends it (governance.sh -h, \"Who governs\")"
}
need_guardian_for_lowering() {   # <account>: SAFE freezes the key and schedules the lowering in one transaction
  is_guardian "$SAFE" || die "a lowering freezes its key and is scheduled in one transaction from SAFE, but $SAFE is not a guardian of the escrow. If the guardian and the proposer are different accounts: the guardian freezes the key first (SAFE=<a guardian> governance.sh freeze $1), then run this schedule again, which then schedules the lowering alone"
}
zil() { echo "$(cast to-unit "$(dec "$1")" ether) ZIL"; }   # an amount in wei, as ZIL
when() { date -u -d "@$1" '+%Y-%m-%d %H:%M UTC'; }
is_address() {   # <value> <name>: 0x and 40 hex digits; a mixed-case address must have a valid EIP-55 checksum
  [[ $1 =~ ^0x[0-9a-fA-F]{40}$ ]] || die "$2 is an address, 0x and 40 hex digits, not $1"
  if [[ ${1#0x} =~ [a-f] && ${1#0x} =~ [A-F] ]]; then
    [ "$(cast to-check-sum-address "$1")" = "$1" ] || die "$2 $1 has a wrong checksum (EIP-55): a mistyped address? It would be $(cast to-check-sum-address "$1") if the letters' case were right"
  fi
}
is_amount() {   # <value> <name>: an amount in wei as cast reads it (decimal, 0x… hex, or 1e21), not negative
  [[ $1 =~ ^(0x[0-9a-fA-F]+|[0-9]+(e[0-9]+)?)$ ]] && cast to-dec "$(cast abi-encode 'f(uint256)' "$1" 2>/dev/null)" >/dev/null 2>&1 \
    || die "$2 is an amount in wei (1 ZIL = 1000000000000000000), not $1"
}
is_seconds() { [[ $1 =~ ^[0-9]+$ ]] || die "$2 is a number of seconds, not $1"; }
ZERO_ADDRESS=0x0000000000000000000000000000000000000000
sender_is() {   # <address>: SEND_KEY (rehearsals) must be that account's key, or the transaction would revert
  local from
  from=$(cast wallet address --private-key "$SEND_KEY" 2>/dev/null) || die "SEND_KEY is not a private key"
  [ "$(echo "$from" | tr 'A-F' 'a-f')" = "$(echo "$1" | tr 'A-F' 'a-f')" ] \
    || die "SEND_KEY is the key of $from, but this transaction must come from $1 (SAFE, or the pending admin)"
}
[[ $SALT =~ ^0x[0-9a-fA-F]{64}$ ]] || die "SALT is 32 bytes, 0x and 64 hex digits, not $SALT"

role() {   # <role> -> ROLE (its bytes32) and ROLE_AT (the contract that holds it); the admin role moves with transfer-admin
  case $1 in
    guardian) ROLE=$GUARDIAN_ROLE ROLE_AT=$ESCROW ;;
    proposer | executor | canceller) ROLE=$(cast keccak "$(echo "$1" | tr 'a-z' 'A-Z')_ROLE") ROLE_AT=$TIMELOCK ;;
    admin) die "the escrow's admin role moves with transfer-admin and accept-admin, not grant-role or revoke-role" ;;
    *) die "<role> is guardian, proposer, executor or canceller, not $1" ;;
  esac
}
holds() {   # <role> <account>: whether the account holds the role (ROLE and ROLE_AT from role)
  role "$1"
  [ "$(cast call --rpc-url "$RPC" "$ROLE_AT" 'hasRole(bytes32,address)(bool)' "$ROLE" "$2")" = true ]
}
escrow_call() { cast call --rpc-url "$RPC" "$ESCROW" "$@" | cut -d' ' -f1; }
lc() { echo "$1" | tr 'A-F' 'a-f'; }
add() {   # <a> <b>: a + b, for decimal amounts beyond bash's 64-bit arithmetic, digit by digit
  local a=$1 b=$2 sum= carry=0 d
  while [ -n "$a$b" ] || [ $carry != 0 ]; do
    d=$(( ${a: -1:1}0 / 10 + ${b: -1:1}0 / 10 + carry ))
    sum=$((d % 10))$sum carry=$((d / 10)) a=${a%?} b=${b%?}
  done
  echo "${sum:-0}"
}
word() { cast abi-encode 'f(uint256)' "$1"; }   # an amount as cast reads it (decimal, hex, 1e21), as one 32-byte word
dec() { cast to-dec "$(word "$1")"; }           # the same amount in decimal
below() {   # <a> <b>: a < b, for amounts beyond bash's 64-bit arithmetic (decimal strings, compared by length first)
  local a b
  a=$(dec "$1") b=$(dec "$2")
  [ ${#a} -lt ${#b} ] || { [ ${#a} -eq ${#b} ] && [[ $a < $b ]]; }
}
need_zil_snapshot() {
  [ -x "$ZIL_SNAPSHOT" ] || die "no zil-snapshot at $ZIL_SNAPSHOT: build it (cd snapshot && cargo build --release) or set ZIL_SNAPSHOT"
}
account_key() {   # <account> -> its key; prints the address and the key to stderr, to check before signing
  local out
  if [[ $1 =~ ^0x[0-9a-fA-F]{64}$ ]]; then echo "$1"; return; fi
  [[ ! $1 =~ ^0x[0-9a-fA-F]{40}$ ]] || is_address "$1" "<account>"
  need_zil_snapshot
  local err
  err=$(mktemp)
  out=$("$ZIL_SNAPSHOT" key "$1" 2>"$err") \
    || { local why; why=$(grep -v '^\[' "$err" | tail -1); rm -f "$err"; die "<account> is a key (0x + 64 hex digits), an address (0x…) or a legacy address (zil1…), not $1${why:+ ($why)}"; }
  rm -f "$err"
  echo "account $1: address $(echo "$out" | jq -r .address), key $(echo "$out" | jq -r .key)" >&2
  echo "$out" | jq -r .key
}
list_leaf() {   # <key>: LEAF and PROOF, the key's leaf in LIST (0 and [] when it is not in the list)
  local out
  [ -n "${LIST:-}" ] || die "LIST is needed for set-entitlement: the key's leaf is looked up in the migration list"
  need_zil_snapshot
  local err
  err=$(mktemp)
  out=$("$ZIL_SNAPSHOT" proof "$1" "$LIST" --escrow "$ESCROW" --eth-rpc "$RPC" 2>"$err") \
    || { local why; why=$(grep -v '^\[' "$err" | tail -1); rm -f "$err"; die "could not look $1 up in $LIST${why:+: $why}"; }
  rm -f "$err"
  LEAF=$(echo "$out" | jq -r .amount)
  PROOF=$(echo "$out" | jq -c '.proof // []' | tr -d '"')
}
check_correction() {   # <key> <expected>: see "set-entitlement" above (LEAF and PROOF from list_leaf)
  local key=$1 expected=$2 override current
  [ "$(escrow_call 'root()(bytes32)')" != 0x0000000000000000000000000000000000000000000000000000000000000000 ] \
    || die "the escrow has no root yet: corrections are scheduled once it is set"
  override=$(cast call --rpc-url "$RPC" "$ESCROW" 'overrideOf(bytes32)(uint256,bool)' "$key")
  if [ "$(echo "$override" | sed -n 2p)" = true ]; then
    current=$(echo "$override" | sed -n 1p | cut -d' ' -f1)
  elif [ "$LEAF" != 0 ]; then
    current=$(cast call --rpc-url "$RPC" "$ESCROW" 'claimable(bytes32,uint256,bytes32[])(uint256)' "$key" "$LEAF" "$PROOF" \
      | cut -d' ' -f1)
    [ "$(word "$current")" = "$(word "$LEAF")" ] || die "the leaf of $key in $LIST is not in the escrow's list"
  else
    current=0
  fi
  [ "$(word "$expected")" = "$(word "$current")" ] \
    || die "<expected> is $expected, but the unclaimed amount of $key is $current now"
}
FREEZE_FIRST=0 DEADLINE=
check_freeze() {   # <key> <expected> <amount> <delay>: a lowering is frozen during its delay (see "set-entitlement")
  local key=$1 until now window margin
  below "$3" "$2" || return 0
  if [ "${NO_FREEZE:-0}" = 1 ]; then
    echo "warning: a lowering without a freeze (NO_FREEZE=1): $key can claim $2 until the correction executes" >&2
    return 0
  fi
  # the escrow lets a key claim from the moment its freeze ends, and the correction can execute only once its delay has
  # passed: there must be time between the two for the Safe to sign and send the execute
  margin=${FREEZE_MARGIN:-86400}
  is_seconds "$margin" FREEZE_MARGIN
  until=$(escrow_call 'frozenUntil(bytes32)(uint64)' "$key")
  now=$(cast block --rpc-url "$RPC" latest -f timestamp)
  if [ "$until" = 0 ]; then
    window=$(escrow_call 'FREEZE_WINDOW()(uint64)')
    [ $((MIN + margin)) -le "$window" ] \
      || die "the escrow's freeze window ($window s) is shorter than the timelock's minimum delay ($MIN s) plus FREEZE_MARGIN ($margin s): no lowering can be protected by a freeze. Lower FREEZE_MARGIN if a shorter margin is acceptable, or NO_FREEZE=1 to lower unprotected; a longer freeze window needs an upgrade"
    [ $(($4 + margin)) -le "$window" ] \
      || die "a lowering's freeze lasts $window s, but its DELAY is $4 s: that leaves less than FREEZE_MARGIN ($margin s) to execute the correction before the freeze ends and the key can claim. Schedule it with a DELAY of at most $((window - margin)) s"
    FREEZE_FIRST=1
    DEADLINE="the correction must be executed within $((window - $4)) s after it becomes executable, before the key's freeze (set in this transaction) ends"
    echo "a lowering: the key is frozen in the same Safe transaction, before the correction is scheduled; $DEADLINE" >&2
  elif [ "$until" -le $((now + $4 + margin)) ]; then
    die "a lowering of $key needs a freeze until well after its delay, but the key's freeze is used up (it ends $(when "$until")), and the escrow allows another freeze only after a correction of the key. Schedule and execute a correction that keeps the current amount first (set-entitlement <account> $2 $2; the key can claim during its delay), then this one; or NO_FREEZE=1 to lower it unprotected"
  else
    DEADLINE="the key is frozen until $(when "$until"): mine this Safe transaction before $(when $((until - $4 - margin))) and execute the correction before $(when "$until"), or the key can claim first"
    echo "$DEADLINE" >&2
  fi
}
direct() {   # <sender> <calldata>: a call straight to the escrow, not through the timelock
  if [ -n "${SEND_KEY:-}" ]; then
    sender_is "$1"
    cast send -q --rpc-url "$RPC" --private-key "$SEND_KEY" "$ESCROW" "$2"
  elif [ "${UNLOCKED:-0}" = 1 ]; then
    cast send -q --rpc-url "$RPC" --unlocked --from "$1" "$ESCROW" "$2"
  else
    jq -n --arg to "$ESCROW" --arg data "$2" --arg safe "$1" --argjson chainId "$CHAIN" \
      '{note: "one transaction from safe (the guardian, or the pending admin) on this chain: enter to, value and data in the Safe app", chainId: $chainId,
        safe: $safe, to: $to, value: "0", data: $data}'
    exit 0
  fi
}
case $1 in
  pause)   # the Safe as guardian
    [ $# = 1 ] || usage "pause takes no arguments (it is the guardian's own call, not a timelock action)"
    [ "$(escrow_call 'paused()(bool)')" = false ] || die "the escrow is paused already: nothing to pause (claims resume with schedule and execute unpause)"
    need_guardian
    echo "pause: stops all claims at once; they resume only through the timelock (schedule unpause, then execute it after the delay)" >&2
    direct "$SAFE" "$(cast calldata 'pause()')"
    echo "pause: paused=$(escrow_call 'paused()(bool)')"
    exit 0 ;;
  freeze)   # the Safe as guardian
    [ $# = 2 ] || usage "freeze takes one argument: freeze <account>"
    KEY=$(account_key "$2")
    need_guardian
    [ "$(escrow_call 'frozenUntil(bytes32)(uint64)' "$KEY")" = 0 ] \
      || die "$KEY's freeze is used up (frozen until $(when "$(escrow_call 'frozenUntil(bytes32)(uint64)' "$KEY")")); only a correction of the key allows another"
    echo "warning: this uses $KEY's only freeze until a correction of the key executes; to lower its entitlement, run schedule set-entitlement instead, which freezes the key in the same Safe transaction" >&2
    if [ -n "${LIST:-}" ] && [ "$(escrow_call 'root()(bytes32)')" != 0x0000000000000000000000000000000000000000000000000000000000000000 ]; then
      list_leaf "$KEY"
      [ "$LEAF" != 0 ] || [ "$(cast call --rpc-url "$RPC" "$ESCROW" 'overrideOf(bytes32)(uint256,bool)' "$KEY" | sed -n 2p)" = true ] \
        || echo "warning: $KEY is not in the list and has no correction: it has nothing to claim" >&2
    fi
    direct "$SAFE" "$(cast calldata 'freeze(bytes32)' "$KEY")"
    echo "freeze: $KEY frozen until $(date -u -d "@$(escrow_call 'frozenUntil(bytes32)(uint64)' "$KEY")" '+%Y-%m-%d %H:%M UTC')"
    exit 0 ;;
  claim-for)   # the Safe as guardian, for EVM accounts
    [ $# -ge 2 ] || usage "claim-for takes one or more addresses or files of addresses: claim-for <address|file>..."
    shift
    [ "$(escrow_call 'VERSION()(uint64)' 2>/dev/null || echo 1)" -ge 2 ] \
      || die "the escrow's implementation has no claimFor (VERSION $(escrow_call 'VERSION()(uint64)' 2>/dev/null || echo ?)): upgrade it to L1Escrow_v2 first (upgrade.sh -h)"
    need_guardian
    [ "$(escrow_call 'root()(bytes32)')" != 0x0000000000000000000000000000000000000000000000000000000000000000 ] \
      || die "the escrow has no root yet: nothing can be claimed"
    [ "$(escrow_call 'paused()(bool)')" = false ] || die "the escrow is paused: claimFor would revert (EnforcedPause)"
    [ -n "${LIST:-}" ] || die "LIST is needed for claim-for: each address's leaf is looked up in the migration list"
    BATCH=${BATCH:-100} MAX_GAS=${MAX_GAS:-14000000}
    [[ $BATCH =~ ^[1-9][0-9]*$ ]] || die "BATCH is a number of addresses per Safe transaction, not $BATCH"
    [[ $MAX_GAS =~ ^[1-9][0-9]*$ ]] || die "MAX_GAS is an amount of gas, not $MAX_GAS"
    [ "${#MAX_GAS}" -le 8 ] && [ "$MAX_GAS" -lt 16777216 ] \
      || die "MAX_GAS $MAX_GAS is not below 16,777,216, Ethereum's limit per transaction (EIP-7825), which also pays the Safe's own gas"
    ADDRS=()
    for arg in "$@"; do
      if [ -f "$arg" ]; then
        while read -r line || [ -n "$line" ]; do   # also a last line without a newline
          line=${line%%#*} line=${line//[[:space:]]/}
          [ -z "$line" ] || ADDRS+=("$line")
        done <"$arg"
      else
        ADDRS+=("$arg")
      fi
    done
    [ ${#ADDRS[@]} -gt 0 ] || die "claim-for: no addresses in $*"
    echo "WARNING: claim-for pays each address its entitlement at the same address on Ethereum. Only for EVM accounts whose holder asked for it and uses the same key on Ethereum: the 0x… form of a legacy (zil1…) account has no Ethereum key, and the ZIL paid to it would be lost" >&2
    NOW=$(cast block --rpc-url "$RPC" latest -f timestamp)
    SEEN=" " PAY_ACCOUNTS=() PAY_LEAVES=() PAY_PROOFS=() PAY_AMOUNTS=() LEFT_OUT=0
    for a in "${ADDRS[@]}"; do
      [[ ! $a =~ ^zil1 ]] || die "$a is a legacy (zil1…) account: it has no Ethereum key to be paid at; its holder claims with the ZKP app"
      [[ ! $a =~ ^0x[0-9a-fA-F]{64}$ ]] || die "$a is a key: claim-for needs the account's address, which it pays"
      is_address "$a" "<address>"
      lowered=$(lc "$a")
      if [[ $SEEN == *" $lowered "* ]]; then echo "left out: $a is listed twice" >&2; LEFT_OUT=$((LEFT_OUT + 1)); continue; fi
      SEEN+="$lowered "
      key=$(cast keccak "$a")
      until=$(escrow_call 'frozenUntil(bytes32)(uint64)' "$key")
      if [ "$until" -gt "$NOW" ]; then
        echo "left out: $a is frozen until $(when "$until")" >&2; LEFT_OUT=$((LEFT_OUT + 1)); continue
      fi
      override=$(cast call --rpc-url "$RPC" "$ESCROW" 'overrideOf(bytes32)(uint256,bool)' "$key")
      if [ "$(echo "$override" | sed -n 2p)" = true ]; then
        amount=$(echo "$override" | sed -n 1p | cut -d' ' -f1) LEAF=0 PROOF='[]'
        [ "$amount" != 0 ] || { echo "left out: $a has claimed (or is corrected to 0)" >&2; LEFT_OUT=$((LEFT_OUT + 1)); continue; }
      else
        list_leaf "$key"
        [ "$LEAF" != 0 ] || { echo "left out: $a is not in the list and has no correction: nothing to claim" >&2; LEFT_OUT=$((LEFT_OUT + 1)); continue; }
        amount=$(cast call --rpc-url "$RPC" "$ESCROW" 'claimable(bytes32,uint256,bytes32[])(uint256)' "$key" "$LEAF" "$PROOF" | cut -d' ' -f1)
        [ "$(word "$amount")" = "$(word "$LEAF")" ] || die "the leaf of $a in $LIST is not in the escrow's list: is LIST the list whose root the escrow holds?"
      fi
      echo "claim-for: $a, $(zil "$amount")" >&2
      PAY_ACCOUNTS+=("$a") PAY_LEAVES+=("$LEAF") PAY_PROOFS+=("$PROOF") PAY_AMOUNTS+=("$amount")
    done
    N=${#PAY_ACCOUNTS[@]}
    [ "$N" -gt 0 ] || die "claim-for: none of the $((${#ADDRS[@]})) addresses has anything to claim now"
    TXS=()
    for ((start = 0; start < N; start += BATCH)); do
      end=$((start + BATCH < N ? start + BATCH : N))
      accounts=$(IFS=,; echo "[${PAY_ACCOUNTS[*]:start:end-start}]")
      leaves=$(IFS=,; echo "[${PAY_LEAVES[*]:start:end-start}]")
      proofs=$(IFS=,; echo "[${PAY_PROOFS[*]:start:end-start}]")
      total=0
      for ((i = start; i < end; i++)); do total=$(add "$total" "${PAY_AMOUNTS[i]}"); done
      data=$(cast calldata 'claimFor(address[],uint256[],bytes32[][])' "$accounts" "$leaves" "$proofs")
      gas=$(cast estimate --rpc-url "$RPC" --from "$SAFE" "$ESCROW" "$data" 2>&1) \
        || die "claimFor of addresses $((start + 1)) to $end would revert: $(echo "$gas" | tail -1)"
      [ "$gas" -le "$MAX_GAS" ] \
        || die "claimFor of addresses $((start + 1)) to $end needs $gas gas, more than MAX_GAS $MAX_GAS: lower BATCH (now $BATCH)"
      echo "transaction $((start / BATCH + 1)): addresses $((start + 1)) to $end, $(zil "$total"), about $gas gas" >&2
      TXS+=("$(jq -n --arg to "$ESCROW" --arg data "$data" --argjson n $((end - start)) --arg total "$total" \
        '{to: $to, value: "0", data: $data, accounts: $n, total: $total}')")
    done
    echo "claim-for: $N addresses in ${#TXS[@]} Safe transaction(s); $LEFT_OUT left out" >&2
    if [ -n "${SEND_KEY:-}" ] || [ "${UNLOCKED:-0}" = 1 ]; then
      [ -z "${SEND_KEY:-}" ] || sender_is "$SAFE"
      for tx in "${TXS[@]}"; do
        if [ -n "${SEND_KEY:-}" ]; then
          cast send -q --rpc-url "$RPC" --private-key "$SEND_KEY" "$ESCROW" "$(echo "$tx" | jq -r .data)"
        else
          cast send -q --rpc-url "$RPC" --unlocked --from "$SAFE" "$ESCROW" "$(echo "$tx" | jq -r .data)"
        fi
      done
      echo "claim-for: outstanding $(zil "$(escrow_call 'outstanding()(uint256)')")"
    else
      printf '%s\n' "${TXS[@]}" | jq -s --arg safe "$SAFE" --argjson chainId "$CHAIN" \
        '{note: "one Safe transaction per entry of transactions, from safe (the guardian) on this chain, each on its own: enter its to, value and data in the Safe app; accounts and total (in wei) are for information",
          chainId: $chainId, safe: $safe, transactions: .}'
    fi
    exit 0 ;;
  accept-admin)   # a pending admin that is not a timelock
    [ $# = 1 ] || usage "accept-admin takes no arguments"
    PENDING=$(cast call --rpc-url "$RPC" "$ESCROW" 'pendingDefaultAdmin()(address,uint48)' | sed -n 1p)
    [ "$PENDING" != 0x0000000000000000000000000000000000000000 ] || die "no pending admin"
    ! is_timelock "$PENDING" \
      || die "the pending admin $PENDING is a timelock: it accepts through its own operation, schedule accept-admin and then execute accept-admin, with SAFE=<its proposer and executor>"
    echo "accept-admin: $PENDING takes over the admin role from $(escrow_call 'defaultAdmin()(address)'); the transaction must come from $PENDING" >&2
    direct "$PENDING" "$(cast calldata 'acceptDefaultAdminTransfer()')"
    echo "accept-admin: admin=$(escrow_call 'defaultAdmin()(address)')"
    exit 0 ;;
esac
[ $# -ge 2 ] || usage "$1 needs an action: $1 <action> [args]"
PHASE=$1 ACTION=$2; shift 2
case $ACTION in
  pause | freeze) usage "$ACTION is not a timelock action: run governance.sh $ACTION directly" ;;
esac
# the timelock the operation goes to: the escrow's admin; for accept-admin, the pending admin, a new timelock; or the
# TIMELOCK setting, for an operation still pending on another timelock
DEPLOYED=$(jq -r .timelock "$DEPLOYMENT")
MOVED= OFF_ADMIN=
if [ "$ACTION" = accept-admin ]; then
  [ $# = 0 ] || usage "accept-admin takes no arguments"
  PENDING=$(cast call --rpc-url "$RPC" "$ESCROW" 'pendingDefaultAdmin()(address,uint48)')
  PENDING_ADMIN=$(echo "$PENDING" | sed -n 1p) ACCEPT_FROM=$(echo "$PENDING" | sed -n 2p | cut -d' ' -f1)
  if [ -n "${TIMELOCK:-}" ]; then
    [[ $TIMELOCK =~ ^0x[0-9a-fA-F]{40}$ ]] || die "TIMELOCK is a timelock's address, not $TIMELOCK"
    is_timelock "$TIMELOCK" || die "TIMELOCK $TIMELOCK is not a timelock"
  else
    TIMELOCK=$PENDING_ADMIN
    MOVED=" (if the accept-admin was scheduled on a timelock that is no longer the pending admin, TIMELOCK=<that timelock> reaches it)"
  fi
  if [ "$PHASE" != cancel ]; then
    [ "$PENDING_ADMIN" != 0x0000000000000000000000000000000000000000 ] \
      || die "the escrow has no pending admin: the current admin's timelock schedules and executes transfer-admin <new timelock> first"
    [ "$(lc "$TIMELOCK")" = "$(lc "$PENDING_ADMIN")" ] \
      || die "the escrow's pending admin is $PENDING_ADMIN, not TIMELOCK $TIMELOCK: only the pending admin can accept"
  fi
  [ "$TIMELOCK" != 0x0000000000000000000000000000000000000000 ] \
    || die "the escrow has no pending admin: set TIMELOCK to the timelock whose accept-admin you cancel"
  is_timelock "$TIMELOCK" || die "the pending admin $TIMELOCK is not a timelock: it accepts with its own call, governance.sh accept-admin"
else
  if [ -n "${TIMELOCK:-}" ]; then
    [[ $TIMELOCK =~ ^0x[0-9a-fA-F]{40}$ ]] || die "TIMELOCK is a timelock's address, not $TIMELOCK"
    is_timelock "$TIMELOCK" || die "TIMELOCK $TIMELOCK is not a timelock"
    if [ "$(lc "$TIMELOCK")" != "$(lc "$ADMIN")" ]; then
      [ "$PHASE" != schedule ] \
        || die "TIMELOCK $TIMELOCK is not the escrow's admin ($ADMIN): an operation scheduled there could not govern the escrow. Unset TIMELOCK to schedule on the admin; TIMELOCK only reaches an operation still pending on a former admin, to cancel or execute it"
      OFF_ADMIN=1
      echo "note: TIMELOCK $TIMELOCK is not the escrow's admin ($ADMIN): it can cancel, or execute an operation that does not call the escrow" >&2
    fi
  else
    TIMELOCK=$ADMIN
    is_timelock "$TIMELOCK" || die "the escrow's admin $TIMELOCK is not a timelock: governance.sh builds timelock operations only"
  fi
  if [ "$(lc "$ADMIN")" != "$(lc "$DEPLOYED")" ]; then
    MOVED=" (the escrow's admin moved from $DEPLOYMENT's timelock $DEPLOYED: TIMELOCK=$DEPLOYED reaches an operation pending there)"
    [ "$(lc "$TIMELOCK")" != "$(lc "$ADMIN")" ] \
      || echo "note: the escrow's admin is the timelock $TIMELOCK, not $DEPLOYMENT's $DEPLOYED: the operation goes to $TIMELOCK" >&2
  fi
fi

case $ACTION in
  set-root)
    [ $# = 1 ] || usage "set-root takes one argument: set-root <root.json> (written by zil-snapshot merkle)"
    jq -e '.root and .total' "$1" >/dev/null 2>&1 || die "$1 is not a root.json with a root and a total (zil-snapshot merkle writes it)"
    [ "$PHASE" != schedule ] || [ "$(escrow_call 'root()(bytes32)')" = 0x0000000000000000000000000000000000000000000000000000000000000000 ] \
      || die "the escrow's root is set already ($(escrow_call 'root()(bytes32)')): it is set once only; corrections go through set-entitlement"
    echo "set-root: root $(jq -r .root "$1"), total $(zil "$(jq -r .total "$1")"), $(jq -r '.entries // "?"' "$1") entries" >&2
    TARGET=$ESCROW DATA=$(cast calldata 'setRoot(bytes32,uint256)' "$(jq -r .root "$1")" "$(jq -r .total "$1")") ;;
  set-entitlement)
    [ $# = 3 ] || usage "set-entitlement takes three arguments: set-entitlement <account> <expected wei> <amount wei>"
    is_amount "$2" "<expected>"; is_amount "$3" "<amount>"
    KEY=$(account_key "$1")
    [ "$(escrow_call 'root()(bytes32)')" != 0x0000000000000000000000000000000000000000000000000000000000000000 ] \
      || die "the escrow has no root yet: corrections are scheduled once it is set"
    list_leaf "$KEY"
    [ "$PHASE" != schedule ] || check_correction "$KEY" "$2"
    echo "set-entitlement: $KEY from $(zil "$2") to $(zil "$3")" >&2
    [ "$LEAF" != 0 ] || [ "$(cast call --rpc-url "$RPC" "$ESCROW" 'overrideOf(bytes32)(uint256,bool)' "$KEY" | sed -n 2p)" = true ] \
      || echo "note: $KEY is not in the list and has no correction yet: this gives it a new entitlement" >&2
    TARGET=$ESCROW
    DATA=$(cast calldata 'setEntitlement(bytes32,uint256,uint256,uint256,bytes32[])' "$KEY" "$2" "$3" "$LEAF" "$PROOF") ;;
  sweep)
    [ $# = 2 ] || usage "sweep takes two arguments: sweep <to> <amount wei>"
    is_address "$1" "<to>"; is_amount "$2" "<amount>"
    [ "$1" != "$ZERO_ADDRESS" ] || die "sweep to the zero address reverts (ZeroAddress)"
    for c in "$(jq -r .token "$DEPLOYMENT"):the token contract (the ZIL would be lost)" "$ESCROW:the escrow itself" "$TIMELOCK:the timelock" "$DEPLOYED:the deployment's timelock"; do
      [ "$(echo "$1" | tr 'A-F' 'a-f')" != "$(echo "${c%%:*}" | tr 'A-F' 'a-f')" ] || die "sweep to ${c#*:}: not a recipient"
    done
    FREE=$(escrow_call 'unallocated()(uint256)')
    echo "sweep: $(zil "$2") to $1, of $(zil "$FREE") unallocated now" >&2
    [ "$PHASE" = cancel ] || ! below "$FREE" "$2" \
      || die "the escrow has only $(zil "$FREE") unallocated: a sweep of $(zil "$2") would revert (ExceedsCap)"
    TARGET=$ESCROW DATA=$(cast calldata 'sweepUnallocated(address,uint256)' "$1" "$2") ;;
  update-delay)
    [ $# = 1 ] || usage "update-delay takes one argument: update-delay <seconds>"
    is_seconds "$1" "<seconds>"
    FREEZE=$(escrow_call 'FREEZE_WINDOW()(uint64)')
    is_seconds "${FREEZE_MARGIN:-86400}" FREEZE_MARGIN
    if [ "$PHASE" = schedule ] && [ "${LONG_DELAY:-0}" != 1 ]; then
      [ "$1" -le 2592000 ] || die "update-delay $1 s is more than 30 days: every later operation (unpause, upgrade, correction) would wait that long; LONG_DELAY=1 if that is intended"
      [ $(($1 + ${FREEZE_MARGIN:-86400})) -le "$FREEZE" ] || die "update-delay $1 s plus FREEZE_MARGIN ${FREEZE_MARGIN:-86400} s exceeds the escrow's freeze window of $FREEZE s: a frozen key's lowering could no longer execute before its freeze ends, which leaves lowerings unprotected until an upgrade; LONG_DELAY=1 if that is intended"
    fi
    echo "update-delay: the timelock's minimum delay from $(cast call --rpc-url "$RPC" "$TIMELOCK" 'getMinDelay()(uint256)' | cut -d' ' -f1) s to $1 s ($(($1 / 3600)) h)" >&2
    [ "$1" -ge 172800 ] || echo "WARNING: a delay under 48 h shortens the time anyone has to see a governance action (an upgrade, a sweep) before it executes" >&2
    TARGET=$TIMELOCK DATA=$(cast calldata 'updateDelay(uint256)' "$1") ;;
  upgrade)
    [ $# = 1 ] || usage "upgrade takes one argument: upgrade <implementation> (deployed by upgrade.sh deploy)"
    is_address "$1" "<implementation>"
    echo "upgrade: the escrow's implementation becomes $1 (the escrow's address and state stay)" >&2
    [ "$PHASE" = cancel ] || RPC=$RPC DEPLOYMENT=$DEPLOYMENT "$(dirname "$0")/upgrade.sh" check "$1" >&2 \
      || die "the upgrade's dry run failed"
    TARGET=$ESCROW DATA=$(cast calldata 'upgradeToAndCall(address,bytes)' "$1" 0x) ;;
  accept-admin)
    echo "accept-admin: the timelock $TIMELOCK takes over the escrow's admin role from $ADMIN" >&2
    if [ "$PHASE" = execute ] && [ "$ACCEPT_FROM" -gt "$(cast block --rpc-url "$RPC" latest -f timestamp)" ]; then
      die "the escrow's admin delay has not passed: the transfer can be accepted from $(when "$ACCEPT_FROM")"
    fi
    TARGET=$ESCROW DATA=$(cast calldata 'acceptDefaultAdminTransfer()') ;;
  unpause)
    [ $# = 0 ] || usage "unpause takes no arguments"
    echo "unpause: claims resume" >&2
    if [ "$(escrow_call 'paused()(bool)')" = false ]; then
      [ "$PHASE" != execute ] || die "the escrow is not paused: unpause would revert (ExpectedPause)"
      [ "$PHASE" != schedule ] || echo "warning: the escrow is not paused now; this unpause executes only if it is paused by then" >&2
    fi
    TARGET=$ESCROW DATA=$(cast calldata 'unpause()') ;;
  transfer-admin)
    [ $# = 1 ] || usage "transfer-admin takes one argument: transfer-admin <new admin>"
    is_address "$1" "<new admin>"
    if [ "$1" = "$ZERO_ADDRESS" ]; then
      echo "WARNING: transfer-admin to the zero address is the first step of renouncing the admin role for good: without an admin, nobody can ever set the root, correct, sweep, upgrade or unpause again" >&2
    else
      echo "transfer-admin: $1 becomes the pending admin; the timelock stays the admin until $1 accepts (accept-admin)" >&2
    fi
    TARGET=$ESCROW DATA=$(cast calldata 'beginDefaultAdminTransfer(address)' "$1") ;;
  cancel-admin-transfer)
    [ $# = 0 ] || usage "cancel-admin-transfer takes no arguments"
    echo "cancel-admin-transfer: withdraws the pending admin" >&2
    TARGET=$ESCROW DATA=$(cast calldata 'cancelDefaultAdminTransfer()') ;;
  grant-role|revoke-role)
    [ $# = 2 ] || usage "$ACTION takes two arguments: $ACTION guardian|proposer|executor|canceller <address>"
    is_address "$2" "<address>"
    role "$1"
    case $1 in
      guardian) WHAT="a guardian (it can pause the claims and freeze keys at once)"
        LOSS="nobody can pause the claims or freeze a key" ;;
      proposer) WHAT="a proposer of the timelock (it can schedule operations)"
        LOSS="nobody can schedule an operation again: no root, correction, sweep, upgrade, unpause or role change, ever" ;;
      executor) WHAT="an executor of the timelock (it can execute an operation once it is ready)"
        LOSS="no operation can execute again" ;;
      canceller) WHAT="a canceller of the timelock (it can cancel a scheduled operation)"
        LOSS="nobody can cancel a scheduled operation" ;;
    esac
    if [ "$ROLE_AT" = "$TIMELOCK" ]; then
      [ "$(cast call --rpc-url "$RPC" "$TIMELOCK" 'hasRole(bytes32,address)(bool)' 0x0000000000000000000000000000000000000000000000000000000000000000 "$TIMELOCK")" = true ] \
        || die "the timelock $TIMELOCK does not administer its own roles: its operations cannot grant or revoke them"
    fi
    if [ "$2" = "$ZERO_ADDRESS" ] && [ "$1" != executor ]; then
      die "the zero address cannot act: a $1 role there does nothing (only executor has a meaning there: anyone can execute)"
    fi
    if [ "$PHASE" = schedule ]; then
      if [ "$ACTION" = grant-role ]; then
        ! holds "$1" "$2" || die "$2 holds the $1 role already: nothing to grant"
      else
        holds "$1" "$2" || die "$2 does not hold the $1 role: nothing to revoke"
      fi
    fi
    if [ "$ACTION" = grant-role ]; then
      [ "$2" != "$ZERO_ADDRESS" ] || WHAT="open: anyone can execute an operation of the timelock once it is ready"
      echo "grant-role: $2 becomes $WHAT" >&2
      [ "$1" != proposer ] || echo "note: a proposer cannot cancel; grant it canceller as well" >&2
    else
      if [ "$1" = executor ] && [ "$2" = "$ZERO_ADDRESS" ]; then
        echo "revoke-role: execution is no longer open to anyone; only the executors can execute" >&2
      else
        echo "revoke-role: $2 is no longer ${WHAT%% (*}" >&2
      fi
      echo "WARNING: if nobody else holds the $1 role, $LOSS. Grant it to the new holder and execute that first: the contract cannot list a role's holders, so the script cannot check it" >&2
    fi
    TARGET=$ROLE_AT DATA=$(cast calldata "${ACTION%-role}Role(bytes32,address)" "$ROLE" "$2") ;;
  *) usage "unknown action $ACTION" ;;
esac

if [ -n "${OFF_ADMIN:-}" ] && [ "$PHASE" = execute ] && [ "$(lc "$TARGET")" = "$(lc "$ESCROW")" ]; then
  die "TIMELOCK $TIMELOCK is not the escrow's admin: its call to the escrow would revert. Cancel this operation instead (cancel with the same TIMELOCK, action, arguments and SALT)"
fi
ID=$(cast call --rpc-url "$RPC" "$TIMELOCK" 'hashOperation(address,uint256,bytes,bytes32,bytes32)(bytes32)' \
  "$TARGET" 0 "$DATA" "$PREDECESSOR" "$SALT")
# the operation's state at the timelock (OpenZeppelin: 0 unset, 1 waiting, 2 ready, 3 done): a Safe transaction for the
# wrong phase would revert, so it is refused here, before anyone signs it
OP_STATE=$(cast call --rpc-url "$RPC" "$TIMELOCK" 'getOperationState(bytes32)(uint8)' "$ID")
OP_READY=$(cast call --rpc-url "$RPC" "$TIMELOCK" 'getTimestamp(bytes32)(uint256)' "$ID" | cut -d' ' -f1)
SAME="with the same action, arguments and SALT"
case $PHASE:$OP_STATE in
  schedule:0 | execute:2 | cancel:1 | cancel:2) ;;
  schedule:1 | schedule:2) die "operation $ID is scheduled already, executable from $(when "$OP_READY"): execute it ($SAME), or SALT=<new value> to schedule the same call again" ;;
  *:3) die "operation $ID has executed already: nothing to $PHASE (SALT=<new value> schedules the same call again)" ;;
  execute:0) die "operation $ID is not scheduled on the timelock $TIMELOCK: schedule it first ($SAME)$MOVED" ;;
  cancel:0) die "operation $ID is not scheduled on the timelock $TIMELOCK: nothing to cancel (is it the same action, arguments and SALT as the schedule?)$MOVED" ;;
  execute:1) die "operation $ID is not executable before $(when "$OP_READY") (the timelock's delay); execute it then" ;;
  *) die "operation $ID is in an unknown state $OP_STATE" ;;
esac
# the sender must hold the timelock's role for this phase, or the Safe transaction would revert
case $PHASE in schedule) NEED=proposer ;; execute) NEED=executor ;; cancel) NEED=canceller ;; esac
timelock_holds() { [ "$(cast call --rpc-url "$RPC" "$TIMELOCK" 'hasRole(bytes32,address)(bool)' "$(cast keccak "$(echo "$1" | tr 'a-z' 'A-Z')_ROLE")" "$2")" = true ]; }
timelock_holds "$NEED" "$SAFE" || { [ "$NEED" = executor ] && timelock_holds executor "$ZERO_ADDRESS"; } \
  || die "$SAFE does not hold the $NEED role of the timelock $TIMELOCK: its $PHASE would revert. SAFE=<the account that holds it> sends it (governance.sh -h, \"Who governs\")"
case $PHASE in
  schedule)
    MIN=$(cast call --rpc-url "$RPC" "$TIMELOCK" 'getMinDelay()(uint256)' | cut -d' ' -f1)
    DELAY=${DELAY:-$MIN}
    is_seconds "$DELAY" DELAY
    [ "$DELAY" -ge "$MIN" ] || die "DELAY $DELAY is below the timelock's minimum delay of $MIN s: the schedule would revert"
    [ "$DELAY" -le 2592000 ] || [ "${LONG_DELAY:-0}" = 1 ] \
      || die "DELAY $DELAY s is more than 30 days ($((DELAY / 86400)) days): the operation could not execute before then; LONG_DELAY=1 if that is intended"
    [ "$ACTION" != set-entitlement ] || check_freeze "$KEY" "$2" "$3" "$DELAY"
    TX=$(cast calldata 'schedule(address,uint256,bytes,bytes32,bytes32,uint256)' "$TARGET" 0 "$DATA" "$PREDECESSOR" "$SALT" "$DELAY") ;;
  execute)
    TX=$(cast calldata 'execute(address,uint256,bytes,bytes32,bytes32)' "$TARGET" 0 "$DATA" "$PREDECESSOR" "$SALT") ;;
  cancel)
    if [ "$ACTION" = set-entitlement ] && [ "$(escrow_call 'frozenUntil(bytes32)(uint64)' "$KEY")" != 0 ]; then
      echo "note: $KEY stays frozen until $(when "$(escrow_call 'frozenUntil(bytes32)(uint64)' "$KEY")") and its freeze stays used up: only an executed correction of the key resets it, so a later lowering needs a correction that keeps the current amount first" >&2
    fi
    TX=$(cast calldata 'cancel(bytes32)' "$ID") ;;
  *) usage "unknown phase $PHASE" ;;
esac

FREEZE_TX=
[ "$FREEZE_FIRST" = 0 ] || { need_guardian_for_lowering "$1"; FREEZE_TX=$(cast calldata 'freeze(bytes32)' "$KEY"); }
if [ -n "${SEND_KEY:-}" ]; then
  sender_is "$SAFE"
  [ -z "$FREEZE_TX" ] || cast send -q --rpc-url "$RPC" --private-key "$SEND_KEY" "$ESCROW" "$FREEZE_TX"
  cast send -q --rpc-url "$RPC" --private-key "$SEND_KEY" "$TIMELOCK" "$TX"
elif [ "${UNLOCKED:-0}" = 1 ]; then
  [ -z "$FREEZE_TX" ] || cast send -q --rpc-url "$RPC" --unlocked --from "$SAFE" "$ESCROW" "$FREEZE_TX"
  cast send -q --rpc-url "$RPC" --unlocked --from "$SAFE" "$TIMELOCK" "$TX"
else
  [ "$PHASE" != schedule ] || echo "operation $ID becomes executable $DELAY s ($((DELAY / 3600)) h) after the Safe's transaction is mined (if mined now: from $(when $(( $(cast block --rpc-url "$RPC" latest -f timestamp) + DELAY )))); then run execute $SAME" >&2
  if [ -n "$FREEZE_TX" ]; then
    jq -n --arg escrow "$ESCROW" --arg freeze "$FREEZE_TX" --arg to "$TIMELOCK" --arg data "$TX" --arg id "$ID" \
      --arg call "$DATA" --arg target "$TARGET" --arg safe "$SAFE" --argjson chainId "$CHAIN" --arg deadline "$DEADLINE" \
      '{note: "one Safe transaction of two calls, in this order (a batch, e.g. in the Safe app'"'"'s Transaction Builder): enter each call'"'"'s to, value and data; call and operationId are for information",
        chainId: $chainId, safe: $safe, calls: [{to: $escrow, value: "0", data: $freeze}, {to: $to, value: "0", data: $data}],
        operationId: $id, call: {target: $target, data: $call}} + (if $deadline == "" then {} else {deadline: $deadline} end)'
  else
    jq -n --arg to "$TIMELOCK" --arg data "$TX" --arg id "$ID" --arg call "$DATA" --arg target "$TARGET" --arg safe "$SAFE" \
      --argjson chainId "$CHAIN" --arg deadline "$DEADLINE" \
      '{note: "one Safe transaction from the Safe on this chain: enter to, value and data in the Safe app; call (what the timelock will call) and operationId are for information",
        chainId: $chainId, safe: $safe, to: $to, value: "0", data: $data, operationId: $id, call: {target: $target, data: $call}}
        + (if $deadline == "" then {} else {deadline: $deadline} end)'
  fi
  exit 0
fi
state() { [ "$(cast call --rpc-url "$RPC" "$TIMELOCK" "$1(bytes32)(bool)" "$ID")" = true ]; }
if state isOperationDone; then STATE=done; elif state isOperation; then STATE=pending; else STATE=none; fi
[ "$STATE" != pending ] || echo "operation $ID is executable from $(when "$(cast call --rpc-url "$RPC" "$TIMELOCK" 'getTimestamp(bytes32)(uint256)' "$ID" | cut -d' ' -f1)")" >&2
echo "$PHASE $ACTION: operation $ID ($STATE)"
