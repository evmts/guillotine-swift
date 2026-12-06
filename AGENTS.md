# guillotine-swift — Open-Source Swift 6 Guillotine EVM Interpreter

## Mission
Build a complete, production-grade, ultra-fast open-source **Swift 6 (6.4.3)** implementation of the **Guillotine EVM interpreter** (`evmts/guillotine-swift`):
1. Pass **100% of Ethereum Execution Spec Tests (EEST `tests@v21.0.3`, 66,652 state-test cases across Frontier through Osaka)** on Cloudflare Containers.
2. Implement Guillotine's signature high-performance architecture idiomatically in modern Swift 6:
   - **Adaptive Two-Tier Interpreter**:
     - **Tier 0 (Cold Baseline)**: Raw bytecode execution via `UnsafeBufferPointer<UInt8>` with lazy JUMPDEST bitmap scanning on first `JUMP`/`JUMPI` (zero full-contract compilation on 1-shot contracts).
     - **Tier 1 (Fused Dispatch Schedule)**: Single-pass bytecode analyzer emitting a flat contiguous `[DispatchItem]` (`UnsafeMutableBufferPointer`) with inline immediates, **basic-block static gas metering**, **basic-block stack min/max pre-validation**, **static jump resolution**, and **superinstruction / opcode fusion** (`PUSH+ADD/SUB/MUL/DIV/AND/OR/XOR/SHL/SHR`, `ISZERO+PUSH+JUMPI`, `EQ/LT/GT+PUSH+JUMPI`, `PUSH+JUMPI`, `PUSH+JUMP`, `AND_MASK160`, `DUP2+MSTORE`, `SWAP+OP`, `DUP+OP`, multi-`POP`).
   - **Swift 6 Zero-ARC Hot-Path Performance**:
     - Zero heap allocations, zero existential dispatch, zero ARC retain/release traffic inside the execution loop!
     - Value-type 4-limb `UInt256` (`@frozen public struct UInt256: Equatable, Hashable, Sendable`) with `@inline(__always)` narrow 64-bit fast paths, `addingReportingOverflow` / `multipliedFullWidth(by:)`, Knuth Algorithm D division, branchless `SDIV`/`SMOD`/`SIGNEXTEND`/`SAR`/`CLZ`, exact 257-bit `ADDMOD` & 512-bit `MULMOD`.
     - Contiguous `UnsafeMutablePointer<UInt256>` stack + top-of-stack local variable caching, reusable memory buffers, flat `UndoLog` & inline `AccessList`, `-O -cross-module-optimization -Xcc -O3`.
   - **Complete Consensus Coverage (Frontier → Osaka)**:
     - Every opcode including `PUSH0`, `TLOAD`/`TSTORE`, `MCOPY`, `BLOBHASH`/`BLOBBASEFEE`, `CLZ` (Osaka), EIP-6780 `SELFDESTRUCT`, EIP-7702 delegation, EIP-7623 calldata floor, EIP-7825 tx gas cap (`16,777,216`).
     - Every precompile (`0x01`–`0x0a`, BLS12-381 `0x0b`–`0x11`, `0x100` `P256VERIFY`) via a thin C-interop target (`Sources/CEvmDeps`) wrapping `/opt/evm-deps` (`libsecp256k1`, `libblst`, `libckzg`, `libmcl`, `libyyjson`) + `libgmp` + `libcrypto`!
3. Optimize relentlessly using Swift 6 best practices, bytecode analysis, superinstruction fusion, profiling, and cross-EVM benchmarking against Zig Guillotine (`guillotine-compare`).

## Benchmark Focus: macOS Only (Apple Silicon / Darwin ARM64)
- **Benchmarks for `guillotine-swift` focus exclusively on macOS (Apple Silicon / Darwin ARM64).** Do NOT treat Linux x86-64 / Cloudflare Linux containers as the benchmark target for the Swift EVM.
- Build macOS static crypto deps outside the repo once (`$HOME/.cache/guillotine-swift/evm-deps-macos`) and run native macOS Swift builds, unit tests, and 45-workload cross-EVM comparisons via:
  - `./scripts/build_macos_deps.sh`
  - `./scripts/bench_macos.sh --rounds 3` (compiles into `/tmp/guillotine-swift-macos-build` so the local repo stays clean and source-only, runs `swift test`, and benchmarks natively against macOS ARM64 Zig `guillotine-compare` with 0-tolerance parity).
- Keep Cloudflare Linux containers (`./scripts/cf_run.sh`) strictly for Linux CI and full 66,652-case EEST state-test runs (so EEST fixtures never consume local Mac disk):
  - Linux CI build & unit test: `./scripts/cf_run.sh "swift build -c release && swift test"`
  - Full EEST (`66,652` cases at `$EEST_DIR`): `NEED_EEST=1 USE_BUILD_CACHE=1 SAVE_BUILD_CACHE=1 ./scripts/cf_run.sh ".build/release/guillotine-swift-eest --dir \$EEST_DIR --threads 4"`
- Available inside Cloudflare Linux CI:
  - Swift 6.4.3 on `PATH` (`/opt/swift/usr/bin/swift`)
  - Prebuilt C crypto deps in `/opt/evm-deps/include` & `/opt/evm-deps/lib`: `libckzg.a`, `libblst.a`, `libsecp256k1.a`, `libmcl.a`, `libyyjson.a` (+ system `-lgmp -lcrypto -lstdc++ -lpthread -lm`)
  - KZG trusted setup: `/opt/evm-deps/trusted_setup.txt`

## Reference EVM
You may inspect `/Users/williamcory/Guillotine` (read-only!) for exact Guillotine architecture, hardfork rules, gas tables, fusion passes, and EEST state-test runner logic.

## Required Executables & Benchmark CLI Contract
1. `swift test`: Unit + opcode + MPT/RLP + precompile tests.
2. `guillotine-swift-eest`: Parallel EEST state-test runner (`--dir <path>`, `--filter <substr>`, `--threads N`). Verifies exact post-state MPT root, logs hash, and expected tx exceptions across ALL forks Frontier..Osaka. Prints `EEST SUMMARY: passed=X failed=Y total=Z`.
3. `guillotine-swift-bench`: Cross-EVM benchmark CLI compatible with `guillotine-compare` & `evm-hillclimb`:
   - Flags: `--workload <path.json> --engine guillotine-swift --mode cold|warm --warmup N --min-samples N --max-samples N --target-ms N`
   - Prints one JSON line to stdout: `{"status":"ok","engine":"guillotine-swift","mode":"...","workload":"...","success":true,"gas_used":12345,"output_hex":"0x...","median_ns":...,"mean_ns":...,"p95_ns":...,"samples":...}`

## Version Control: `jj` Only & Push Early/Often
- Always use `jj` (NEVER raw `git`).
- Commit and push verified milestones directly to `main`:
  `jj describe -m "feat: ..." && jj bookmark set main -r @ && jj git push --bookmark main && jj new`
- Zero stubs, zero skipped tests, zero ignored errors.
