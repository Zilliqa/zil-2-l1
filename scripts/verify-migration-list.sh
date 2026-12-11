#!/usr/bin/env bash
# Verifies the ZIL migration list independently, in five steps that link Zilliqa 2's state to the root the escrow on
# Ethereum holds:
#
#   1. the state file holds Zilliqa 2's state at the snapshot block (its state root is the block's state root)
#   2. the migration list and its components are what that state file yields (you compile them yourself)
#   3. the published shard files and sharded components, and the claim page's copy, are what your list yields
#   4. the published shard files give the published Merkle root, total and number of entries
#   5. that Merkle root and total are the ones the escrow on Ethereum holds
#
# Every value it compares is printed in full, with where it comes from, so you can check it yourself somewhere else.
# It uses zil-snapshot only for what needs it (recomputing a state root, compiling the list, building and reading
# Merkle trees, downloading the claim page's files); every comparison is done here, with sha256sum, cmp, diff, curl
# and jq. Read this file before you run it: each line says what it does.
#
#   scripts/verify-migration-list.sh            runs the five steps in order
#   scripts/verify-migration-list.sh 3 4        runs only steps 3 and 4 (3 needs step 2's output in snapshot/out/)
#
# Run it in the repository's directory, with the files of the verification guide's setup downloaded into it:
#   $N.ckpt, db.sqlite3, snapshot.csv, components.tsv, staked_zils_001.bin, and published/ (the unpacked zip).
#
# Settings, as environment variables (the verification guide gives the values for mainnet and for the Sepolia test):
#   N              the snapshot block; the state file is $N.ckpt
#   ESCROW         the escrow's address on Ethereum
#   ESCROW_BLOCK   the block the escrow was deployed in (Etherscan shows it); the root is searched for from there
#   TIMELOCK       the timelock's address: the only account that can set the escrow's root
#   ETH_RPC        an Ethereum JSON-RPC endpoint (mainnet, or Sepolia for the test)
#   ZQ2_RPC        a Zilliqa 2 JSON-RPC endpoint (default https://api.zilliqa.com)
#   EXPLORER       a Zilliqa 2 block explorer (default https://otterscan.zilliqa.com)
#   ETHERSCAN      an Etherscan site for the escrow's chain (default https://etherscan.io)
#   CLAIM_URL      the claim page's Merkle files (default https://claim.zilliqa.com/assets/merkle)
#   TEST_ACCOUNTS  1 for the Sepolia test: appends TESTING.md's test accounts to the list before step 3
#
# The tools' own progress messages go to verify.log, not to the screen; if a tool fails, the script says so and shows
# the end of that log.

# stop at the first command that fails, at any unset variable, and when any command in a pipe fails
set -euo pipefail

# the settings without a default must be set; each of these lines stops the script with a message if one is missing
: "${N:?set N, the snapshot block (the verification guide gives it)}"
# (see above)
: "${ESCROW:?set ESCROW, the escrow's address on Ethereum}"
# (see above)
: "${ESCROW_BLOCK:?set ESCROW_BLOCK, the block the escrow was deployed in}"
# (see above)
: "${TIMELOCK:?set TIMELOCK, the timelock's address}"
# (see above)
: "${ETH_RPC:?set ETH_RPC, an Ethereum JSON-RPC endpoint}"
# the settings with a default
ZQ2_RPC=${ZQ2_RPC:-https://api.zilliqa.com}
# (see above)
EXPLORER=${EXPLORER:-https://otterscan.zilliqa.com}
# (see above)
ETHERSCAN=${ETHERSCAN:-https://etherscan.io}
# (see above)
CLAIM_URL=${CLAIM_URL:-https://claim.zilliqa.com/assets/merkle}
# (see above)
TEST_ACCOUNTS=${TEST_ACCOUNTS:-0}

# the zil-snapshot binary, built from this repository (the guide's setup builds it)
Z=snapshot/target/release/zil-snapshot
# the steps to run: the ones given as arguments, or all five
STEPS=${*:-1 2 3 4 5}
# where the tools' progress messages go
LOG=verify.log
# start the log afresh
: > "$LOG"
# the number of checks that failed so far
FAILED=0
# set to 1 when step 5 finds the escrow's root not set yet (zero): nothing to compare it with yet
NOT_SET=0

# prints a step's heading
heading() {
  # an empty line, then the heading
  printf '\n%s\n' "$1"
}

# prints one value, labelled and with its source
value() {
  # label (26 characters wide), value, source in parentheses
  printf '  %-26s %s  (%s)\n' "$1" "$2" "$3"
}

# compares two values and prints both, each with its source, then "same" or "DIFFERENT"
compare() {
  # the arguments: label, first value, its source, second value, its source
  local label=$1 a=$2 a_from=$3 b=$4 b_from=$5
  # the first value
  value "$label" "$a" "$a_from"
  # the second value, unlabelled, under the first
  value "" "$b" "$b_from"
  # equal: say so
  if [ "$a" = "$b" ]; then
    # equal
    printf '  %-26s same\n' ""
  else
    # not equal: say so and count a failed check
    printf '  %-26s DIFFERENT\n' ""
    # one more failed check
    FAILED=$((FAILED + 1))
  fi
}

# prints a step's verdict: PASS if none of its checks failed, else FAIL
verdict() {
  # the number of failed checks before the step, then the sentence that holds if the step passed
  local before=$1 claim=$2
  # no new failed check: pass
  if [ "$FAILED" = "$before" ]; then
    # the verdict and what it proves
    printf '  PASS: %s\n' "$claim"
  else
    # at least one difference above
    printf '  FAIL: see the lines above\n'
  fi
}

# runs a tool with its progress messages going to the log; if it fails, shows the end of the log and stops
quietly() {
  # run the command given; its error output goes to the log
  if ! "$@" 2>>"$LOG"; then
    # say which command failed
    printf '\n  %s failed; the end of %s:\n' "$*" "$LOG" >&2
    # the last 20 lines of the log, indented
    tail -n 20 "$LOG" | sed 's/^/    /' >&2
    # stop
    exit 1
  fi
}

# the SHA-256 of a file, alone
sha() {
  # sha256sum prints "<hash>  <file>": keep the hash
  sha256sum "$1" | cut -d' ' -f1
}

# an amount in wei as ZIL, with all 18 decimals (no rounding)
zil() {
  # pad to at least 19 digits, then put the decimal point before the last 18
  local w; w=$(printf '%019s' "$1" | tr ' ' 0)
  # the whole ZIL, a point, the 18 decimals
  printf '%s.%s ZIL' "$(echo "${w:0:${#w}-18}" | sed 's/^0*\(.\)/\1/')" "${w: -18}"
}

# one JSON-RPC request with curl: method and params, the answer's "result" (stops if the node answers with an error)
rpc() {
  # the endpoint, the method, its params as JSON
  local url=$1 method=$2 params=$3
  # the request body
  local body="{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$method\",\"params\":$params}"
  # send it; keep the whole answer
  local answer; answer=$(curl -fsS -X POST -H 'content-type: application/json' --data "$body" "$url")
  # an error answer: show it and stop
  if [ "$(echo "$answer" | jq 'has("error")')" = true ]; then
    # the node's error
    echo "  $method on $url: $(echo "$answer" | jq -c .error)" >&2
    # stop
    exit 1
  fi
  # the result
  echo "$answer" | jq -c .result
}

# published/CHECKPOINT is one line, "<file> <SHA-256> <state root> decoded", written when the list was compiled;
# the file name is the path it had on the compiling machine, so only the last three fields are used
CHECKPOINT=published/CHECKPOINT

# ---------------------------------------------------------------------------------------------------------------------
# Step 1: the state file against Zilliqa 2
# ---------------------------------------------------------------------------------------------------------------------
if [[ " $STEPS " == *" 1 "* ]]; then
  # the heading
  heading "Step 1: the state file against Zilliqa 2"
  # failed checks before this step
  before=$FAILED
  # the state file's SHA-256, computed here
  file_sha=$(sha "$N.ckpt")
  # the SHA-256 the list's publisher recorded: the third field from the end of published/CHECKPOINT
  recorded_sha=$(awk '{print $(NF-2)}' "$CHECKPOINT")
  # same file as the one the migration list was compiled from?
  compare "state file's SHA-256" "$file_sha" "sha256sum $N.ckpt" "$recorded_sha" "$CHECKPOINT"
  # say how long the next command takes
  echo "  recomputing the state root from every account and its storage (a few minutes) ..."
  # zil-snapshot recomputes the state trie's root from the file's accounts and storage; it prints one line of JSON
  computed=$(quietly "$Z" state-root "$N.ckpt")
  # the root it computed
  computed_root=$(echo "$computed" | jq -r .stateRoot)
  # the number of accounts it read
  accounts=$(echo "$computed" | jq -r .accounts)
  # the block hash the state file records
  file_hash=$(echo "$computed" | jq -r .blockHash)
  # the state root the list's publisher recorded: the second field from the end of published/CHECKPOINT
  recorded_root=$(awk '{print $(NF-1)}' "$CHECKPOINT")
  # the block as Zilliqa 2's node reports it, asked directly with curl (block number in hex)
  block=$(rpc "$ZQ2_RPC" eth_getBlockByNumber "[\"$(printf '0x%x' "$N")\",false]")
  # the block's state root, as the node reports it
  node_root=$(echo "$block" | jq -r .stateRoot)
  # the block's hash, as the node reports it
  node_hash=$(echo "$block" | jq -r .hash)
  # the number of accounts, for information
  value "accounts in the state file" "$accounts" "zil-snapshot state-root"
  # the recomputed root against the recorded one
  compare "state root" "$computed_root" "recomputed: zil-snapshot state-root $N.ckpt" "$recorded_root" "$CHECKPOINT"
  # the recomputed root against the block's
  compare "" "$computed_root" "recomputed" "$node_root" "block $N on $ZQ2_RPC"
  # the block the file says it is from against the node's
  compare "block hash" "$file_hash" "recorded in $N.ckpt" "$node_hash" "block $N on $ZQ2_RPC"
  # where to look these up yourself
  echo "  check it yourself: $EXPLORER/block/$N shows the block's hash and state root"
  # the verdict
  verdict "$before" "the state file is Zilliqa 2's state at block $N, and the list was compiled from it."
fi

# ---------------------------------------------------------------------------------------------------------------------
# Step 2: the migration list and its components against the state file
# ---------------------------------------------------------------------------------------------------------------------
if [[ " $STEPS " == *" 2 "* ]]; then
  # the heading
  heading "Step 2: the migration list and its components against the state file"
  # failed checks before this step
  before=$FAILED
  # say how long the next command takes
  echo "  compiling the migration list from the state file and db.sqlite3 (a few minutes) ..."
  # snapshot/compile.sh compiles snapshot/out/snapshot.csv and snapshot/out/components.tsv; it stops with an error if
  # any of its checks fails (the state file against db.sqlite3, and the balances that must add up: see the guide);
  # FORCE=1 compiles again even if snapshot/out/ holds an earlier compilation
  quietly env FORCE=1 DB=db.sqlite3 CHECKPOINT_FILE="$N.ckpt" SNAPSHOT_BLOCK="$N" STAKED_ZILS_FILE=staked_zils_001.bin \
    snapshot/compile.sh >>"$LOG"
  # your migration list against the published one, by SHA-256
  compare "migration list's SHA-256" "$(sha snapshot/out/snapshot.csv)" "yours: snapshot/out/snapshot.csv" \
    "$(sha snapshot.csv)" "published: snapshot.csv"
  # your components against the published ones, by SHA-256
  compare "components' SHA-256" "$(sha snapshot/out/components.tsv)" "yours: snapshot/out/components.tsv" \
    "$(sha components.tsv)" "published: components.tsv"
  # the state file your compilation read, by SHA-256 (the third field from the end of its CHECKPOINT)
  compare "state file's SHA-256" "$(awk '{print $(NF-2)}' snapshot/out/CHECKPOINT)" "yours: snapshot/out/CHECKPOINT" \
    "$(awk '{print $(NF-2)}' "$CHECKPOINT")" "published: $CHECKPOINT"
  # the number of entries in your list, for information
  value "accounts in the list" "$(wc -l < snapshot/out/snapshot.csv)" "wc -l snapshot/out/snapshot.csv"
  # the verdict
  verdict "$before" "the published migration list and components are exactly what the state file yields."
fi

# ---------------------------------------------------------------------------------------------------------------------
# Step 3: the shard files and sharded components against the migration list
# ---------------------------------------------------------------------------------------------------------------------
if [[ " $STEPS " == *" 3 "* ]]; then
  # the heading
  heading "Step 3: the shard files and sharded components against the migration list"
  # failed checks before this step
  before=$FAILED
  # the list and components to split: your own, from step 2
  list=snapshot/out/snapshot.csv components=snapshot/out/components.tsv
  # for the Sepolia test: append TESTING.md's test accounts to your list, into testlist/
  if [ "$TEST_ACCOUNTS" = 1 ]; then
    # app/tool/testing/accounts.py derives the test accounts from TESTING.md's public mnemonics and appends them
    quietly python3 app/tool/testing/accounts.py --out testlist --base-list "$list" --base-components "$components" >>"$LOG"
    # the list and components to split are now the ones with the test accounts
    list=testlist/testing.csv components=testlist/components.tsv
  fi
  # zil-snapshot merkle splits the list into 4,096 shard files and the components into 4,096 components files, in mine/,
  # and writes top.txt and root.json; it stops with an error if any account's components do not add up to its amount
  quietly "$Z" merkle "$list" mine --components "$components" >>"$LOG"
  # zil-snapshot fetch downloads the claim page's copy into page/ (it keeps files already there from an earlier run)
  quietly "$Z" fetch "$CLAIM_URL" page
  # for each of the three directories: count its files, and compare it with yours file by file
  for dir in published page; do
    # the files that differ or exist on one side only (CHECKPOINT is not a Merkle file, so it is left out)
    differ=$(diff -rq -x CHECKPOINT mine "$dir" | wc -l)
    # the number of shard files, components files and other files in it
    counts="$(find "$dir/shards" -type f | wc -l) shard files, $(find "$dir/components" -type f | wc -l) components files"
    # report: identical, or how many files differ
    if [ "$differ" = 0 ]; then
      # identical
      value "$dir/" "identical to mine/: $counts, top.txt, root.json" "diff -r mine $dir"
    else
      # different
      value "$dir/" "$differ files differ from mine/ (diff -rq mine $dir lists them)" "diff -r mine $dir"
      # one more failed check
      FAILED=$((FAILED + 1))
    fi
  done
  # the verdict
  verdict "$before" "the published Merkle files and the claim page's copy are exactly what your list yields."
fi

# ---------------------------------------------------------------------------------------------------------------------
# Step 4: the shard files against top.txt and root.json
# ---------------------------------------------------------------------------------------------------------------------
if [[ " $STEPS " == *" 4 "* ]]; then
  # the heading
  heading "Step 4: the shard files against top.txt and root.json"
  # failed checks before this step
  before=$FAILED
  # zil-snapshot verify reads the published shard files alone, recomputes the 4,096 shard roots and the Merkle root
  # over them, and compares them with top.txt and root.json; it prints its result as JSON, and fails on a difference
  result=$(quietly "$Z" verify published)
  # the root, total and entries it recomputed from the shard files
  root=$(echo "$result" | jq -r .root) total=$(echo "$result" | jq -r .total) entries=$(echo "$result" | jq -r .entries)
  # the recomputed root against root.json's
  compare "Merkle root" "$root" "recomputed from published/shards" "$(jq -r .root published/root.json)" "published/root.json"
  # the recomputed total against root.json's
  compare "total" "$total" "recomputed" "$(jq -r .total published/root.json)" "published/root.json"
  # the same total in ZIL, for reading
  value "" "$(zil "$total")" "the total in ZIL"
  # the recomputed number of entries against root.json's
  compare "entries" "$entries" "recomputed" "$(jq -r .entries published/root.json)" "published/root.json"
  # the shard roots against top.txt, as zil-snapshot verify compared them
  value "shard roots" "$(echo "$result" | jq -r 'if .topMatches then "all 4,096 equal top.txt" else "DIFFERENT from top.txt" end')" "zil-snapshot verify"
  # count it if they differ
  [ "$(echo "$result" | jq -r .topMatches)" = true ] || FAILED=$((FAILED + 1))
  # the list the root was built from: root.json records its SHA-256
  list=snapshot.csv
  # for the Sepolia test, the list with the test accounts from step 3
  [ "$TEST_ACCOUNTS" = 1 ] && list=testlist/testing.csv
  # the list's SHA-256 against the one root.json records
  compare "list's SHA-256" "$(sha "$list")" "sha256sum $list" "$(jq -r .listSha256 published/root.json)" "published/root.json"
  # the verdict
  verdict "$before" "the published shard files give the published Merkle root, total and entries, for your list."
fi

# ---------------------------------------------------------------------------------------------------------------------
# Step 5: the Merkle root against the escrow
# ---------------------------------------------------------------------------------------------------------------------
if [[ " $STEPS " == *" 5 "* ]]; then
  # the heading
  heading "Step 5: the Merkle root against the escrow"
  # failed checks before this step
  before=$FAILED
  # the escrow's root, asked directly with curl: eth_call of root(), whose selector 0xebf0c717 is the first 4 bytes of
  # keccak256("root()") (check it with any keccak tool, e.g. cast sig 'root()')
  escrow_root=$(rpc "$ETH_RPC" eth_call "[{\"to\":\"$ESCROW\",\"data\":\"0xebf0c717\"},\"latest\"]" | jq -r .)
  # 32 zero bytes: the timelock has not set the root yet, so nobody can claim and there is nothing to compare yet
  if [ "$escrow_root" = "0x$(printf '0%.0s' {1..64})" ]; then
    # the zero root and where it came from
    value "Merkle root" "$escrow_root" "the escrow's root() on $ETH_RPC"
    # neither a pass nor a failure: this step's root does not exist yet
    echo "  NOT SET YET: the timelock has not set the escrow's root; run step 5 again after it has"
    # remembered for the last line
    NOT_SET=1
  else
    # the root's RootSet event: keccak256("RootSet(address,bytes32,uint256)") is its first topic (cast keccak checks it)
    topic=0x85d625fd2aeb2d6b8193e19178aa9a60dcfa44d61b4e4c00bd2d9babc2cc4ab4
    # the latest block, where the search ends
    latest=$(($(rpc "$ETH_RPC" eth_blockNumber '[]' | jq -r .)))
    # public endpoints answer at most 50,000 blocks at a time, so search from the escrow's deployment in such ranges
    from=$ESCROW_BLOCK event=
    # until the event is found or the search reaches the latest block
    while [ -z "$event" ] && [ "$from" -le "$latest" ]; do
      # the last block of this range
      to=$((from + 49999 < latest ? from + 49999 : latest))
      # the escrow's RootSet events in this range (none, or the root's)
      logs=$(rpc "$ETH_RPC" eth_getLogs "[{\"address\":\"$ESCROW\",\"topics\":[\"$topic\"],\"fromBlock\":\"$(printf '0x%x' $from)\",\"toBlock\":\"$(printf '0x%x' $to)\"}]")
      # the first one, if any
      event=$(echo "$logs" | jq -c '.[0] // empty')
      # the next range
      from=$((to + 1))
    done
    if [ -z "$event" ]; then
      # a root without a RootSet event did not come from setRoot: show it and count a failed check
      value "Merkle root" "$escrow_root" "the escrow's root() on $ETH_RPC"
      # what is missing
      echo "  no RootSet event from block $ESCROW_BLOCK on: the root was not set by setRoot"
      # one more failed check
      FAILED=$((FAILED + 1))
    else
      # the event's data is three 32-byte words: the sender (the account that set the root), the root and the total
      data=$(echo "$event" | jq -r .data)
      # the sender: the last 20 bytes of the first word
      sender=0x${data:26:40}
      # the root: the second word
      event_root=0x${data:66:64}
      # the total: the third word, a number in hex
      event_total=$(echo "ibase=16; $(echo "${data:130:64}" | tr a-f A-F)" | bc | tr -d '\\\n')
      # the transaction that set the root, for looking it up
      tx=$(echo "$event" | jq -r .transactionHash)
      # the escrow's root against the published one
      compare "Merkle root" "$escrow_root" "the escrow's root() on $ETH_RPC" "$(jq -r .root published/root.json)" "published/root.json"
      # the root the RootSet event recorded against the escrow's
      compare "" "$event_root" "its RootSet event" "$escrow_root" "the escrow's root()"
      # the total the root was set with against the published one
      compare "total" "$event_total" "its RootSet event" "$(jq -r .total published/root.json)" "published/root.json"
      # the account that set the root against the timelock (lower case on both sides)
      compare "set by" "$sender" "its RootSet event" "$(echo "$TIMELOCK" | tr A-F a-f)" "the timelock"
      # where to look these up yourself
      echo "  check it yourself: $ETHERSCAN/tx/$tx is the transaction that set the root; $ETHERSCAN/address/$ESCROW#readProxyContract shows root"
    fi
    # the verdict
    verdict "$before" "the escrow holds the published Merkle root, set by the timelock with the published total."
  fi
fi

# the overall result: no failed check, or how many
if [ "$FAILED" = 0 ] && [ "$NOT_SET" = 1 ]; then
  # all passed, but step 5 had no root to check
  printf '\nAll checks passed (steps %s), except that the escrow'"'"'s root is not set yet.\n' "$STEPS"
  # exit code 2 for scripts that run this one: no failure, but step 5 is still to be done
  exit 2
elif [ "$FAILED" = 0 ]; then
  # all passed
  printf '\nAll checks passed (steps %s).\n' "$STEPS"
else
  # some failed
  printf '\n%s checks FAILED (steps %s).\n' "$FAILED" "$STEPS"
  # a non-zero exit code for scripts that run this one
  exit 1
fi
