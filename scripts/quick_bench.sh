#!/usr/bin/env bash
# Prints the best (minimum) warm sample in ns for a list of workloads on one or more
# guillotine-swift-bench binaries. The minimum is robust against scheduling noise.
# usage: quick_bench.sh "<workload names>" <bin> [<bin>...]
set -euo pipefail
names="$1"; shift
for name in $names; do
  line="$name"
  for bin in "$@"; do
    best=""
    for round in 1 2 3; do
      ns=$("$bin" --workload /tmp/workloads/$name.json --engine "${ENGINE:-guillotine-swift}" --mode "${MODE:-warm}" --warmup 20 --min-samples 30 --max-samples 100 --target-ms 200 | python3 -c 'import sys,json; d=json.loads(sys.stdin.read()); print(int(d.get("min_ns",-1)) if d.get("status")=="ok" else -1)')
      if [ -z "$best" ] || [ "$ns" -lt "$best" ]; then best=$ns; fi
    done
    line="$line $best"
  done
  echo "$line"
done
