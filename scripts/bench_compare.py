#!/usr/bin/env python3
"""Cross-EVM parity and timing: guillotine-swift-bench vs the Zig guillotine-compare binary.

Runs every workload in a directory on both engines, requires identical success, gas_used and
output_hex (0 tolerance), and prints a Markdown table of median times.

usage: bench_compare.py --workloads DIR --swift BIN --zig BIN [--modes warm,cold]
                        [--engines guillotine-swift,...] [--filter SUBSTR] [--json OUT]
"""
import argparse
import json
import math
import os
import subprocess
import sys


def run(binary, workload, engine, mode, args):
    cmd = [binary, "--workload", workload, "--engine", engine, "--mode", mode,
           "--warmup", str(args.warmup), "--min-samples", str(args.min_samples),
           "--max-samples", str(args.max_samples), "--target-ms", str(args.target_ms)]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    line = proc.stdout.strip()
    try:
        result = json.loads(line)
        if proc.returncode or not isinstance(result, dict):
            return {"status": "failed", "reason": (proc.stderr or line)[-300:], "exit": proc.returncode}
        count = result.get("sample_count" if engine == "guillotine" else "samples")
        if (result.get("status") != "ok"
                or type(count) is not int or not args.min_samples <= count <= args.max_samples
                or not isinstance(result.get("workload"), str) or not result["workload"]
                or not isinstance(result.get("hardfork"), str) or not result["hardfork"]
                or result.get("engine") != engine or result.get("mode") != mode
                or result.get("success") is not True or type(result.get("gas_used")) is not int
                or not isinstance(result.get("output_hex"), str)
                or type(result.get("median_ns")) not in (float, int)
                or not 0 < result["median_ns"] < math.inf):
            return {"status": "failed", "reason": (proc.stderr or line)[-300:], "exit": proc.returncode}
        return result
    except json.JSONDecodeError:
        return {"status": "crashed", "reason": (proc.stderr or line)[-300:], "exit": proc.returncode}


def geomean(values):
    return math.exp(sum(math.log(v) for v in values) / len(values)) if values else float("nan")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--workloads", required=True)
    p.add_argument("--swift", required=True)
    p.add_argument("--zig", required=True)
    p.add_argument("--before", help="also compare a prior Swift binary under the same conditions")
    p.add_argument("--modes", default="warm,cold")
    p.add_argument("--engines", default="guillotine-swift")
    p.add_argument("--filter", default="")
    p.add_argument("--json", default="")
    p.add_argument("--warmup", type=int, default=20)
    p.add_argument("--min-samples", type=int, default=15)
    p.add_argument("--max-samples", type=int, default=200)
    p.add_argument("--target-ms", type=int, default=1500)
    p.add_argument("--rounds", type=int, default=1)
    p.add_argument("--expect-workloads", type=int)
    args = p.parse_args()

    names = sorted(f[:-5] for f in os.listdir(args.workloads)
                   if f.endswith(".json") and f != "manifest.json" and not f.startswith("."))
    names = [n for n in names if args.filter in n]
    if not names or (args.expect_workloads is not None and len(names) != args.expect_workloads):
        p.error(f"unexpected workload count {len(names)}")
    if args.rounds < 1:
        p.error("--rounds must be positive")
    engines = args.engines.split(",")
    allowed = {"guillotine-swift", "guillotine-swift-baseline", "guillotine-swift-fused"}
    if not set(engines) <= allowed or len(engines) != len(set(engines)):
        p.error("--engines must select distinct Swift engines: " + ", ".join(sorted(allowed)))
    if not 0 < args.min_samples <= args.max_samples or args.warmup < 0 or args.target_ms < 0:
        p.error("require 0 < min-samples <= max-samples and nonnegative warmup and target-ms")
    binaries = {engine: (args.swift, engine) for engine in engines}
    if args.before:
        engines.append("before")
        binaries["before"] = (args.before, "guillotine-swift")
    rows = []
    mismatches = 0
    for rep in range(args.rounds):
        print(f"Round {rep + 1}/{args.rounds}")
        previous = mismatches
        for mode in args.modes.split(","):
            ratios = {e: [] for e in engines}
            print(f"\n### {mode} ({len(names)} workloads)\n")
            header = "| workload | gas_used | parity | zig ns |" + "".join(f" {e} ns | vs zig |" for e in engines)
            print(header)
            print("|---|---:|---|---:|" + "---:|---:|" * len(engines))
            for index, name in enumerate(names):
                path = os.path.join(args.workloads, name + ".json")
                # Keep each comparison adjacent and counterbalance engine order.
                jobs = [("guillotine", (args.zig, "guillotine")), *binaries.items()]
                if (index + rep) % 2:
                    jobs.reverse()
                results = {key: run(binary, path, engine, mode, args) for key, (binary, engine) in jobs}
                zig = results["guillotine"]
                cells = []
                parity = "ok"
                for engine in engines:
                    swift = results[engine]
                    same = (zig.get("status") == "ok" and swift.get("status") == "ok"
                            and zig["workload"] == swift["workload"] and zig["hardfork"] == swift["hardfork"]
                            and zig["success"] == swift["success"]
                            and zig.get("gas_used") == swift.get("gas_used")
                            and zig.get("output_hex") == swift.get("output_hex"))
                    if not same:
                        parity = "MISMATCH"
                        mismatches += 1
                        detail = {k: (str(v)[:80]) for k, v in swift.items() if k in ("status", "gas_used", "reason", "exit")}
                        print(f"<!-- {name} {mode} {engine}: zig gas={zig.get('gas_used')} status={zig.get('status')} swift={detail} -->")
                        cells.append(" - | - |")
                    else:
                        ratio = swift["median_ns"] / zig["median_ns"] if zig["median_ns"] else float("nan")
                        ratios[engine].append(ratio)
                        cells.append(f" {swift['median_ns']:.0f} | {ratio:.2f}x |")
                    rows.append({"round": rep + 1, "workload": name, "mode": mode, "engine": engine, "parity": same,
                                 "gas_used": zig.get("gas_used"), "zig_median_ns": zig.get("median_ns"),
                                 "swift_median_ns": swift.get("median_ns")})
                print(f"| {name} | {zig.get('gas_used')} | {parity} | {zig.get('median_ns', 0):.0f} |" + "".join(cells))
                sys.stdout.flush()
            for engine in engines:
                if len(ratios[engine]) != len(names):
                    continue
                print(f"\ngeomean {engine} / zig ({mode}): {geomean(ratios[engine]):.3f}x over {len(ratios[engine])} workloads")
        print(f"ROUND SUMMARY: round={rep + 1} pairs={len(rows) // ((rep + 1) * len(engines))} comparisons={len(rows) // (rep + 1)} mismatches={mismatches - previous}")
    print(f"\nPARITY SUMMARY: workloads={len(names)} mismatches={mismatches}")
    if args.json:
        with open(args.json, "w") as out:
            json.dump(rows, out)
    sys.exit(1 if mismatches else 0)


if __name__ == "__main__":
    main()
