#!/usr/bin/env bash
# Compiles the migration list (out/snapshot.csv) offline from Zilliqa 2 data; see README.md.
#   - CHECKPOINT_FILE (required): the Zilliqa 2 checkpoint file (or zil-state-export file) whose state is the snapshot state
#   - SNAPSHOT_BLOCK (required): the block whose state it holds, the checkpoint's block minus 3600 (an export: its block)
#   - STAKED_ZILS_FILE (required): zq2's blocked_recipients/staked_zils_001.bin (SHA-256 checked)
#   - DB (required): a zq2 node's db.sqlite3, holding the canonical blocks from 4,770,088 through the snapshot block
#     (read-only)
# Outputs stay in out/ and are reused by later runs of the same checkpoint; FORCE=1 compiles again, scanning the logs
# again unless REUSE_LOGS=1 (which uses the log files in out/). Prints the SHA-256 of the list and the checkpoint's
# record (out/CHECKPOINT: the file, its SHA-256, its checked state root, and whether accounts.tsv was decoded from
# it), to publish together.
set -euo pipefail
: "${CHECKPOINT_FILE:?CHECKPOINT_FILE is required: the Zilliqa 2 checkpoint file (or zil-state-export file) whose state is the snapshot state}"
: "${SNAPSHOT_BLOCK:?SNAPSHOT_BLOCK is required: the block whose state CHECKPOINT_FILE holds (a checkpoint <N>.ckpt: N - 3600; a zil-state-export file: its exported block)}"
: "${STAKED_ZILS_FILE:?STAKED_ZILS_FILE is required: blocked_recipients/staked_zils_001.bin of the zq2 repository (README.md)}"
: "${DB:?DB is required: the db.sqlite3 of a zq2 node, holding the canonical blocks from 4,770,088 through the snapshot block}"
# absolute paths, as the script runs in its own directory
[[ "$CHECKPOINT_FILE" = /* ]] || CHECKPOINT_FILE=$PWD/$CHECKPOINT_FILE
[[ "$STAKED_ZILS_FILE" = /* ]] || STAKED_ZILS_FILE=$PWD/$STAKED_ZILS_FILE
[[ "$DB" = /* ]] || DB=$PWD/$DB
export CHECKPOINT_FILE SNAPSHOT_BLOCK STAKED_ZILS_FILE DB
cd "$(dirname "$0")"
if [ "${FORCE:-0}" != 1 ] && [ -f out/snapshot.csv ]; then
  # out/CHECKPOINT is "<file> <SHA-256> <state root> <decoded|external>": the file is everything before the last three
  # fields; a record without a checked state root counts as none
  record=$(cat out/CHECKPOINT 2>/dev/null || true)
  file="${record% * * *}" root=$(echo "$record" | awk '{print $(NF-1)}')
  [[ $record == *" decoded" && $root =~ ^0x[0-9a-f]{64}$ ]] || file="(no checked checkpoint)"
  recorded="$file $(cat out/SNAPSHOT_BLOCK 2>/dev/null || true)"
  [ "$recorded" = "$CHECKPOINT_FILE $SNAPSHOT_BLOCK" ] \
    || { echo "out/snapshot.csv is not from CHECKPOINT_FILE=$CHECKPOINT_FILE SNAPSHOT_BLOCK=$SNAPSHOT_BLOCK: out/CHECKPOINT and out/SNAPSHOT_BLOCK record '$recorded' (FORCE=1 compiles again)" >&2; exit 1; }
  echo "out/snapshot.csv exists for this checkpoint (FORCE=1 to recompile)"
  exit 0
fi
cargo build --release -q
ARGS=()
if [ "${REUSE_LOGS:-0}" = 1 ]; then
  ARGS=(--reuse-logs)
elif [ "${FORCE:-0}" = 1 ]; then
  rm -f out/logs_*
fi
rm -f out/snapshot.csv
target/release/zil-snapshot --out out "${ARGS[@]}" all
echo "sha256 $(sha256sum out/snapshot.csv | cut -d' ' -f1)  out/snapshot.csv"
echo "checkpoint $(cat out/CHECKPOINT)"
