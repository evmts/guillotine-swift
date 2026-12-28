# guillotine-swift

An Ethereum Virtual Machine interpreter in Swift 6, built on the architecture of the Zig [Guillotine](https://github.com/evmts/guillotine) EVM.

> [!IMPORTANT]
> **guillotine-swift passes 100% of the official Ethereum state tests**: 66,652 / 66,652 EEST `tests@v21.0.3` cases, Frontier through Osaka.
>
> This repository is primarily a cross-language testbed that helps improve the official Zig Guillotine EVM, [evmts/guillotine](https://github.com/evmts/guillotine). We may make an exception for Swift and maintain it as a first-class port. Anyone is welcome to fork it.

| | |
|---|---|
| Consensus | 66,652 / 66,652 EEST `tests@v21.0.3` state tests, Frontier to Osaka |
| Parity | 270 / 270 workload, mode and round pairs match native macOS ARM64 Zig on success, gas and output; 428 / 428 on `evm-hillclimb` |
| Speed (macOS Only) | Apple M3 Max (macOS 26.2, Swift 6.2.4 vs Zig 0.17.1 `ReleaseFast -Dcpu=native`): **0.972× warm** (faster on 20/45), **1.331× cold** (median of 3 round geomeans; lower = faster) |
| Tracing | `--trace` (EIP-3155 NDJSON) and `--trace-profile` (counters), no code on the timed path |

Benchmarks focus exclusively on **macOS (Apple Silicon / Darwin ARM64)**; live charts are published on [benchmarks.tevm.sh/#chains](https://benchmarks.tevm.sh/#chains). See [benchmarks and methodology](BENCHMARKS.md) and the [performance and safety review](PERF_REVIEW.md).

## Architecture

```
            transaction
                 |
        +--------v---------+        validation, intrinsic gas, EIP-7702,
        |  EVM.transact    |        fees, refunds, EIP-7623 floor
        +--------+---------+
                 |
        +--------v---------+        one loop for all call depths:
        |  frame driver    |        no native recursion
        +---+----------+---+
            |          |
   +--------v--+   +---v-----------+
   |  Tier 0   |-->|    Tier 1     |   promote: hot loop or hot contract
   | baseline  |<--|    fused      |   demote: cold block in a promoted frame
   +-----------+   +---------------+
            |          |
        +---v----------v---+
        |  State           |        flat slot table, undo log,
        +------------------+        epoch-tagged warm sets
```

**Tier 0 (cold baseline)** runs raw bytecode. One table lookup per opcode supplies static gas and stack bounds. Jump destinations are validated locally (step back to a byte that provably starts an instruction, decode forward), so a contract that runs once is never scanned in full.

**Tier 1 (fused dispatch schedule)** runs 16-byte dispatch items compiled from bytecode one basic-block unit at a time, only for code that executes:

- gas and stack bounds are checked once per basic block;
- `PUSH`+`JUMP`/`JUMPI` resolve to the address of the target block on their first taken execution;
- superinstructions fuse `PUSH`+`ADD/SUB/MUL/DIV/AND/OR/XOR/SHL/SHR`, `PUSH`+`MLOAD/MSTORE`, `ISZERO/EQ/LT/GT`+`PUSH`+`JUMPI`, `DUPn`+`ISZERO`+`PUSH`+`JUMPI`, `DUPn`+op, `SWAP1`+op, `PUSH`+`SWAP1`+`SUB/DIV`, `DUP2`+`MSTORE`, `SWAPn`+`POP`, `DUP`+`DUP`, `SWAP`+`SWAP`, `PUSH`+`PUSH`, the 160-bit address mask, and runs of `POP`;
- indexed loads, signed shifts, paired DUP comparisons, and DUP1/SWAP2 arithmetic have dedicated handlers. The loop caches the top word in a local variable.

**Adaptive policy.** Code starts on Tier 0. A frame moves to Tier 1 mid-run on the 65th backward jump (on-stack replacement), and a contract starts on Tier 1 after 65 baseline frame entries with the default settings. A frame promoted for a loop returns to Tier 0 when it reaches a block that has not been seen before, so cold code is not compiled.

**Hot path.** The interpreter loops access a plain-data `Frame` through a raw pointer. Arithmetic handlers operate on values. Compilation, host calls, memory growth and crypto can allocate or perform reference counting. `UInt256` is a `@frozen` struct of four 64-bit limbs. Stacks and memory are per-depth slabs that are reused across calls.

**State.** Accounts live in an open-addressing table. Storage slots live in a dense array behind a bucket table and a 64-line direct-mapped memo. Every change appends to a flat undo log that refers to slots by index. Logs are RLP-encoded into one buffer as they are emitted. Warm addresses, warm slots, touched accounts and transient storage carry a transaction epoch, so starting a transaction resets them by incrementing a counter.

**Precompiles.** `0x01` to `0x11` and `0x100` (P256VERIFY) are implemented in C (`Sources/CEvmDeps`) over libsecp256k1, blst, mcl, GMP and OpenSSL.

## Layout

| Path | Contents |
|---|---|
| `Sources/GuillotineEVM` | `UInt256`, `State`, Tier 0 and Tier 1 interpreters, host operations, transaction processing, RLP, trie, execution probe |
| `Sources/CEvmDeps` | C interop: Keccak-256, precompiles, 256-bit division, JSON |
| `Sources/guillotine-swift-eest` | Parallel EEST state-test runner |
| `Sources/guillotine-swift-bench` | Cross-EVM benchmark CLI |
| `scripts/build_macos_deps.sh` | Builds static macOS ARM64 C crypto deps (`libblst`, `libsecp256k1`, `libmcl`, `libyyjson`) into `$HOME/.cache/guillotine-swift/evm-deps-macos` |
| `scripts/bench_macos.sh` | Native macOS Apple Silicon 45-workload benchmark & parity runner against macOS ARM64 Zig |
| `scripts/cf_run.sh` | Runs Linux CI and full 66,652-case EEST runs in a Cloudflare Container |
| `scripts/bench_compare.py` | Parity and timing against the Zig `guillotine-compare` binary |
| `scripts/trace_check.py` | Schema and consistency checks of `--trace` and `--trace-profile` output |

## Build, test and benchmark (macOS)

Benchmarks focus exclusively on **macOS (Apple Silicon / Darwin ARM64)**. Build the static C crypto dependencies once and run release tests plus three interleaved 45-workload rounds locally:

```sh
./scripts/build_macos_deps.sh
./scripts/bench_macos.sh --rounds 3 \
  --zig /path/to/guillotine-compare \
  --workloads /path/to/Guillotine/bench/compare/workloads
```

Linux Cloudflare Containers remain available for CI and full 66,652-case EEST verification:

```sh
./scripts/cf_run.sh "swift build -c release && swift test"
```

When a Swift, native dependency or state fixture archive is missing, Cloudflare
uses checksum-verified upstream downloads. To verify the JUMPDEST decoder, run

```sh
./scripts/cf_run.sh 'apt-get install -y python3-z3 && /usr/bin/python3 scripts/prove_jumpdest.py && python3 scripts/check_jumpdest.py'
```

The solver checks three arithmetic properties of the local walk and bitmap with
two negative controls. The mutation runner builds a temporary copy and checks
that all three incorrect decoders fail the Swift tests. These tests cover the
64-step fallback, cached answers and conditional jumps across all PUSH widths.

## Run the state tests

```sh
NEED_EEST=1 ./scripts/cf_run.sh "swift build -c release && .build/release/guillotine-swift-eest --dir \$EEST_DIR --threads 4"
# EEST SUMMARY: passed=66652 failed=0 total=66652
```

| Flag | Meaning |
|---|---|
| `--dir <path>` | Fixture directory, searched recursively |
| `--filter <substr>` | Run cases whose file path or test name contains the substring |
| `--threads N` | Worker threads (default: all cores) |
| `--tier baseline\|fused\|adaptive` | Interpreter tier policy (default `adaptive`) |
| `--show-failures N` | Failures to print (default 40) |

The runner checks the post-state root, logs hash and expected transaction exception of every supported case. It uses the fixture sender and checks signature fields without independently recovering that sender. It counts Amsterdam separately and fails on unrecognized forks.

## Run a benchmark

```sh
guillotine-swift-bench --workload <path.json> --engine guillotine-swift --mode warm \
  --warmup 20 --min-samples 15 --max-samples 200 --target-ms 1500
```

It prints one JSON line:

```json
{"status":"ok","engine":"guillotine-swift","mode":"warm","workload":"counter","hardfork":"OSAKA","success":true,"gas_used":43363,"output_hex":"0x","median_ns":311.00,"mean_ns":318.42,"p95_ns":350.00,"samples":200,...}
```

`--mode warm` reuses one EVM, so analysis caches stay warm. `--mode cold` drops every cached analysis before each sample and times a fresh EVM. Both modes reuse the in-memory database, execute the transaction and roll back writes inside the timer. Cold includes machine initialization and excludes teardown. Every sample must reproduce the first run's success flag, gas used and output bytes, or the run reports `"status":"failed"`. `--engine guillotine-swift-baseline` and `--engine guillotine-swift-fused` pin the tier.

## Trace and profile

Both flags follow the fleet-wide tracing standard, so any two Guillotine ports can be diffed.

```sh
# EIP-3155 step trace: one JSON line per opcode, then a summary line. `-` writes to stdout.
guillotine-swift-bench --workload <path.json> --engine guillotine-swift --trace trace.ndjson

# Timed samples in the requested mode, then a JSON profile of execution counters.
guillotine-swift-bench --workload <path.json> --engine guillotine-swift --mode warm --trace-profile profile.json
```

```json
{"step":0,"pc":0,"op":96,"opName":"PUSH1","gas":978932,"gasCost":3,"depth":1,"stack":[],"memSize":0,"refund":0,"tier":0}
{"summary":true,"engine":"guillotine-swift","workload":"counter","success":true,"gas_used":43363,"output_hex":"0x","steps":97}
```

`--trace` runs the transaction once on Tier 0, so every opcode produces a line before it executes. `stack` lists words from bottom to top. `gasCost` is exact: static gas plus memory expansion, cold access and copy costs, and for a call or create that starts a frame, the gas passed to it. For a call that completes without a frame (a precompile, an account without code, a failed depth or balance check) it is the net gas the opcode consumed.

`--trace-profile` reports `wall_ns` as the median of the ordinary timed samples. Two further passes then collect counters. One instrumented pass in the requested mode and tier policy counts Tier 0 opcodes, Tier 1 dispatches by handler (`top_fusions`), promotions, compiled blocks, compile time and JUMPDEST proofs. One Tier 0 pass counts every opcode and opcode trigram (`total_evm_ops`, `top_opcodes`, `top_trigrams`, and the SLOAD, SSTORE, TLOAD, TSTORE, KECCAK256, call, create and log counts). `tier1_ops` is `total_evm_ops` minus `tier0_ops`. `precompile_calls` counts CALL-family opcodes whose target is an active precompile, plus a transaction sent straight to one. `total_dispatches` adds Tier 0 opcodes to all dispatched Tier 1 schedule items, block headers and links included.

Tracing adds no code to the timed path. The frame driver and both interpreter loops are generic over a hook type. `EVM.transact` and `EVM.simulate` use the specialization whose hooks are empty. `EVM.transactProbed` and `EVM.simulateProbed` use the instrumented one and report to `EVM.probe`. The only additions to the shared code are two integer increments, in the block compiler and in the JUMPDEST decoder. `scripts/trace_check.py` validates both outputs for every workload.

## Use the library

After building the native dependencies, add the `GuillotineEVM` product to a SwiftPM executable target. Paste this example into its `main.swift`. The contract stores 42 at memory offset zero and returns the full 32-byte word.

```swift
import GuillotineEVM

let sender = Address(word: UInt256(0x1000))
let contract = Address(word: UInt256(0x2000))
let bytecode: [UInt8] = [
    0x60, 0x2a, 0x5f, 0x52,  // PUSH1 42, PUSH0, MSTORE
    0x60, 0x20, 0x5f, 0xf3,  // PUSH1 32, PUSH0, RETURN
]

let state = State()
state.setAccount(sender, balance: UInt256(1_000_000_000), nonce: 0, code: [])
state.setAccount(contract, balance: .zero, nonce: 1, code: bytecode)

let evm = EVM(fork: .osaka, state: state)
evm.block.gasLimit = 30_000_000

var tx = Transaction()
tx.sender = sender
tx.to = contract
tx.gasLimit = 100_000

let result = evm.transact(tx)
let output = Array(evm.output)
precondition(result.success && output == UInt256(42).bigEndianBytes)
print(result.success, output.count, UInt256(bigEndianBytes: output))  // true 32 0x2a
```

`transact` commits state changes. Use `simulate` to discard them. Copy `evm.output` before the next transaction. An `EVM` and its `State` are single-threaded. Use one pair per thread.

## Scope

Supported: Frontier, Homestead, Tangerine Whistle, Spurious Dragon, Byzantium, Constantinople, Petersburg, Istanbul, Berlin, London, Paris, Shanghai, Cancun, Prague and Osaka. Not supported: Amsterdam, block-level processing (withdrawals, system contracts, block rewards) and persistent storage.

## License

MIT. See [LICENSE](LICENSE).

## Checking documented behavior

The [library example test](Tests/GuillotineEVMTests/DocumentationTests.swift) executes the bytecode from the example with the public API. It checks that simulation preserves the state root, a transaction changes it, and the 32 output bytes encode 42. The [opcode tests](Tests/GuillotineEVMTests/OpcodeDispatchTests.swift) compare gas use across execution tiers for each opcode and fork. The [transaction tests](Tests/GuillotineEVMTests/TransactionBoundaryTests.swift) also check that rejecting an invalid envelope leaves state unchanged.

Run the selected checks in a Cloudflare Container from the repository root.

```sh
./scripts/cf_run.sh 'swift build -c release && swift test'
```

Update this page in the same change as a [linked test](.smithers/doc-tests.json). The [Smithers check](https://github.com/smithersai/action/blob/201f5da6e2334d60b13ad220f33c391a5403cbab/docs/impact.md) on GitHub checks that dependency. Compilation and test execution stay in Cloudflare.
