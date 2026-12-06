#!/usr/bin/env bash
# Native macOS (Apple Silicon / Darwin ARM64) benchmark harness for guillotine-swift.
# Benchmarks for the Swift EVM focus exclusively on macOS.
#
# Usage:
#   ./scripts/bench_macos.sh [--rounds N] [--workloads DIR] [--zig BIN] [--json OUT]
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "guillotine-swift benchmarks focus exclusively on macOS (detected $(uname -s))." >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export EVM_DEPS="${EVM_DEPS:-$HOME/.cache/guillotine-swift/evm-deps-macos}"
export CEVM_KZG_TRUSTED_SETUP="${CEVM_KZG_TRUSTED_SETUP:-$EVM_DEPS/trusted_setup.txt}"
SCRATCH_DIR="${SWIFT_BENCH_SCRATCH:-/tmp/guillotine-swift-macos-build}"

ROUNDS=3
WORKLOADS="${WORKLOADS:-/Users/williamcory/Guillotine/bench/compare/workloads}"
ZIG_BIN="${ZIG_BIN:-/Users/williamcory/Guillotine/zig-out/bin/guillotine-compare}"
JSON_OUT=""
FILTER=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rounds) ROUNDS="$2"; shift 2 ;;
    --workloads) WORKLOADS="$2"; shift 2 ;;
    --zig) ZIG_BIN="$2"; shift 2 ;;
    --json) JSON_OUT="$2"; shift 2 ;;
    --filter) FILTER="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

bash "$REPO_ROOT/scripts/build_macos_deps.sh"

echo "==> Building guillotine-swift release binaries natively on macOS ($(uname -m))"
cd "$REPO_ROOT"
swift build -c release --scratch-path "$SCRATCH_DIR" --product guillotine-swift-bench

echo "==> Running native macOS Swift release unit tests"
swift test -c release --scratch-path "$SCRATCH_DIR"

SWIFT_BIN="$SCRATCH_DIR/release/guillotine-swift-bench"
if [[ ! -x "$ZIG_BIN" ]]; then
  echo "Missing macOS Zig guillotine-compare binary at $ZIG_BIN." >&2
  echo "Build it in Guillotine with: zig build bench-compare-build -Doptimize=ReleaseFast -Dcpu=native" >&2
  exit 1
fi

echo "==> Host: $(sysctl -n machdep.cpu.brand_string) ($(sysctl -n hw.ncpu) cores), macOS $(sw_vers -productVersion), $(swift --version | head -n 1)"
echo "==> Running $ROUNDS interleaved macOS rounds across 45 workloads (warm + cold, 0-diff parity)"

ARGS=(
  "$REPO_ROOT/scripts/bench_compare.py"
  --workloads "$WORKLOADS"
  --swift "$SWIFT_BIN"
  --zig "$ZIG_BIN"
  --modes warm,cold
  --rounds "$ROUNDS"
)
if [[ -n "$FILTER" ]]; then
  ARGS+=(--filter "$FILTER")
else
  ARGS+=(--expect-workloads 45)
fi
if [[ -n "$JSON_OUT" ]]; then
  ARGS+=(--json "$JSON_OUT")
fi
python3 "${ARGS[@]}"
