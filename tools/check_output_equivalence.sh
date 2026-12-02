#!/usr/bin/env sh
# Compare an archived baseline with the working tree using one shared harness.
# Usage: tools/check_output_equivalence.sh <lua50> <baseline-ref> <scratch-dir> [seconds]
set -eu
lua=$1
baseline=$2
scratch=$3
seconds=${4:-600}
mkdir -p "$scratch/baseline"
git archive "$baseline" | tar -x -C "$scratch/baseline"
for mode in full nopos superwow mismatch; do
    for seed in 12345 777 42; do
        stem="$scratch/$mode-$seed"
        TZ=UTC "$lua" tests/output_harness.lua "$scratch/baseline" "$stem.before" "$seed" "$seconds" "$mode" 2> "$stem.before.stats"
        TZ=UTC "$lua" tests/output_harness.lua . "$stem.after" "$seed" "$seconds" "$mode" 2> "$stem.after.stats"
        cmp "$stem.before" "$stem.after"
        echo "PASS $mode seed=$seed seconds=$seconds ($(wc -c < "$stem.after") bytes)"
    done
done
