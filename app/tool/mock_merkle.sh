#!/usr/bin/env bash
# Writes the Merkle files of the mock anvil list (tool/anvil.csv) into app/merkle, where the app bundles them, and
# prints the root and total to set on a test escrow (or use app/merkle/root.json with scripts/governance.sh).
#   app/tool/mock_merkle.sh            # LIST=<other.csv> to bundle another list, COMPONENTS=<components.tsv> for its
#                                      # breakdowns, e.g. the Sepolia test accounts (tool/testing/accounts.py --out)
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
APP=$(dirname "$HERE")
SNAPSHOT=$(dirname "$APP")/snapshot
LIST=${LIST:-$HERE/anvil.csv}
(cd "$SNAPSHOT" && cargo build --release --locked -q)
"$SNAPSHOT/target/release/zil-snapshot" merkle "$LIST" "$APP/merkle" ${COMPONENTS:+--components "$COMPONENTS"}
