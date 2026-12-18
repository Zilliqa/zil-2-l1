#!/usr/bin/env bash
# Rehearses the Ethereum migration end to end on anvil, by default a fork of mainnet (FORK_URL), with the real list:
#   1. the list plus three test accounts (an EIP-712 signer, a direct claimer and the ZKP-app fixture's legacy account)
#      -> zil-snapshot merkle
#   2. deploy.sh (a test key acts as the Safe)
#   3. the first root through the timelock with a 48 h delay: executing early fails, then time is warped; a holder's
#      check: the published files are fetched over HTTP, and the root and the total recomputed from them offline
#      equal the escrow's root and the total it was set with
#   4. one claim per path: direct, EIP-712 in a relayer batch through Multicall3 (a duplicate in the same batch fails
#      without sinking it), ZK proof
#      and a correction raced by the ZK claim, which must revert and is then cancelled; after a correction up for
#      the legacy account the proof that was paid is refused, and only a new proof for another destination is paid (in 6)
#   5. corrections, named by key, 0x… or zil1… address: up after a claim, down for an unclaimed key of the real list
#      (frozen in the same transaction), and an entitlement for a key that is not in the list; governance.sh refuses a
#      correction that does not match the key's entitlement, a malformed account and a correction without the list, and
#      gives the Safe a lowering as one transaction of the freeze and the schedule; a frozen key cannot claim until its
#      correction down has waited for the delay, and a key whose freeze ran out refuses a lowering; the Safe pauses the
#      claims at once, and unpausing waits for the timelock's delay
#   6. the relayer (its default 1000 ZIL minimum) against the same chain: claims wait while the base fee is above
#      the gas ceiling, then while the escrow is paused, then while the relayer's balance does not pay for the batch,
#      and go out together once it is topped up (one Multicall3 batch where the chain has it); a second request of the same account is refused, and so is a key that is not in the list, a leaf below the minimum, an account that has claimed and a second
#      request of an account within 24 h (-32009); a proof that has been paid is refused (-32602), using up the legacy
#      account's allowance, so its new proof waits for that (here: a restarted relayer) and is paid to its destination
#   7. an upgrade to L1Escrow_v2: governance.sh refuses claim-for before it; upgrade.sh deploys the new
#      implementation after a dry run on a fork; governance.sh refuses to schedule an upgrade to a contract that is not
#      an implementation for this escrow; the upgrade waits for the timelock's delay, and the escrow's state reads the
#      same afterwards; then the Safe claims for two exchange accounts (claim-for, in two Safe transactions of one
#      account each), leaving out an account that has claimed and refusing a zil1… address
#   8. new governance: the timelock's proposer, executor and canceller roles and the guardian role move to a second
#      Safe, the timelock staying the escrow's admin; then a new timelock becomes the escrow's admin, accepting the
#      transfer through its own operation; governance.sh and upgrade.sh follow the escrow's admin, and refuse a
#      sender without the role
#   9. the two-step admin transfer to a key: the timelock names a new admin, who must accept
#  10. a gas report
#
#   rehearse.sh        runs the rehearsal, with the settings below as environment variables (it takes no arguments)
#   rehearse.sh -h     prints this help and does nothing else
#
# Environment:
#   LIST       the migration list [../snapshot/out/snapshot.csv]
#   FORK_URL   Ethereum mainnet RPC to fork (anvil fetches the state it touches on demand); unset: a fresh local chain
#   FORK_BLOCK block to fork at [latest]
#   PORT       anvil's port [8546]
set -euo pipefail

help() { sed -n "2,$(( $(grep -n '^set -euo pipefail' "$0" | cut -d: -f1) - 1 ))p" "$0" | sed -E 's/^# ?//'; }
case "${1:-}" in -h | --help | help) help; exit 0 ;; esac
[ $# = 0 ] || { echo "rehearse.sh takes no arguments: its settings are environment variables (rehearse.sh -h)" >&2; exit 2; }

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
SNAPSHOT=$ROOT/snapshot
LIST=${LIST:-$SNAPSHOT/out/snapshot.csv}
PORT=${PORT:-8546}
export RPC=http://127.0.0.1:$PORT
WORK=$(mktemp -d)
trap 'kill "${RELAYER_PID:-}" "${ANVIL_PID:-}" "${HTTP_PID:-}" 2>/dev/null || true; rm -rf "$WORK"' EXIT
fail() {
  echo "REHEARSAL FAILED: $*" >&2
  [ -f "$WORK/relayer.log" ] && { echo "-- relayer log:" >&2; sed 's/\x1b\[[0-9;]*m//g' "$WORK/relayer.log" | tail -20 >&2; }
  exit 1
}
step() { echo "== $*"; }
[ -f "$LIST" ] || fail "no list at $LIST (LIST=...)"

# anvil's default accounts
DEPLOYER_KEY=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
SAFE_KEY=0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d
SIGNER_KEY=0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a
DIRECT_KEY=0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6
RELAYER_KEY=0x47e179ec197488593b187f80a00eb0da91f1b9d0b13f8733639f19c30a34926a
RELAYED_KEY=0x8b3a350cf5c34c9194ca85829a2df0ec3153be0318b5e2d3348e872092edffba
SMALL_KEY=0x92db14e403b83dfe3df233f83dfa3a0d7096f21ca9b0d6d6b8d88b2b4ec1564e
RELAYED2_KEY=0x4bbbf85ce3377467afe5d46f804f221813b2bb87f24d81f60f1fcdbf7cbf4356
NEW_ADMIN_KEY=0x2a871d0798f97d79848a013d4936a73bf4cc922c825d33c1cf7073dff6d409c6
NEW_ADMIN=$(cast wallet address --private-key $NEW_ADMIN_KEY)
RELAYED2=$(cast wallet address --private-key $RELAYED2_KEY)
RELAYED=$(cast wallet address --private-key $RELAYED_KEY)
SMALL=$(cast wallet address --private-key $SMALL_KEY)
SAFE=$(cast wallet address --private-key $SAFE_KEY)
SIGNER=$(cast wallet address --private-key $SIGNER_KEY)
DIRECT=$(cast wallet address --private-key $DIRECT_KEY)
# the ZKP-app proofs of the contract tests: SOURCE's seed phrase holder sends to DESTINATION, domain 1 (Ethereum),
# and a second proof of the same account for DESTINATION2
SOURCE=0x6d71564D78b96419c5322B6bc4079d09f1b6cBdD
DESTINATION=0x38467F10a56226E8147bD5C8977CeFC61A027B07
DESTINATION2=0x73866fDd138728D9999183704B0Eb0306d9111c6
fixture() {   # <function of the contract tests> -> its proof as the ZKP app's calldata
  echo "$(cast sig 'claim(uint256[2],uint256[2][2],uint256[2],uint256[4])')$(awk "/function $1\\(\\)/,/^    }/" \
    "$ROOT/contracts/test/L1Escrow.t.sol" | grep -o 'hex"[0-9a-f]\{768\}"' | tr -d '"' | cut -c4-)"
}
ZK_CALLDATA=$(fixture _zkFixture) ZK_CALLDATA2=$(fixture _zkFixture2)
MULTICALL3=0xcA11bde05977b3631167028862bE2a173976CA11
# wei amounts as strings: they overflow bash's 64-bit arithmetic
A_SIGNER=1000000000000000000000 A_DIRECT=2000000000000000000000 A_SOURCE=3000000000000000000000
A_SOURCE_HALF=1500000000000000000000 RAISE=100000000000000000000 A_DIRECT_RAISED=2100000000000000000000
A_SOURCE_RAISE=1200000000000000000000   # above the relayer's minimum
# the relayer's default minimum is 1000 ZIL: two claims above it, one just below
A_RELAYED=1500000000000000000000 A_RELAYED2=1600000000000000000000 A_SMALL=999000000000000000000
# two accounts whose holders (exchanges) have the guardian claim for them in 7b: they need no key here
EXCHANGE1=$(cast to-check-sum-address 0x5e1a2c0b5e0a2e5b1a9c0d1e2f3a4b5c6d7e8f90)
EXCHANGE2=$(cast to-check-sum-address 0x00000000000000000000000000000000000e8c42)
A_EXCHANGE1=7000000000000000000000 A_EXCHANGE2=8000000000000000000000
# the claim app's zil1 test vector, in the list as 0x…: its corrections are scheduled with the zil1 address
VECTOR=0x680ffaeb3f8d74072d1a202d57ac8df8fada5fdf VECTOR_ZIL1=zil1dq8l46el346qwtg6yqk40tydlrad5h7lu9dq9z A_VECTOR=1234000000000000000000

step "1. rehearsal list and Merkle tree"
(cd "$SNAPSHOT" && cargo build --release --locked -q)
ZS=$SNAPSHOT/target/release/zil-snapshot
{ cat "$LIST"; printf '%s,%s\n' "$VECTOR" $A_VECTOR "$SIGNER" $A_SIGNER "$DIRECT" $A_DIRECT "$SOURCE" $A_SOURCE "$RELAYED" $A_RELAYED "$RELAYED2" $A_RELAYED2 "$SMALL" $A_SMALL \
  "$EXCHANGE1" $A_EXCHANGE1 "$EXCHANGE2" $A_EXCHANGE2; } \
  > "$WORK/list.csv"
"$ZS" merkle "$WORK/list.csv" "$WORK/merkle"
proof() { "$ZS" proof "$1" "$WORK/list.csv"; }

step "2. anvil${FORK_URL:+ (fork of mainnet${FORK_BLOCK:+ at $FORK_BLOCK})} and deployment"
# chain ID 1 on a fresh chain too: the escrow's ZK domain is the chain ID, and the fixture's proof is for mainnet
ANVIL_ARGS=(--port "$PORT" --silent --chain-id 1)
[ -n "${FORK_URL:-}" ] && ANVIL_ARGS+=(--fork-url "$FORK_URL" ${FORK_BLOCK:+--fork-block-number "$FORK_BLOCK"})
anvil "${ANVIL_ARGS[@]}" & ANVIL_PID=$!
for _ in $(seq 60); do cast chain-id --rpc-url "$RPC" >/dev/null 2>&1 && break; sleep 1; done
export DEPLOYMENT=$WORK/deployment.json
# the rehearsal's short windows (a 3 h freeze, a 1 h delay) leave less than governance.sh's default day of margin
export FREEZE_MARGIN=1800
RPC=$RPC DEPLOYER_KEY=$DEPLOYER_KEY SAFE=$SAFE TEST_SAFE=1 MIN_DELAY=3600 FREEZE_WINDOW=10800 DEPLOYMENT=$DEPLOYMENT CONFIRM=1 \
  "$HERE/deploy.sh" >/dev/null
ESCROW=$(jq -r .escrow "$DEPLOYMENT") TOKEN=$(jq -r .token "$DEPLOYMENT")
echo "escrow $ESCROW, token $TOKEN, timelock $(jq -r .timelock "$DEPLOYMENT")"

step "2b. the operator's checks: help, and deploy.sh's refusals before anything is sent"
for s in deploy verify upgrade governance rehearse; do
  out=$(env -i PATH="$PATH" HOME="$HOME" "$HERE/$s.sh" -h 2>&1) || fail "$s.sh -h failed: $out"
  echo "$out" | grep -q "$s.sh" || fail "$s.sh -h printed no help: $out"
done
# from an empty directory, without DEPLOYMENT, OUT or CONFIRM: each run must stop for its own reason, with nothing sent
mkdir -p "$WORK/plain"
NONCE_BEFORE=$(cast nonce --rpc-url "$RPC" "$(cast wallet address --private-key $DEPLOYER_KEY)")
deploy_refused() {   # <deploy.sh's reason> [VAR=value...]
  local reason=$1 out; shift
  out=$(cd "$WORK/plain" && env -u DEPLOYMENT -u OUT -u CONFIRM RPC="$RPC" DEPLOYER_KEY=$DEPLOYER_KEY SAFE="$SAFE" TEST_SAFE=1 \
    MIN_DELAY=3600 FREEZE_WINDOW=10800 "$@" "$HERE/deploy.sh" </dev/null 2>&1) && fail "deploy.sh deployed: $*"
  echo "$out" | grep -q "$reason" || fail "deploy.sh $* stopped for another reason than '$reason': $out"
}
deploy_refused "no confirmation"
deploy_refused "wrong checksum" SAFE="$(cast to-check-sum-address "$SAFE" | sed 's/\([a-f]\)/\U\1/')"
deploy_refused "DEPLOYER_KEY is a private key" DEPLOYER_KEY=0x12
deploy_refused "is a number of seconds" CLAIM_WINDOW=abc
deploy_refused "plus FREEZE_MARGIN" FREEZE_WINDOW=4000
deploy_refused "6-day claim lifetime" CLAIM_WINDOW=60
OUT_ARG=$(cd "$WORK/plain" && "$HERE/deploy.sh" extra 2>&1) && fail "deploy.sh took an argument"
echo "$OUT_ARG" | grep -q "takes no arguments" || fail "deploy.sh with an argument stopped for another reason: $OUT_ARG"
[ "$(cast nonce --rpc-url "$RPC" "$(cast wallet address --private-key $DEPLOYER_KEY)")" = "$NONCE_BEFORE" ] || fail "a refused deploy.sh sent a transaction"
[ -z "$(ls -A "$WORK/plain")" ] || fail "a refused deploy.sh left files behind: $(ls -A "$WORK/plain")"
echo "every script prints its help; deploy.sh without DEPLOYMENT stops for its own reasons (no confirmation, a mistyped Safe, bad settings, windows), sending and writing nothing"

GAS=()
send() {   # <label> <key> <to> <calldata> -> records gas; fails on revert
  local r; r=$(cast send --json --rpc-url "$RPC" --private-key "$2" "$3" "$4") || fail "$1 reverted"
  [ "$(echo "$r" | jq -r .status)" = 0x1 ] || fail "$1 reverted"
  GAS+=("$1|$(cast to-dec "$(echo "$r" | jq -r .gasUsed)")")
}
# LIST: the published files, in which governance.sh looks up a key that is corrected without a leaf
gov() { LIST=$WORK/merkle SEND_KEY=$SAFE_KEY "$HERE/governance.sh" "$@" >/dev/null; }
warp() { cast rpc --rpc-url "$RPC" evm_increaseTime "$1" >/dev/null; cast rpc --rpc-url "$RPC" evm_mine >/dev/null; }
call() { cast call --rpc-url "$RPC" "$@" | cut -d' ' -f1; }
balance() { call "$TOKEN" 'balanceOf(address)(uint256)' "$1"; }

step "3. first root: scheduled with a 48 h delay"
DELAY=172800 gov schedule set-root "$WORK/merkle/root.json"
# for the Safe (no SEND_KEY), a transaction that would revert is refused before anyone signs it, with the reason
safe_tx() { LIST=$WORK/merkle "$HERE/governance.sh" "$@" 2>&1; }
expect_refusal() {   # <reason> <governance.sh args>
  local reason=$1 out; shift
  out=$(safe_tx "$@") && fail "governance.sh printed a Safe transaction that would revert: $*"
  echo "$out" | grep -q "$reason" || fail "governance.sh $* was refused for another reason: $out"
}
expect_refusal "not executable before" execute set-root "$WORK/merkle/root.json"
expect_refusal "scheduled already" schedule set-root "$WORK/merkle/root.json"
expect_refusal "not scheduled" execute update-delay 1800
expect_refusal "unpause would revert" execute unpause
expect_refusal "not a timelock action" schedule pause
expect_refusal "set-root takes one argument" schedule set-root
gov execute set-root "$WORK/merkle/root.json" 2>/dev/null && fail "the root executed before its delay"
warp 172800
EXEC=$(cast calldata 'execute(address,uint256,bytes,bytes32,bytes32)' "$ESCROW" 0 \
  "$(cast calldata 'setRoot(bytes32,uint256)' "$(jq -r .root "$WORK/merkle/root.json")" "$(jq -r .total "$WORK/merkle/root.json")")" \
  0x0000000000000000000000000000000000000000000000000000000000000000 0x0000000000000000000000000000000000000000000000000000000000000000)
send "setRoot (via timelock)" $SAFE_KEY "$(jq -r .timelock "$DEPLOYMENT")" "$EXEC"
[ "$(call "$ESCROW" 'root()(bytes32)')" = "$(jq -r .root "$WORK/merkle/root.json")" ] || fail root
[ "$(call "$ESCROW" 'outstanding()(uint256)')" = "$(jq -r .total "$WORK/merkle/root.json")" ] || fail outstanding
expect_refusal "executed already" execute set-root "$WORK/merkle/root.json"
DELAY=60 expect_refusal "below the timelock's minimum delay" schedule unpause
DELAY=1x expect_refusal "DELAY is a number of seconds" schedule unpause
expect_refusal "would revert (ExceedsCap)" schedule sweep "$SAFE" 1e30
expect_refusal "zero address reverts" schedule sweep 0x0000000000000000000000000000000000000000 1
expect_refusal "is an amount in wei" schedule set-entitlement "$DIRECT" 2000ZIL 1
expect_refusal "is an address" schedule transfer-admin 0x1234
expect_refusal "nothing to cancel" cancel unpause
expect_refusal "needs an action" schedule
DELAY=2592001 expect_refusal "more than 30 days" schedule unpause
LONG_DELAY=1 DELAY=2592001 safe_tx schedule unpause >/dev/null || fail "a long DELAY was refused with LONG_DELAY=1"
expect_refusal "not a recipient" schedule sweep "$ESCROW" 1
expect_refusal "not a recipient" schedule sweep "$(jq -r .timelock "$DEPLOYMENT")" 1
jq '.chainId = 5' "$DEPLOYMENT" > "$WORK/other-chain.json"
DEPLOYMENT=$WORK/other-chain.json expect_refusal "a deployment on chain 5" schedule unpause
# a fresh address: anvil's test keys carry EIP-7702 delegations on mainnet, so on a fork they have code
jq --arg e "$(cast wallet address --private-key "0x$(openssl rand -hex 32)")" '.escrow = $e' "$DEPLOYMENT" > "$WORK/no-escrow.json"
DEPLOYMENT=$WORK/no-escrow.json expect_refusal "no escrow at" schedule unpause
# a mistyped (wrong-checksum) address, a sweep to the token, a delay that would lock governance, a malformed SALT
expect_refusal "wrong checksum" schedule transfer-admin "$(cast to-check-sum-address "$SIGNER" | sed 's/\([a-f]\)/\U\1/')"
expect_refusal "not a recipient" schedule sweep "$TOKEN" 1
expect_refusal "more than 30 days" schedule update-delay 99999999999
expect_refusal "freeze window" schedule update-delay 10800
SALT=0x1 expect_refusal "SALT is 32 bytes" schedule unpause
expect_refusal "wrong checksum" schedule set-entitlement "$(cast to-check-sum-address "$DIRECT" | sed 's/\([a-f]\)/\U\1/')" 0 1
SALT=0x$(printf '%064x' 9) expect_refusal "root is set already" schedule set-root "$WORK/merkle/root.json"
# the Safe's transaction names its chain and Safe, and what to enter in the Safe app
OUT=$(LIST=$WORK/merkle "$HERE/governance.sh" schedule unpause 2>/dev/null)
[ "$(echo "$OUT" | jq -r '.chainId, .safe | tostring' | tr 'A-F' 'a-f' | paste -sd' ')" = "1 $(echo "$SAFE" | tr 'A-F' 'a-f')" ] \
  || fail "the Safe transaction does not name its chain and Safe: $OUT"
REFUSAL=$(SEND_KEY=$SIGNER_KEY "$HERE/governance.sh" schedule unpause 2>&1) && fail "a transaction was sent from a key that is not the Safe's"
echo "$REFUSAL" | grep -q "must come from" || fail "a key that is not the Safe's was refused for another reason: $REFUSAL"
echo "for the Safe, governance.sh refuses a phase that would revert, a guardian call as an operation and a missing argument, and names the chain and the Safe"

step "3b. a holder's check: fetch the published files, recompute the root and the total offline, compare them with the escrow's"
HTTP_PORT=$((PORT + 2))
python3 -m http.server -b 127.0.0.1 -d "$WORK/merkle" $HTTP_PORT >/dev/null 2>&1 & HTTP_PID=$!
for _ in $(seq 30); do curl -sf "http://127.0.0.1:$HTTP_PORT/top.txt" >/dev/null && break; sleep 0.2; done
"$ZS" fetch "http://127.0.0.1:$HTTP_PORT" "$WORK/fetched" 2>/dev/null
kill $HTTP_PID; HTTP_PID=
"$ZS" verify "$WORK/fetched" --escrow "$ESCROW" --eth-rpc "$RPC" | jq -e '.rootMatches and .totalMatches and .topMatches and .rootJsonMatches' >/dev/null \
  || fail "the root or the total recomputed from the fetched files differs"
[ "$("$ZS" proof "$DIRECT" "$WORK/fetched" | jq -c .proof)" = "$(proof "$DIRECT" | jq -c .proof)" ] \
  || fail "the proof from the fetched files differs from the list's"
echo "the root and the total recomputed offline from the fetched files equal the escrow's"

step "4a. direct claim"
send "claim: direct" $DIRECT_KEY "$ESCROW" "$(proof "$DIRECT" | jq -r .directClaimCalldata)"
[ "$(balance "$DIRECT")" = $A_DIRECT ] || fail "direct claimer paid $(balance "$DIRECT")"

step "4b. EIP-712 claim in a relayer batch (Multicall3, allowFailure)"
# what the claim page does: sign Claim(account, deadline) for the escrow's EIP-712 domain, add the leaf and its proof
claim712() {   # <key> <amount> [<deadline>] [<proof>] -> calldata
  local account; account=$(cast wallet address --private-key "$1")
  local deadline=${3:-$(( $(cast block --rpc-url "$RPC" latest -f timestamp) + 6 * 86400 ))}
  jq -n --argjson chain "$(cast chain-id --rpc-url "$RPC")" --arg escrow "$ESCROW" --arg account "$account" --argjson deadline "$deadline" '{
    types: {EIP712Domain: [{name: "name", type: "string"}, {name: "version", type: "string"}, {name: "chainId", type: "uint256"},
                           {name: "verifyingContract", type: "address"}],
            Claim: [{name: "account", type: "address"}, {name: "deadline", type: "uint64"}]},
    primaryType: "Claim", domain: {name: "L1Escrow", version: "1", chainId: $chain, verifyingContract: $escrow},
    message: {account: $account, deadline: $deadline}}' > "$WORK/typed.json"
  cast calldata 'claim(address,uint64,bytes,uint256,bytes32[])' "$account" "$deadline" \
    "$(cast wallet sign --private-key "$1" --data --from-file "$WORK/typed.json")" "$2" "${4:-$(proof "$account" | jq -c .proof | tr -d '"')}"
}
CLAIM712=$(claim712 $SIGNER_KEY $A_SIGNER)
if [ "$(cast code --rpc-url "$RPC" $MULTICALL3)" != 0x ]; then
  send "relayer batch: 1 claim + 1 failing duplicate" $RELAYER_KEY $MULTICALL3 \
    "$(cast calldata 'aggregate3((address,bool,bytes)[])' "[($ESCROW,true,$CLAIM712),($ESCROW,true,$CLAIM712)]")"
else
  echo "(no Multicall3 on this chain: the claim is sent alone)"
  send "claim: EIP-712" $RELAYER_KEY "$ESCROW" "$CLAIM712"
fi
[ "$(balance "$SIGNER")" = $A_SIGNER ] || fail "signer paid $(balance "$SIGNER")"
[ "$(balance "$(cast wallet address --private-key $RELAYER_KEY)")" = 0 ] || fail "the relayer was paid"

step "4c. a correction scheduled now, before the ZK claim below lands: executing it must revert"
SOURCE_KEY=$(cast keccak "$SOURCE")
SOURCE_PROOF=$(proof "$SOURCE" | jq -c .proof)
# NO_FREEZE=1: a lowering left unfrozen on purpose, so that the claim below can outrun it
SALT=0x$(printf '%064x' 1) NO_FREEZE=1 gov schedule set-entitlement "$SOURCE_KEY" $A_SOURCE $A_SOURCE_HALF

step "4d. ZK claim (the ZKP app's proof, domain 1), its calldata from zil-snapshot proof --zkp-calldata"
# one argument per line; cast annotates large numbers ("123 [1.2e2]"), which calldata does not take
mapfile -t ZK < <(cast calldata-decode 'claim(uint256[2],uint256[2][2],uint256[2],uint256[4])' "$ZK_CALLDATA" \
  | sed -E 's/ \[[0-9.e]+\]//g; s/ //g')
CAST_ZK=$(cast calldata 'claim(uint256[2],uint256[2][2],uint256[2],uint256[4],uint256,bytes32[])' "${ZK[@]}" $A_SOURCE \
  "$(echo "$SOURCE_PROOF" | tr -d '"')")
# what a legacy holder runs: the ZK claim from the ZKP app's calldata and the fetched files, checked against the escrow
TOOL_ZK=$("$ZS" proof "$SOURCE" "$WORK/fetched" --zkp-calldata "$ZK_CALLDATA" --escrow "$ESCROW" --eth-rpc "$RPC" \
  | jq -er 'select(.rootMatches and .zkDomainMatches and .proofPaid == false) | .zkClaimCalldata') || fail "zil-snapshot proof --zkp-calldata"
[ "$TOOL_ZK" = "$CAST_ZK" ] || fail "zil-snapshot's ZK claim differs from cast's"
"$ZS" proof "$DIRECT" "$WORK/fetched" --zkp-calldata "$ZK_CALLDATA" >/dev/null 2>&1 && fail "another account's ZKP calldata was accepted"
send "claim: ZK proof" $RELAYER_KEY "$ESCROW" "$TOOL_ZK"
[ "$(balance "$DESTINATION")" = $A_SOURCE ] || fail "ZK destination paid $(balance "$DESTINATION")"

warp 3600
RACED=$(SALT=0x$(printf '%064x' 1) LIST=$WORK/merkle "$HERE/governance.sh" execute set-entitlement "$SOURCE_KEY" $A_SOURCE $A_SOURCE_HALF 2>/dev/null | jq -r .data)
OUTCOME=$(cast call --rpc-url "$RPC" --from "$SAFE" "$(jq -r .timelock "$DEPLOYMENT")" "$RACED" 2>&1) \
  && fail "the correction would execute after the claim it raced"
echo "$OUTCOME" | grep -q "$(cast sig 'BalanceChanged(uint256)')" || fail "the raced correction reverted for another reason: $OUTCOME"
SALT=0x$(printf '%064x' 1) LIST=$WORK/merkle SEND_KEY=$SAFE_KEY "$HERE/governance.sh" cancel set-entitlement "$SOURCE_KEY" \
  $A_SOURCE $A_SOURCE_HALF 2>/dev/null | grep -q '(none)$' || fail "the stale correction was not cancelled"
echo "the raced correction reverts with BalanceChanged(0) and is cancelled"

step "4e. a correction up for the legacy account: the proof that was paid is refused"
SALT=0x$(printf '%064x' 4) gov schedule set-entitlement "$SOURCE" 0 $A_SOURCE_RAISE
warp 3600
SALT=0x$(printf '%064x' 4) gov execute set-entitlement "$SOURCE" 0 $A_SOURCE_RAISE
[ "$(call "$ESCROW" 'proofPaid(uint256[4])(bool)' "${ZK[3]}")" = true ] || fail "the paid proof is not recorded"
# the holder's tool says so instead of printing a claim that would revert
PAID=$("$ZS" proof "$SOURCE" "$WORK/fetched" --zkp-calldata "$ZK_CALLDATA" --escrow "$ESCROW" --eth-rpc "$RPC" 2>&1) \
  && fail "zil-snapshot proof --zkp-calldata accepted the paid proof"
echo "$PAID" | grep -q 'paid this proof already' || fail "zil-snapshot proof refused the paid proof for another reason: $PAID"
# anyone can send the paid proof again, with the leaf or, now that the key has an override, without it
for RESENT in "$TOOL_ZK" "$(cast calldata 'claim(uint256[2],uint256[2][2],uint256[2],uint256[4],uint256,bytes32[])' "${ZK[@]}" 0 '[]')"; do
  OUTCOME=$(cast call --rpc-url "$RPC" --from "$SAFE" "$ESCROW" "$RESENT" 2>&1) && fail "the paid proof would be paid again"
  echo "$OUTCOME" | grep -q "$(cast sig 'ProofAlreadyPaid()')" || fail "the paid proof was refused for another reason: $OUTCOME"
done
# the holder's new proof, for another destination: its claim from the ZKP app's calldata, paid by the relayer in 6
TOOL_ZK2=$("$ZS" proof "$SOURCE" "$WORK/fetched" --zkp-calldata "$ZK_CALLDATA2" --escrow "$ESCROW" --eth-rpc "$RPC" \
  | jq -er 'select(.rootMatches and .zkDomainMatches and .proofPaid == false) | .zkClaimCalldata') || fail "zil-snapshot proof --zkp-calldata, second proof"
cast call --rpc-url "$RPC" --from "$SAFE" "$ESCROW" "$TOOL_ZK2" >/dev/null || fail "the new proof would not be paid"
echo "the correction is owed; the paid proof reverts with ProofAlreadyPaid, the new proof would be paid"

step "5a. correction up after a claim, claimed without a proof"
DIRECT_KEYHASH=$(cast keccak "$DIRECT")
gov schedule set-entitlement "$DIRECT" 0 $RAISE
warp 3600
gov execute set-entitlement "$DIRECT" 0 $RAISE
send "claim: direct, override (no proof)" $DIRECT_KEY "$ESCROW" "$(cast calldata 'claim(uint256,bytes32[])' 0 '[]')"
[ "$(balance "$DIRECT")" = $A_DIRECT_RAISED ] || fail "raise not paid"

step "5b. correction down for an unclaimed key of the real list: frozen in the same transaction"
ROW=$(sed -n "$(( $(wc -l < "$LIST") / 2 ))p" "$LIST")
KEY=$(echo "$ROW" | cut -d, -f1) AMOUNT=$(echo "$ROW" | cut -d, -f2)
case ${#KEY} in 42) KEY=$(cast keccak "$KEY") ;; esac
P=$(proof "$KEY" | jq -c .proof)
BEFORE=$(call "$ESCROW" 'outstanding()(uint256)')
SALT=0x$(printf '%064x' 2) gov schedule set-entitlement "$KEY" "$AMOUNT" 1
[ "$(call "$ESCROW" 'frozenUntil(bytes32)(uint64)' "$KEY")" -gt "$(cast block --rpc-url "$RPC" latest -f timestamp)" ] \
  || fail "the lowering's key was not frozen"
warp 3600
SALT=0x$(printf '%064x' 2) gov execute set-entitlement "$KEY" "$AMOUNT" 1
[ "$(call "$ESCROW" 'claimable(bytes32,uint256,bytes32[])(uint256)' "$KEY" "$AMOUNT" "$(echo "$P" | tr -d '"')")" = 1 ] || fail "lowered amount"
python3 -c "import sys; b,a,n=map(int,sys.argv[1:]); sys.exit(0 if b-a==n-1 else 1)" "$BEFORE" "$(call "$ESCROW" 'outstanding()(uint256)')" "$AMOUNT" \
  || fail "outstanding after the reduction"

step "5c. an entitlement for a key that is not in the list; corrections that do not match a key's entitlement are refused"
ADDED_KEY=0x$(openssl rand -hex 32)
ADDED=$(cast wallet address --private-key "$ADDED_KEY")
ADDED_KEYHASH=$(cast keccak "$ADDED")
gov schedule set-entitlement "$ADDED_KEYHASH" 0 $RAISE
warp 3600
gov execute set-entitlement "$ADDED_KEYHASH" 0 $RAISE
cast rpc --rpc-url "$RPC" anvil_setBalance "$ADDED" 0xde0b6b3a7640000 >/dev/null   # 1 ETH for its claim's gas
cast send -q --rpc-url "$RPC" --private-key "$ADDED_KEY" "$ESCROW" 'claim(uint256,bytes32[])' 0 '[]' >/dev/null \
  || fail "the added key's claim reverted"
[ "$(balance "$ADDED")" = $RAISE ] || fail "the added key was not paid"
refused() {   # <governance.sh's reason> <set-entitlement args>: scheduling the correction must fail for that reason
  local reason=$1 out; shift
  out=$(gov schedule set-entitlement "$@" 2>&1) && fail "a correction was scheduled that must be refused: $reason"
  echo "$out" | grep -q "$reason" || fail "a correction was refused, but not because '$reason': $out"
}
# RELAYED2 is in the list and has not claimed: with 0 as <expected> the correction would execute once RELAYED2 has
# claimed, on top of the claim
RELAYED2_KEYHASH=$(cast keccak "$RELAYED2")
refused "the unclaimed amount of $RELAYED2_KEYHASH is $A_RELAYED2 now" "$RELAYED2" 0 $RAISE
refused "<account> is a key" 0x1234 0 $RAISE
refused "<account> is a key" zil1dq8l46el346qwtg6yqk40tydlrad5h7lu9dq9q 0 $RAISE   # bad checksum
# the key's leaf comes from the list: without it, nothing is scheduled
REFUSAL=$(env -u LIST SEND_KEY=$SAFE_KEY "$HERE/governance.sh" schedule set-entitlement "$RELAYED2" $A_RELAYED2 $RAISE 2>&1) \
  && fail "a correction was scheduled without the list"
echo "$REFUSAL" | grep -q "LIST is needed" || fail "a correction without the list was refused for another reason: $REFUSAL"
# for the Safe, a lowering of an unfrozen key is one transaction of two calls: the freeze, then the schedule
BATCH=$(LIST=$WORK/merkle "$HERE/governance.sh" schedule set-entitlement "$RELAYED2" $A_RELAYED2 $RAISE 2>/dev/null)
[ "$(echo "$BATCH" | jq -r '.calls | length')" = 2 ] \
  && [ "$(echo "$BATCH" | jq -r '.calls[0].data')" = "$(cast calldata 'freeze(bytes32)' "$RELAYED2_KEYHASH")" ] \
  && [ "$(echo "$BATCH" | jq -r '.calls[1].to' | tr 'A-F' 'a-f')" = "$(jq -r .timelock "$DEPLOYMENT" | tr 'A-F' 'a-f')" ] \
  || fail "a lowering for the Safe is not the freeze and the schedule in one transaction: $BATCH"
echo "the added key is paid; a correction with the wrong expected amount, a malformed account or no list is refused; a lowering for the Safe is a freeze and a schedule in one transaction"

step "5d. a frozen key cannot claim before its correction down has waited for the delay; a used-up freeze refuses a lowering"
# SMALL is in the list and has not claimed; without the freeze it could claim its leaf during the correction's delay
SMALL_KEYHASH=$(cast keccak "$SMALL") SMALL_PROOF=$(proof "$SMALL" | jq -c .proof) A_SMALL_LOWERED=1000000000000000000
SMALL_CLAIM=$(proof "$SMALL" | jq -r .directClaimCalldata)
# the lowering freezes the key in the same transaction as its schedule
SALT=0x$(printf '%064x' 3) gov schedule set-entitlement "$SMALL" $A_SMALL $A_SMALL_LOWERED
[ "$(call "$ESCROW" 'frozenUntil(bytes32)(uint64)' "$SMALL_KEYHASH")" -ge $(( $(cast block --rpc-url "$RPC" latest -f timestamp) + 10800 - 5 )) ] \
  || fail "the key is not frozen for the freeze window"
FROZEN=$(cast call --rpc-url "$RPC" --from "$SMALL" "$ESCROW" "$SMALL_CLAIM" 2>&1) && fail "a frozen key's claim would go through"
echo "$FROZEN" | grep -q "$(cast sig 'KeyFrozen(uint64)')" || fail "the frozen key's claim reverted for another reason: $FROZEN"
gov freeze "$SMALL_KEYHASH" 2>/dev/null && fail "the key was frozen a second time"
warp 3600
SALT=0x$(printf '%064x' 3) gov execute set-entitlement "$SMALL" $A_SMALL $A_SMALL_LOWERED
[ "$(call "$ESCROW" 'frozenUntil(bytes32)(uint64)' "$SMALL_KEYHASH")" = 0 ] || fail "the correction did not end the freeze"
cast send -q --rpc-url "$RPC" --private-key $SMALL_KEY "$ESCROW" 'claim(uint256,bytes32[])' 0 '[]' >/dev/null \
  || fail "the corrected key's claim reverted"
[ "$(balance "$SMALL")" = $A_SMALL_LOWERED ] || fail "the frozen key was paid $(balance "$SMALL"), not the corrected amount"
echo "the frozen key cannot claim its leaf; after the delay its correction executes, ends the freeze, and it is paid the lowered amount"
# a lowering frozen in the same transaction must execute before its freeze ends: a DELAY of the freeze window or more
# is refused
DELAY=9001 expect_refusal "less than FREEZE_MARGIN" schedule set-entitlement "$RELAYED2" $A_RELAYED2 1
# VECTOR, by its zil1 address: frozen by itself, its freeze runs out without a correction, so a lowering is refused
gov freeze "$VECTOR_ZIL1"
warp 10801
REFUSAL=$(SEND_KEY=$SAFE_KEY LIST=$WORK/merkle "$HERE/governance.sh" schedule set-entitlement "$VECTOR_ZIL1" $A_VECTOR 1 2>&1) \
  && fail "a lowering was scheduled although the key's freeze is used up"
echo "$REFUSAL" | grep -q "freeze is used up" || fail "the lowering was refused for another reason: $REFUSAL"
echo "a key whose freeze ran out without a correction: its lowering is refused (a correction must come first)"
# a key of the real list that no later step uses, frozen by itself: a lowering with enough of the freeze left is
# scheduled alone, with its deadline; once the freeze ends before the delay plus the margin, the lowering is refused
ROW3=$(sed -n "$(( $(wc -l < "$LIST") / 3 ))p" "$LIST")
KEY3=$(echo "$ROW3" | cut -d, -f1) AMOUNT3=$(echo "$ROW3" | cut -d, -f2)
case ${#KEY3} in 42) KEY3=$(cast keccak "$KEY3") ;; esac
[ "$KEY3" != "$KEY" ] || fail "the rehearsal list is too short for two distinct keys of the real list"
gov freeze "$KEY3"
ALONE=$(LIST=$WORK/merkle "$HERE/governance.sh" schedule set-entitlement "$KEY3" "$AMOUNT3" 1 2>/dev/null) \
  || fail "a lowering of a key frozen long enough was refused"
echo "$ALONE" | jq -e '(has("calls") | not) and (.deadline | test("mine this Safe transaction before"))' >/dev/null \
  || fail "a lowering of a key frozen long enough is not the schedule alone with its deadline: $ALONE"
warp 6000   # the freeze (3 h) now ends sooner than the delay (1 h) plus the margin (30 min)
expect_refusal "freeze is used up" schedule set-entitlement "$KEY3" "$AMOUNT3" 1
echo "a key frozen long enough: its lowering is the schedule alone, with its deadline; when the freeze ends too soon, it is refused"

step "5e. the Safe pauses the claims at once (guardian); they resume only through the timelock, in 6"
gov pause
expect_refusal "paused already" pause
[ "$(call "$ESCROW" 'paused()(bool)')" = true ] || fail "not paused"
cast send -q --rpc-url "$RPC" --private-key $RELAYED2_KEY "$ESCROW" "$(proof "$RELAYED2" | jq -r .directClaimCalldata)" 2>/dev/null \
  && fail "a claim went through while paused"
gov schedule unpause
gov execute unpause 2>/dev/null && fail "unpaused before the delay"
warp 3600   # executable now; executed in 6, while the relayer's claims wait

step "6. relayer: pause and gas ceiling, local Merkle check, one request a day per account"
(cd "$ROOT/relayer" && cargo build --locked -q)
# rust-rapidsnark links librapidsnark.so dynamically; the build leaves it under target/
RAPIDSNARK=$(find "$ROOT/relayer/target/debug/build" -name librapidsnark.so | head -1)
export LD_LIBRARY_PATH=$(dirname "$RAPIDSNARK")${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
RELAYER_PORT=$((PORT + 1)) CEILING=10000000000   # 10 gwei
base_fee() { cast rpc --rpc-url "$RPC" anvil_setNextBlockBaseFeePerGas "$1" >/dev/null; cast rpc --rpc-url "$RPC" evm_mine >/dev/null; }
base_fee 50000000000   # 50 gwei: above the ceiling
# a batch waits up to 12 hours after its first claim to fill: <batch size> is the number of claims each test sends
start_relayer() {   # <batch size>
  JSONRPC=$RPC PRIVATE_KEY=$RELAYER_KEY ESCROW_ADDRESS=$ESCROW MAX_FEE_PER_GAS=$CEILING \
    MAX_PRIORITY_FEE_PER_GAS=1000000000 GAS_POLL_SECS=1 LISTEN=127.0.0.1:$RELAYER_PORT BATCH_SIZE=$1 \
    RUST_LOG=info "$ROOT/relayer/target/debug/relayer" >> "$WORK/relayer.log" 2>&1 & RELAYER_PID=$!
  for _ in $(seq 30); do curl -sf "http://127.0.0.1:$RELAYER_PORT/health" >/dev/null 2>&1 && break; sleep 1; done
  curl -sf "http://127.0.0.1:$RELAYER_PORT/health" >/dev/null 2>&1 || fail "the relayer did not start"
}
relayer_log() { sed 's/\x1b\[[0-9;]*m//g' "$WORK/relayer.log"; }   # without the colours
start_relayer 2   # the two relayed claims below
submit() {   # <account> <calldata> [<destination of a ZK claim>] -> the relayer's JSON-RPC answer
  curl -s "http://127.0.0.1:$RELAYER_PORT/rpc" -H 'content-type: application/json' -d "$(jq -nc --arg a "$1" --arg d "$2" \
    --arg t "${3:-$1}" '{jsonrpc: "2.0", id: 1, method: "zil_sendTransaction", params: [{from: $a, to: $t, data: $d}]}')"
}
rpc_call() {   # <method> -> the relayer's JSON-RPC answer to a call without parameters
  curl -s "http://127.0.0.1:$RELAYER_PORT/rpc" -H 'content-type: application/json' \
    -d "$(jq -nc --arg m "$1" '{jsonrpc: "2.0", id: 1, method: $m, params: []}')"
}
# the app's relayer check: eth_chainId must be the chain's (anvil runs with --chain-id 1)
rpc_call eth_chainId | jq -e '.result == "0x1"' >/dev/null || fail "the relayer's eth_chainId is not 0x1: $(rpc_call eth_chainId)"
rpc_call web3_clientVersion | jq -e '.result | startswith("Zilliqa/")' >/dev/null \
  || fail "the relayer's web3_clientVersion is not Zilliqa/<version>: $(rpc_call web3_clientVersion)"
# the chain's clock runs ahead of the wall clock by the warps above; the relayer checks deadlines against the wall
# clock, the escrow against the chain's: an hour after the chain's time satisfies both
SOON=$(( $(cast block --rpc-url "$RPC" latest -f timestamp) + 3600 ))
RELAYED_CLAIM=$(claim712 $RELAYED_KEY $A_RELAYED $SOON)
R=$(submit "$RELAYED" "$RELAYED_CLAIM"); echo "$R" | jq -e .result >/dev/null || fail "the relayer refused a valid claim: $R"
submit "$RELAYED" "$RELAYED_CLAIM" | jq -e '.error.code == -32009' >/dev/null || fail "a second request within 24 h was accepted"
R=$(submit "$RELAYED2" "$(claim712 $RELAYED2_KEY $A_RELAYED2 $SOON)"); echo "$R" | jq -e .result >/dev/null || fail "second claim refused: $R"
submit "$SMALL" "$(claim712 $SMALL_KEY $A_SMALL $SOON)" | jq -e '.error.code == -32602 and (.error.message | test("below the relayer.s minimum"))' >/dev/null \
  || fail "an entitlement below the minimum was accepted"
# a key that is not in the list, here with another account's proof: refused locally, before any RPC call
FRESH_KEY=0x$(openssl rand -hex 32)
FRESH=$(cast wallet address --private-key "$FRESH_KEY")
submit "$FRESH" "$(claim712 "$FRESH_KEY" $A_RELAYED2 $SOON "$(proof "$RELAYED2" | jq -c .proof | tr -d '"')")" \
  | jq -e '.error.code == -32602 and (.error.message | test("not in the migration list"))' >/dev/null || fail "a key that is not in the list was accepted"
# a listed account that has claimed (4b): passes the local check, refused by the on-chain one
submit "$SIGNER" "$(claim712 $SIGNER_KEY $A_SIGNER $SOON)" | jq -e '.error.code == -32602 and (.error.message | test("nothing to claim"))' >/dev/null \
  || fail "an account that has claimed was accepted"
sleep 4
[ "$(balance "$RELAYED")$(balance "$RELAYED2")" = 00 ] || fail "a claim went out while the base fee was above the ceiling"
relayer_log | grep -q "above the gas ceiling" || fail "the relayer did not report the wait"
echo "both claims wait while the base fee (50 gwei) is above the ceiling (10 gwei)"
base_fee 1000000000   # 1 gwei
sleep 4
[ "$(balance "$RELAYED")$(balance "$RELAYED2")" = 00 ] || fail "a claim went out while the escrow was paused"
relayer_log | grep -q "escrow paused" || fail "the relayer did not report the pause"
echo "both still wait under the ceiling while the escrow is paused"
RELAYER=$(cast wallet address --private-key $RELAYER_KEY)
FUNDED=$(cast balance --rpc-url "$RPC" "$RELAYER")
cast rpc --rpc-url "$RPC" anvil_setBalance "$RELAYER" 0x1 >/dev/null
gov execute unpause
[ "$(call "$ESCROW" 'paused()(bool)')" = false ] || fail "still paused"
sleep 4
[ "$(balance "$RELAYED")$(balance "$RELAYED2")" = 00 ] || fail "a claim went out while the relayer could not pay for the batch"
relayer_log | grep -q "does not pay for the batch" || fail "the relayer did not report that the batch waits for funds"
relayer_log | grep -q "batch failed" && fail "the relayer sent a batch it could not pay for"
echo "both still wait, unpaused, while the relayer's balance does not pay for the batch"
cast rpc --rpc-url "$RPC" anvil_setBalance "$RELAYER" "$(cast to-hex "$FUNDED")" >/dev/null
for _ in $(seq 30); do [ "$(balance "$RELAYED2")" = $A_RELAYED2 ] && break; sleep 1; done
[ "$(balance "$RELAYED")" = $A_RELAYED ] && [ "$(balance "$RELAYED2")" = $A_RELAYED2 ] || fail "the relayed claims were not paid"
BATCHES=$(relayer_log | grep -c "claim batch mined")
echo "both paid once topped up, in $BATCHES transaction(s)"
[ "$(cast code --rpc-url "$RPC" $MULTICALL3)" = 0x ] || [ "$BATCHES" = 1 ] || fail "the queued claims were not batched"
# once paid, a second request of the account within 24 h is still refused before any RPC call
submit "$RELAYED" "$RELAYED_CLAIM" | jq -e '.error.code == -32009' >/dev/null || fail "a second request within 24 h was accepted"
GAS+=("relayer: last transaction ($([ "$BATCHES" = 1 ] && echo "2 claims batched" || echo "1 claim"))|$(relayer_log | grep -o 'gas_used=[0-9]*' | tail -1 | cut -d= -f2)")
# the legacy account after its correction (4e): the proof that was paid is refused on-chain (-32602), and the request
# uses up the account's allowance (a ZK claim's is its source account's), so its new proof is refused within 24 h
R=$(submit "$SOURCE" "$TOOL_ZK" "$DESTINATION")
echo "$R" | jq -e '.error.code == -32602 and (.error.message | test("has been paid before"))' >/dev/null \
  || fail "the relayer accepted a proof that has been paid: $R"
submit "$SOURCE" "$TOOL_ZK2" "$DESTINATION2" | jq -e '.error.code == -32009' >/dev/null \
  || fail "a second request of the legacy account within 24 h was accepted"
# allowances are in memory: a restarted relayer stands for the next day. The ZK claim goes alone: a relayer with
# batches of one sends it without waiting for others; it pays the new proof to its destination
kill "$RELAYER_PID"; wait "$RELAYER_PID" 2>/dev/null || true
start_relayer 1
R=$(submit "$SOURCE" "$TOOL_ZK2" "$DESTINATION2"); echo "$R" | jq -e .result >/dev/null || fail "the relayer refused the new proof: $R"
for _ in $(seq 30); do [ "$(balance "$DESTINATION2")" = $A_SOURCE_RAISE ] && break; sleep 1; done
[ "$(balance "$DESTINATION2")" = $A_SOURCE_RAISE ] || fail "the new proof's destination was paid $(balance "$DESTINATION2")"
[ "$(balance "$DESTINATION")" = $A_SOURCE ] || fail "the old destination was paid again"
[ "$(call "$ESCROW" 'proofPaid(uint256[4])(bool)' "$(cast calldata-decode 'claim(uint256[2],uint256[2][2],uint256[2],uint256[4])' "$ZK_CALLDATA2" \
  | sed -n 4p | sed -E 's/ \[[0-9.e]+\]//g; s/ //g')")" = true ] || fail "the new proof is not recorded as paid"
submit "$SOURCE" "$TOOL_ZK2" "$DESTINATION2" | jq -e '.error.code == -32009' >/dev/null || fail "a second request of the legacy account within 24 h was accepted"
echo "the relayer refuses the paid proof, then (the next day) pays the correction to the new proof's destination"
GAS+=("relayer: ZK claim, a correction on a new proof|$(relayer_log | grep -o 'gas_used=[0-9]*' | tail -1 | cut -d= -f2)")

step "7. upgrade to L1Escrow_v2: a new implementation, dry-run on a fork, through the timelock's delay"
TIMELOCK=$(jq -r .timelock "$DEPLOYMENT")
ADMIN_ROLE=0x0000000000000000000000000000000000000000000000000000000000000000
is_admin() { call "$ESCROW" 'hasRole(bytes32,address)(bool)' $ADMIN_ROLE "$1"; }
lower() { tr 'A-F' 'a-f'; }
IMPL_SLOT=0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc
running() { cast parse-bytes32-address "$(cast storage --rpc-url "$RPC" "$ESCROW" $IMPL_SLOT)" | lower; }
escrow_state() {
  for v in 'root()(bytes32)' 'outstanding()(uint256)' 'paused()(bool)'; do
    call "$ESCROW" "$v"
  done
  is_admin "$TIMELOCK"
  call "$ESCROW" 'hasRole(bytes32,address)(bool)' "$(cast keccak GUARDIAN_ROLE)" "$SAFE"
  call "$ESCROW" 'overrideOf(bytes32)(uint256,bool)' "$SMALL_KEYHASH"
  call "$ESCROW" 'frozenUntil(bytes32)(uint64)' "$SMALL_KEYHASH"
  balance "$ESCROW"
}
# refused before anything is scheduled: the token (no implementation at all), and an escrow built for another token
# (the relayer listens on 8547: the dry runs' forks use another port)
export FORK_PORT=$((PORT + 3))
refused_upgrade() {   # <implementation> <upgrade.sh's reason>
  local out
  out=$(SEND_KEY=$SAFE_KEY "$HERE/governance.sh" schedule upgrade "$1" 2>&1) && fail "an upgrade to $1 was scheduled"
  echo "$out" | grep -q "$2" || fail "the upgrade to $1 was refused for another reason: $out"
}
refused_upgrade "$TOKEN" "is not a UUPS implementation"
OTHER_IMPL=$(cd "$ROOT/contracts" && forge create --broadcast --rpc-url "$RPC" --private-key $DEPLOYER_KEY --json \
  src/L1Escrow_v1.sol:L1Escrow --constructor-args "$SAFE" 604800 10800 | jq -r .deployedTo)
refused_upgrade "$OTHER_IMPL" "is not built for the deployment's token"
SHORT_FREEZE_IMPL=$(cd "$ROOT/contracts" && forge create --broadcast --rpc-url "$RPC" --private-key $DEPLOYER_KEY --json \
  src/L1Escrow_v1.sol:L1Escrow --constructor-args "$TOKEN" 604800 3600 | jq -r .deployedTo)
refused_upgrade "$SHORT_FREEZE_IMPL" "shorter than the timelock's delay"
SHORT_CLAIM_IMPL=$(cd "$ROOT/contracts" && forge create --broadcast --rpc-url "$RPC" --private-key $DEPLOYER_KEY --json \
  src/L1Escrow_v1.sol:L1Escrow --constructor-args "$TOKEN" 60 10800 | jq -r .deployedTo)
refused_upgrade "$SHORT_CLAIM_IMPL" "6-day claim lifetime"
echo "refused before scheduling: an upgrade to the token, and to an escrow implementation for another token"
expect_refusal "has no claimFor (VERSION 1)" claim-for "$EXCHANGE1"
echo "claim-for is refused while the escrow runs VERSION 1"
OLD_IMPL=$(running)
CONTRACT=src/L1Escrow_v2.sol:L1Escrow DEPLOYER_KEY=$DEPLOYER_KEY KEYS=$SMALL_KEYHASH CONFIRM=1 "$HERE/upgrade.sh" deploy >"$WORK/upgrade.log" 2>&1 \
  || { cat "$WORK/upgrade.log" >&2; fail "upgrade.sh deploy"; }
NEW_IMPL=$(jq -r '.upgrades[-1].implementation' "$DEPLOYMENT")
grep "dry run" "$WORK/upgrade.log"
grep -q "changes nothing" "$WORK/upgrade.log" && fail "upgrade.sh says that the upgrade to L1Escrow_v2 changes nothing"
BEFORE=$(escrow_state)
gov schedule upgrade "$NEW_IMPL" 2>/dev/null
gov execute upgrade "$NEW_IMPL" 2>/dev/null && fail "the upgrade executed before the delay"
warp 3600
gov execute upgrade "$NEW_IMPL" 2>/dev/null
[ "$(running)" = "$NEW_IMPL" ] && [ "$OLD_IMPL" != "$NEW_IMPL" ] || fail "the escrow does not run the new implementation"
[ "$(escrow_state)" = "$BEFORE" ] || fail "the escrow's state changed in the upgrade"
"$HERE/upgrade.sh" finish "$NEW_IMPL" >/dev/null
[ "$(jq -r '.upgrades[-1].executed' "$DEPLOYMENT")" = true ] || fail "the upgrade is not recorded as executed"
# the same code again: upgrade.sh must say that this upgrade changes nothing (without CONFIRM it then stops, sending nothing)
UPGRADES=$(jq '.upgrades | length' "$DEPLOYMENT")
OUT=$(CONTRACT=src/L1Escrow_v2.sol:L1Escrow DEPLOYER_KEY=$DEPLOYER_KEY KEYS=$SMALL_KEYHASH "$HERE/upgrade.sh" deploy </dev/null 2>&1) \
  && fail "upgrade.sh deployed without confirmation"
echo "$OUT" | grep -q "changes nothing" || fail "upgrade.sh did not flag an implementation with the current one's code: $OUT"
echo "$OUT" | grep -q "no confirmation" || fail "upgrade.sh stopped for another reason than the missing confirmation: $OUT"
[ "$(jq '.upgrades | length' "$DEPLOYMENT")" = "$UPGRADES" ] || fail "upgrade.sh recorded an upgrade it did not deploy"
[ "$(call "$ESCROW" 'VERSION()(uint64)')" = 2 ] || fail "the escrow does not report VERSION 2 after the upgrade"
echo "the escrow runs $NEW_IMPL (was $OLD_IMPL), VERSION 2; its state reads the same"

step "7b. the Safe claims for two exchange accounts (claim-for), each paid to its own address"
expect_refusal "is a legacy (zil1…) account" claim-for "$VECTOR_ZIL1"
expect_refusal "is a key" claim-for "$SMALL_KEYHASH"
# its last line, EXCHANGE1 again, has no newline: it must still be read, and left out as listed twice
printf '# exchange accounts\n%s\n%s  # second\n%s\n\n%s' "$EXCHANGE1" "$EXCHANGE2" "$DIRECT" "$EXCHANGE1" > "$WORK/exchanges.txt"
OUT=$(BATCH=1 safe_tx claim-for "$WORK/exchanges.txt") || fail "claim-for: $OUT"
echo "$OUT" | grep -q "left out: $DIRECT has claimed" || fail "claim-for did not leave out the account that has claimed: $OUT"
echo "$OUT" | grep -q "listed twice" || fail "claim-for did not leave out the address listed twice: $OUT"
[ "$(echo "$OUT" | sed -n '/^{/,$p' | jq '.transactions | length')" = 2 ] || fail "claim-for with BATCH=1 did not give two Safe transactions: $OUT"
WRONG_KEY=$(LIST=$WORK/merkle SEND_KEY=$SIGNER_KEY "$HERE/governance.sh" claim-for "$EXCHANGE1" 2>&1) \
  && fail "claim-for was sent from a key that is not the Safe's"
echo "$WRONG_KEY" | grep -q "must come from" || fail "claim-for from a key that is not the Safe's was refused for another reason: $WRONG_KEY"
BEFORE_OUTSTANDING=$(call "$ESCROW" 'outstanding()(uint256)')
LIST=$WORK/merkle SEND_KEY=$SAFE_KEY BATCH=1 "$HERE/governance.sh" claim-for "$WORK/exchanges.txt" >/dev/null 2>&1 || fail "claim-for was not sent"
[ "$(balance "$EXCHANGE1")" = $A_EXCHANGE1 ] && [ "$(balance "$EXCHANGE2")" = $A_EXCHANGE2 ] || fail "the exchange accounts were not paid"
[ "$(balance "$SAFE")" = 0 ] || fail "claim-for paid the Safe"
[ "$(call "$ESCROW" 'outstanding()(uint256)')" = "$(cast to-dec "$(cast abi-encode 'f(uint256)' "$(python3 -c "print($BEFORE_OUTSTANDING - $A_EXCHANGE1 - $A_EXCHANGE2)")")")" ] \
  || fail "outstanding did not fall by the two payouts"
expect_refusal "none of the" claim-for "$EXCHANGE1"
echo "$OUT" | grep '^transaction '
echo "both exchange accounts paid to their own addresses ($(cast to-unit $A_EXCHANGE1 ether) and $(cast to-unit $A_EXCHANGE2 ether) ZIL); the claimed account left out; a zil1… address and a key refused"

step "8a. new governance on the same timelock: its roles and the guardian role move to a second Safe"
NEW_SAFE_KEY=0xdbda1821b80551c9d65939329250298aa3472ba22feea921c0cf5d620ea67b97   # anvil's account 8
NEW_SAFE=$(cast wallet address --private-key $NEW_SAFE_KEY)
new_gov() { LIST=$WORK/merkle SAFE=$NEW_SAFE SEND_KEY=$NEW_SAFE_KEY "$HERE/governance.sh" "$@" >/dev/null 2>&1; }
timelock_role() {   # <timelock> <role> <account>
  call "$1" 'hasRole(bytes32,address)(bool)' "$(cast keccak "$2")" "$3"
}
expect_refusal "the zero address cannot act" schedule grant-role proposer 0x0000000000000000000000000000000000000000
expect_refusal "does not hold the canceller role: nothing to revoke" schedule revoke-role canceller "$NEW_SAFE"
expect_refusal "moves with transfer-admin and accept-admin" schedule grant-role admin "$NEW_SAFE"
expect_refusal "<role> is guardian, proposer, executor or canceller" schedule grant-role owner "$NEW_SAFE"
for r in proposer executor canceller guardian; do gov schedule grant-role $r "$NEW_SAFE" 2>/dev/null; done
warp 3600
for r in proposer executor canceller guardian; do gov execute grant-role $r "$NEW_SAFE" 2>/dev/null; done
expect_refusal "holds the proposer role already" schedule grant-role proposer "$NEW_SAFE"
OUT=$(safe_tx schedule revoke-role proposer "$SAFE")
echo "$OUT" | grep -q "WARNING: if nobody else holds the proposer role" || fail "revoking a proposer gave no warning: $OUT"
# the Safe's own executor role goes last: it executes the revocations
for r in proposer canceller guardian executor; do gov schedule revoke-role $r "$SAFE" 2>/dev/null; done
warp 3600
for r in proposer canceller guardian executor; do gov execute revoke-role $r "$SAFE" 2>/dev/null; done
for r in PROPOSER_ROLE EXECUTOR_ROLE CANCELLER_ROLE; do
  [ "$(timelock_role "$TIMELOCK" $r "$NEW_SAFE") $(timelock_role "$TIMELOCK" $r "$SAFE")" = "true false" ] \
    || fail "the timelock's $r did not move to the second Safe"
done
[ "$(is_admin "$TIMELOCK")" = true ] || fail "the timelock is no longer the escrow's admin"
# unpause executed in 6 with the default SALT: the unpauses here take another
export SALT=0x$(printf '%064x' 8)
expect_refusal "does not hold the proposer role" schedule unpause
expect_refusal "is not a guardian" pause
OUT=$(LIST=$WORK/merkle SAFE=$NEW_SAFE "$HERE/governance.sh" schedule unpause 2>/dev/null)
[ "$(echo "$OUT" | jq -r .safe | lower)" = "$(echo "$NEW_SAFE" | lower)" ] || fail "the Safe transaction does not name the second Safe: $OUT"
# the second Safe governs: it pauses as guardian, and unpauses and sweeps through the timelock
LIST=$WORK/merkle SAFE=$NEW_SAFE SEND_KEY=$NEW_SAFE_KEY "$HERE/governance.sh" pause >/dev/null 2>&1 || fail "the second Safe could not pause"
new_gov schedule unpause
new_gov schedule sweep "$NEW_SAFE" 1000000000000000000
warp 3600
# the first Safe no longer executes or cancels
expect_refusal "does not hold the executor role" execute unpause
expect_refusal "does not hold the canceller role" cancel unpause
new_gov execute unpause
new_gov execute sweep "$NEW_SAFE" 1000000000000000000
[ "$(call "$ESCROW" 'paused()(bool)')" = false ] && [ "$(balance "$NEW_SAFE")" = 1000000000000000000 ] \
  || fail "the second Safe's unpause and sweep did not execute"
echo "the second Safe holds the timelock's roles and the guardian role, and governs; the first Safe is refused"

step "8b. a new timelock as the escrow's admin: it accepts the transfer through its own operation"
admin() { call "$ESCROW" 'defaultAdmin()(address)' | lower; }
NEW_TIMELOCK=$(cd "$ROOT/contracts" && forge create --broadcast --rpc-url "$RPC" --private-key $DEPLOYER_KEY --json \
  lib/openzeppelin-contracts/contracts/governance/TimelockController.sol:TimelockController \
  --constructor-args 3600 "[$NEW_SAFE]" "[$NEW_SAFE]" 0x0000000000000000000000000000000000000000 | jq -r .deployedTo)
SAFE=$NEW_SAFE expect_refusal "no pending admin" schedule accept-admin
new_gov schedule transfer-admin "$NEW_TIMELOCK"
# left pending on the old timelock, cancelled below once the admin has moved
SALT=0x$(printf '%064x' 9) new_gov schedule sweep "$NEW_SAFE" 1
warp 3600
new_gov execute transfer-admin "$NEW_TIMELOCK"
[ "$(admin)" = "$(echo "$TIMELOCK" | lower)" ] || fail "the admin changed before the new timelock accepted"
SAFE=$NEW_SAFE expect_refusal "is a timelock: it accepts through its own operation" accept-admin
expect_refusal "does not hold the proposer role of the timelock" schedule accept-admin
new_gov schedule accept-admin
SAFE=$NEW_SAFE expect_refusal "not executable before" execute accept-admin
warp 3600
new_gov execute accept-admin
[ "$(admin)" = "$(echo "$NEW_TIMELOCK" | lower)" ] && [ "$(is_admin "$TIMELOCK")" = false ] \
  || fail "the new timelock did not take over the escrow's admin role"
# governance.sh and upgrade.sh follow the escrow's admin: the operations go to the new timelock
NOTE=$(LIST=$WORK/merkle SAFE=$NEW_SAFE "$HERE/governance.sh" schedule unpause 2>&1 >/dev/null)
echo "$NOTE" | grep -q "the operation goes to $NEW_TIMELOCK" || fail "governance.sh does not say that the admin moved: $NOTE"
new_gov schedule sweep "$NEW_SAFE" 1000000000000000000
warp 3600
new_gov execute sweep "$NEW_SAFE" 1000000000000000000
[ "$(balance "$NEW_SAFE")" = 2000000000000000000 ] || fail "the sweep through the new timelock did not execute"
# an operation left on the old timelock: the script points to TIMELOCK, which reaches it
SALT=0x$(printf '%064x' 9) SAFE=$NEW_SAFE expect_refusal "TIMELOCK=$TIMELOCK reaches an operation pending there" cancel sweep "$NEW_SAFE" 1
TIMELOCK=$TIMELOCK SALT=0x$(printf '%064x' 9) new_gov cancel sweep "$NEW_SAFE" 1 || fail "TIMELOCK did not reach the old timelock's operation"
TIMELOCK=$TIMELOCK SALT=0x$(printf '%064x' 9) SAFE=$NEW_SAFE expect_refusal "not scheduled on the timelock" cancel sweep "$NEW_SAFE" 1
TIMELOCK=$TIMELOCK SAFE=$NEW_SAFE expect_refusal "is not the escrow's admin" schedule sweep "$NEW_SAFE" 1
SAFE=$NEW_SAFE KEYS=$SMALL_KEYHASH "$HERE/upgrade.sh" check "$OLD_IMPL" >"$WORK/upgrade-check.log" 2>&1 \
  || { cat "$WORK/upgrade-check.log" >&2; fail "upgrade.sh check through the new timelock"; }
echo "the new timelock $NEW_TIMELOCK is the escrow's admin; governance.sh and upgrade.sh go through it"
unset SALT

step "9. admin: the timelock names a key as the new admin, who must accept"
TIMELOCK=$NEW_TIMELOCK   # the rehearsal's own variable, not exported: governance.sh follows the escrow's admin
new_gov schedule transfer-admin "$NEW_ADMIN"
new_gov execute transfer-admin "$NEW_ADMIN" && fail "admin transfer begun before the delay"
warp 3600
new_gov execute transfer-admin "$NEW_ADMIN"
[ "$(admin)" = "$(echo "$TIMELOCK" | lower)" ] || fail "the admin changed before acceptance"
[ "$(cast call --rpc-url "$RPC" "$ESCROW" 'pendingDefaultAdmin()(address,uint48)' | head -1 | lower)" = "$(echo "$NEW_ADMIN" | lower)" ] \
  || fail "pending admin"
cast send -q --rpc-url "$RPC" --private-key $SAFE_KEY "$ESCROW" 'acceptDefaultAdminTransfer()' 2>/dev/null \
  && fail "someone other than the pending admin accepted"
warp 1   # the admin delay is 0: the transfer can be accepted from the next block
SEND_KEY=$NEW_ADMIN_KEY "$HERE/governance.sh" accept-admin >/dev/null
[ "$(admin)" = "$(echo "$NEW_ADMIN" | lower)" ] || fail "the new admin did not take over"
[ "$(call "$ESCROW" 'hasRole(bytes32,address)(bool)' $ADMIN_ROLE "$TIMELOCK")" = false ] || fail "the timelock is still an admin"
cast send -q --rpc-url "$RPC" --private-key $NEW_ADMIN_KEY "$ESCROW" 'renounceRole(bytes32,address)' $ADMIN_ROLE "$NEW_ADMIN" 2>/dev/null \
  && fail "the admin renounced its role without a transfer to address(0) first"
echo "the escrow's admin is the new admin, after the timelock's delay and the new admin's acceptance"

step "10. gas"
printf '%s\n' "${GAS[@]}" | awk -F'|' '{printf "  %-45s %9d\n", $1, $2}'
echo "rehearsal passed ($(jq -r .entries "$WORK/merkle/root.json") entries, root $(jq -r .root "$WORK/merkle/root.json"))"
