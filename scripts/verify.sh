#!/usr/bin/env bash
# Inside a clean cf_run.sh container with NEED_EEST=1 NEED_BENCH=1.
set -euo pipefail
swift --version
sha256sum /tmp/bins/guillotine-compare /opt/evm-deps/trusted_setup.txt
swift build -c release
swift test
python3 - <<'PY'
from collections import Counter
import json, os
from pathlib import Path

counts = Counter()
for path in Path(os.environ["EEST_DIR"]).rglob("*.json"):
    for test in json.loads(path.read_bytes()).values():
        for fork, posts in test["post"].items():
            counts[fork] += len(posts)
print("Fixture inventory", counts)
if sum(counts.values()) != 83559 or counts["Amsterdam"] != 16907:
    raise SystemExit("unexpected EEST v21.0.3 inventory")
for path in Path("/tmp/workloads").glob("*.json"):
    if path.name == "manifest.json" or path.name.startswith("."):
        continue
    tx = json.loads(path.read_bytes())["tx"]
    if tx.get("access_list"):
        raise SystemExit(f"{path} uses access lists unsupported by the Zig runner")
PY
for tier in adaptive baseline fused; do
    .build/release/guillotine-swift-eest --dir "$EEST_DIR" --threads 4 --tier "$tier" | tee "/tmp/$tier.log"
    grep -qx 'EEST SUMMARY: passed=66652 failed=0 total=66652' "/tmp/$tier.log"
    grep -q '^files=10693 skipped_unsupported_forks=16907 ' "/tmp/$tier.log"
done
python3 scripts/trace_check.py --bench .build/release/guillotine-swift-bench --workloads /tmp/workloads --expect-workloads 45
python3 scripts/bench_compare.py --workloads /tmp/workloads --swift .build/release/guillotine-swift-bench \
    --zig /tmp/bins/guillotine-compare --rounds 3 --expect-workloads 45 --json /tmp/comparison.json "$@"
