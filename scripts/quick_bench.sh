#!/usr/bin/env bash
# Prints warm median ns for a list of workloads on one or more guillotine-swift-bench binaries.
# usage: quick_bench.sh "<workload names>" <bin> [<bin>...]
set -euo pipefail
names="$1"; shift
for name in $names; do
  line="$name"
  for bin in "$@"; do
    ns=$("$bin" --workload /tmp/workloads/$name.json --engine guillotine-swift --mode warm --warmup 10 --min-samples 15 --max-samples 60 --target-ms 300 | python3 -c 'import sys,json; d=json.loads(sys.stdin.read()); print(int(d.get("median_ns",-1)) if d.get("status")=="ok" else d.get("reason"))')
    line="$line $ns"
  done
  echo "$line"
done
