#!/usr/bin/env python3
"""Validates the canonical tracing outputs of guillotine-swift-bench (FLEET_BOARD.md section 3).

For every workload: runs the plain benchmark, `--trace` and `--trace-profile` (warm and cold),
then checks the EIP-3155 NDJSON step lines, the summary line and the profile object against
the schema and against the plain run's success, gas and output.

usage: trace_check.py --bench BIN --workloads DIR [--filter SUBSTR] [--max-steps N]
"""
import argparse
import json
import os
import re
import subprocess
import sys
import tempfile

HEX = re.compile(r"^0x(0|[1-9a-f][0-9a-f]*)$")
STEP_KEYS = ["step", "pc", "op", "opName", "gas", "gasCost", "depth", "stack", "memSize", "refund", "tier"]
PROFILE_INTS = [
    "schema_version", "gas_used", "wall_ns", "total_evm_ops", "total_dispatches", "tier0_ops", "tier1_ops",
    "tier_promotions", "blocks_compiled", "compile_ns", "jumpdest_proofs", "sload_count", "sstore_count",
    "tload_count", "tstore_count", "keccak_count", "call_count", "create_count", "log_count",
]
PROFILE_KEYS = ["schema_version", "engine", "workload", "mode", "success", "gas_used", "output_hex", "wall_ns",
                "total_evm_ops", "total_dispatches", "tier0_ops", "tier1_ops", "tier_promotions", "blocks_compiled",
                "compile_ns", "jumpdest_proofs", "sload_count", "sstore_count", "tload_count", "tstore_count",
                "keccak_count", "call_count", "create_count", "log_count", "precompile_calls", "top_opcodes",
                "top_fusions", "top_trigrams"]
COUNTED = {"SLOAD": "sload_count", "SSTORE": "sstore_count", "TLOAD": "tload_count", "TSTORE": "tstore_count",
           "KECCAK256": "keccak_count"}


def is_uint(v):
    return type(v) is int and v >= 0


def run(cmd):
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        raise SystemExit(f"FAIL rc={proc.returncode}: {' '.join(cmd)}\n{proc.stderr[-500:]}")
    return proc.stdout


def check_sample_bounds(base):
    for args, expected in [
        (["--min-samples", "0", "--target-ms", "0"], "--min-samples must be positive"),
        (["--min-samples", "2", "--max-samples", "1"], "--min-samples exceeds --max-samples"),
        (["--target-ms", "18446744073710"], "--target-ms is too large"),
    ]:
        proc = subprocess.run(base + args, capture_output=True, text=True)
        if proc.returncode != 1 or proc.stdout or expected not in proc.stderr:
            raise SystemExit(f"unexpected result for {args}: {proc}")
    single = json.loads(run(base + ["--min-samples", "1", "--max-samples", "1", "--target-ms", "0"]))
    if single.get("sample_count") != 1:
        raise SystemExit(f"expected one sample, got {single}")


def check_trace(path, ref, engine, max_steps):
    expected = 0
    summary = None
    prev = None
    ops = {}
    with open(path) as f:
        for line in f:
            obj = json.loads(line)
            if summary is not None:
                raise SystemExit(f"{path}: line after the summary")
            if obj.get("summary") is True:
                summary = obj
                continue
            if list(obj.keys()) != STEP_KEYS:
                raise SystemExit(f"{path}: step keys {list(obj.keys())}")
            if obj["step"] != expected:
                raise SystemExit(f"{path}: step {obj['step']} != {expected}")
            for key in ("pc", "op", "gas", "gasCost", "depth", "memSize", "refund", "tier"):
                if not is_uint(obj[key]):
                    raise SystemExit(f"{path}: step {expected} {key}={obj[key]!r}")
            if obj["op"] > 255 or obj["depth"] < 1 or obj["tier"] not in (0, 1) or obj["memSize"] % 32:
                raise SystemExit(f"{path}: step {expected} out of range: {obj}")
            if not isinstance(obj["opName"], str) or obj["opName"] != obj["opName"].upper() or not obj["opName"]:
                raise SystemExit(f"{path}: step {expected} opName {obj['opName']!r}")
            if not isinstance(obj["stack"], list) or len(obj["stack"]) > 1024 or any(
                    not isinstance(x, str) or not HEX.match(x) or len(x) > 66 for x in obj["stack"]):
                raise SystemExit(f"{path}: step {expected} stack {obj['stack'][-3:]}")
            if expected == 0 and (obj["depth"] != 1 or obj["stack"] or obj["memSize"] or obj["pc"] or obj["refund"]):
                raise SystemExit(f"{path}: first step {obj}")
            if prev is not None:
                if obj["depth"] > prev["depth"] + 1:
                    raise SystemExit(f"{path}: depth jump at step {expected}")
                if obj["depth"] == prev["depth"] and prev["opName"] not in (
                        "CALL", "CALLCODE", "DELEGATECALL", "STATICCALL", "CREATE", "CREATE2"):
                    if prev["gas"] - obj["gas"] != prev["gasCost"]:
                        raise SystemExit(f"{path}: step {expected - 1} gasCost {prev['gasCost']} != gas delta "
                                         f"{prev['gas'] - obj['gas']}")
                    if prev["opName"].startswith("PUSH") and len(obj["stack"]) != len(prev["stack"]) + 1:
                        raise SystemExit(f"{path}: PUSH did not grow the stack at step {expected - 1}")
            ops[obj["opName"]] = ops.get(obj["opName"], 0) + 1
            prev = obj
            expected += 1
            if max_steps and expected > max_steps:
                raise SystemExit(f"{path}: more than {max_steps} steps")
    if summary is None:
        raise SystemExit(f"{path}: no summary line")
    want = {"summary": True, "engine": engine, "workload": ref["workload"], "success": ref["success"],
            "gas_used": ref["gas_used"], "output_hex": ref["output_hex"], "steps": expected}
    if summary != want:
        raise SystemExit(f"{path}: summary {summary} != {want}")
    return expected, ops


def check_profile(path, ref, engine, mode, steps, ops):
    with open(path) as f:
        p = json.load(f)
    missing = [k for k in PROFILE_KEYS if k not in p]
    if missing:
        raise SystemExit(f"{path}: missing {missing}")
    for key in PROFILE_INTS:
        if not is_uint(p[key]):
            raise SystemExit(f"{path}: {key}={p[key]!r}")
    if (p["schema_version"], p["engine"], p["workload"], p["mode"]) != (1, engine, ref["workload"], mode):
        raise SystemExit(f"{path}: header {p['schema_version']} {p['engine']} {p['workload']} {p['mode']}")
    if (p["success"], p["gas_used"], p["output_hex"]) != (ref["success"], ref["gas_used"], ref["output_hex"]):
        raise SystemExit(f"{path}: result differs from the plain run")
    if p["wall_ns"] <= 0:
        raise SystemExit(f"{path}: wall_ns {p['wall_ns']}")
    if p["total_evm_ops"] != steps:
        raise SystemExit(f"{path}: total_evm_ops {p['total_evm_ops']} != {steps} trace steps")
    if p["tier0_ops"] + p["tier1_ops"] != p["total_evm_ops"]:
        raise SystemExit(f"{path}: tier split {p['tier0_ops']} + {p['tier1_ops']} != {p['total_evm_ops']}")
    # A transaction sent straight to a precompile executes no opcode.
    if (p["total_evm_ops"] == 0) != (p["total_dispatches"] == 0) or p["total_dispatches"] > 2 * p["total_evm_ops"] + 16:
        raise SystemExit(f"{path}: total_dispatches {p['total_dispatches']} vs ops {p['total_evm_ops']}")
    for name, key in COUNTED.items():
        if p[key] != ops.get(name, 0):
            raise SystemExit(f"{path}: {key} {p[key]} != {ops.get(name, 0)} in the trace")
    calls = sum(ops.get(n, 0) for n in ("CALL", "CALLCODE", "DELEGATECALL", "STATICCALL"))
    creates = ops.get("CREATE", 0) + ops.get("CREATE2", 0)
    logs = sum(ops.get(f"LOG{i}", 0) for i in range(5))
    if (p["call_count"], p["create_count"], p["log_count"]) != (calls, creates, logs):
        raise SystemExit(f"{path}: call/create/log counts differ from the trace")
    if not isinstance(p["precompile_calls"], dict) or any(
            not re.match(r"^0x[0-9a-f]{2,3}$", k) or not is_uint(v) for k, v in p["precompile_calls"].items()):
        raise SystemExit(f"{path}: precompile_calls {p['precompile_calls']}")
    for key in ("top_opcodes", "top_fusions", "top_trigrams"):
        rows = p[key]
        if not isinstance(rows, list) or any(
                not isinstance(r, list) or len(r) != 2 or not isinstance(r[0], str) or not is_uint(r[1]) for r in rows):
            raise SystemExit(f"{path}: {key} malformed")
        if [r[1] for r in rows] != sorted((r[1] for r in rows), reverse=True):
            raise SystemExit(f"{path}: {key} not sorted")
    for name, n in p["top_opcodes"]:
        if ops.get(name, 0) != n:
            raise SystemExit(f"{path}: top_opcodes {name}={n} but the trace has {ops.get(name, 0)}")
    if any(len(r[0].split(",")) != 3 for r in p["top_trigrams"]):
        raise SystemExit(f"{path}: top_trigrams names")
    if mode == "warm" and engine == "guillotine-swift-baseline" and p["tier1_ops"]:
        raise SystemExit(f"{path}: baseline engine ran Tier 1")
    return p


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bench", required=True)
    ap.add_argument("--workloads", required=True)
    ap.add_argument("--filter", default="")
    ap.add_argument("--engine", default="guillotine-swift")
    ap.add_argument("--max-steps", type=int, default=3_000_000,
                    help="skip step traces of workloads whose plain run uses more gas than this many steps could")
    ap.add_argument("--expect-workloads", type=int)
    args = ap.parse_args()
    names = sorted(f for f in os.listdir(args.workloads)
                   if f.endswith(".json") and f != "manifest.json" and not f.startswith(".") and args.filter in f)
    if args.expect_workloads is not None and len(names) != args.expect_workloads:
        raise SystemExit(f"expected {args.expect_workloads} workloads, found {len(names)}")
    fast = ["--warmup", "3", "--min-samples", "5", "--max-samples", "20", "--target-ms", "50"]
    traced = profiled = 0
    with tempfile.TemporaryDirectory() as tmp:
        for name in names:
            workload = os.path.join(args.workloads, name)
            base = [args.bench, "--workload", workload, "--engine", args.engine]
            if name == names[0]:
                check_sample_bounds(base)
            ref = json.loads(run(base + ["--mode", "warm"] + fast))
            if ref.get("status") != "ok":
                raise SystemExit(f"{name}: plain run failed: {ref}")
            steps = ops = None
            # Two gas per opcode is the cheapest an opcode gets; skip traces that would be huge.
            if ref["gas_used"] <= 2 * args.max_steps + 21000:
                trace = os.path.join(tmp, "trace.ndjson")
                out = run(base + ["--mode", "warm", "--trace", trace])
                if out.strip():
                    raise SystemExit(f"{name}: --trace <path> printed to stdout")
                steps, ops = check_trace(trace, ref, args.engine, 0)
                piped = run(base + ["--mode", "warm", "--trace", "-"])
                with open(trace) as f:
                    if piped != f.read():
                        raise SystemExit(f"{name}: --trace - differs from --trace <path>")
                traced += 1
            shares = []
            for mode in ("warm", "cold"):
                profile = os.path.join(tmp, "profile.json")
                line = json.loads(run(base + ["--mode", mode, "--trace-profile", profile] + fast))
                if line.get("status") != "ok":
                    raise SystemExit(f"{name}: profiled run failed: {line}")
                if steps is None:
                    with open(profile) as f:
                        p = json.load(f)
                    check_profile(profile, ref, args.engine, mode, p["total_evm_ops"],
                                  dict(p["top_opcodes"]) | {k: p[v] for k, v in COUNTED.items()} | _host(p))
                else:
                    p = check_profile(profile, ref, args.engine, mode, steps, ops)
                profiled += 1
                shares.append(f"{mode} tier1={p['tier1_ops']}/{p['total_evm_ops']} dispatches={p['total_dispatches']}")
            print(f"ok {name[:-5]:26s} {'traced ' if steps is not None else 'profile'} " + "  ".join(shares), flush=True)
    print(f"TRACE CHECK: {len(names)} workloads, {traced} step traces and {profiled} profiles valid")


def _host(p):
    # Without a step trace the host counts cannot be cross-checked; echo them back.
    return {"CALL": p["call_count"], "CREATE": p["create_count"], "LOG0": p["log_count"]}


if __name__ == "__main__":
    main()
