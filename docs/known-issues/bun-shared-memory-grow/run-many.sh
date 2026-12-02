#!/bin/bash
# usage: ./run-many.sh RUNS [bun-executable]   - runs repro.mjs RUNS times, counts crashes
RUNS=${1:-20}; BUN=${2:-bun}
DIR=$(cd "$(dirname "$0")" && pwd)
export ROUNDS=${ROUNDS:-100} INSTANCES=${INSTANCES:-20000}
crashes=0
for i in $(seq 1 "$RUNS"); do
  out=$("$BUN" "$DIR/repro.mjs" 2>&1); rc=$?
  if [ $rc -ge 128 ] || grep -q "Bun has crashed" <<<"$out"; then
    crashes=$((crashes + 1))
    grep -E "^panic|bun.report" <<<"$out"
  fi
done
echo "runs=$RUNS crashes=$crashes ($("$BUN" --version), BUN_OPTIONS=${BUN_OPTIONS:-})"
