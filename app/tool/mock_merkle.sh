#!/usr/bin/env bash
# Writes the Merkle files of the mock anvil list (tool/anvil.csv) into app/merkle, where the app bundles them, and
# prints the root and total to set on a test escrow (or use app/merkle/root.json with scripts/governance.sh).
#   app/tool/mock_merkle.sh            # LIST=<other.csv> to bundle another list, COMPONENTS=<components.tsv> for its
#                                      # breakdowns, e.g. the Sepolia test accounts (tool/testing/accounts.py --out)
#   TESTING=1 app/tool/mock_merkle.sh  # appends the Sepolia test accounts (tool/testing/accounts.tsv) to a list:
#                                      # to LIST [COMPONENTS] if set, otherwise to the list already in app/merkle
#                                      # (its shards and components, e.g. generated off-line), replacing its entries
#                                      # that are test accounts, so running it again changes nothing (a LIST that
#                                      # already holds one is refused as a duplicate)
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
APP=$(dirname "$HERE")
SNAPSHOT=$(dirname "$APP")/snapshot
if [ -n "${TESTING:-}" ]; then
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  if [ -n "${LIST:-}" ]; then
    base=(--base-list "$LIST" ${COMPONENTS:+--base-components "$COMPONENTS"})
  else
    [ -z "${COMPONENTS:-}" ] || { echo "COMPONENTS needs LIST" >&2; exit 1; }
    base=(--base-merkle "$APP/merkle")
  fi
  python3 "$HERE/testing/accounts.py" --out "$tmp" "${base[@]}"
  LIST=$tmp/testing.csv
  COMPONENTS=$tmp/components.tsv
fi
LIST=${LIST:-$HERE/anvil.csv}
(cd "$SNAPSHOT" && cargo build --release --locked -q)
"$SNAPSHOT/target/release/zil-snapshot" merkle "$LIST" "$APP/merkle" ${COMPONENTS:+--components "$COMPONENTS"}
# the new root and totals, from the root.json just written (set the root on the escrow with this file)
python3 - "$APP/merkle/root.json" <<'PY'
import json, sys
from decimal import Decimal
r = json.load(open(sys.argv[1]))
total = int(r["total"])
print(f"""Merkle root  {r['root']}
entries      {r['entries']}
total        {Decimal(total) / 10**18} ZIL ({total} wei)
-> {sys.argv[1]}""")
PY
