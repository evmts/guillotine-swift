# macOS benchmarks (Apple Silicon)

Benchmarks for `guillotine-swift` focus **exclusively on macOS (Apple Silicon / Darwin ARM64)**. Linux Cloudflare containers are kept for CI and full 66,652-case EEST state-test verification only.

The clean native macOS verification run executed on **2026-12-06 UTC** on an **Apple M3 Max** (16 cores, macOS 26.2, Darwin arm64) with **Apple Swift 6.2.4** (`swiftlang-6.2.4.1.4 clang-1700.6.4.2`) in release mode (`-O -cross-module-optimization -enforce-exclusivity=unchecked -Xcc -mcpu=native -Xllvm -vectorize-slp=false -Xllvm -combiner-store-merging=false`) against native macOS ARM64 **Zig 0.17.1** (`zig build bench-compare-build -Doptimize=ReleaseFast -Dcpu=native`).

## Time relative to Zig (macOS Apple M3 Max)

Each cell is a geometric mean of 45 ratios of median transaction times (Swift divided by Zig). Lower is faster (`< 1.00×` means Swift is faster than Zig). The last column takes the median of three interleaved round geomeans.

| Mode | Round 1 | Round 2 | Round 3 | Median | Swift faster |
|---|---:|---:|---:|---:|---:|
| Warm | 0.972× | 0.977× | 0.968× | **0.972×** | 20 / 45 |
| Cold | 1.328× | 1.331× | 1.333× | **1.331×** | 6 / 45 |

Warm Swift beats native `ReleaseFast -Dcpu=native` Zig on macOS Apple M3 Max overall (**`0.972×` median geomean**, 2.8% faster across the 45-workload suite, winning **20/45** workloads), with sub-1% round-to-round spread (`0.968×`–`0.977×` warm, `1.328×`–`1.333×` cold). Strongest warm wins include `cold_large_contract` (`0.33×`), `deep_call_revert` (`0.41×`), `push0_proxy` (`0.42×`), `counter` (`0.42×`), `uniswap_v2_pair` (`0.48×`), `airdrop` (`0.55×`), `loop_create2_deploy` (`0.55×`), `usdc_proxy` (`0.55×`), `fiat_token` (`0.56×`), `loop_arithmetic` (`0.61×`, reciprocal 1-limb division), `bswap64_opt` (`0.61×`), `uniswap_v4_pool_manager` (`0.69×`), `seaport` (`0.71×`), `weth` (`0.84×`), `balancer_vault` (`0.91×`), and `aggregation_router_v6` (`0.94×`).

## Apple Silicon / Darwin ARM64 findings

1. **Scalar 256-bit limb stores matter enormously on Apple M3 Max.** Disabling SLP vectorization and store merging (`-Xllvm -vectorize-slp=false -Xllvm -combiner-store-merging=false`) improved macOS warm geomean from `1.234×` down to **`0.972×`** by eliminating store-forwarding stalls between 64-bit limb stores and 128-bit NEON loads.
2. **Apple Swift 6.2.4 SIL DSE miscompiles adjacent `sp[-1]` / `sp[0]` pointer stores.** In `Tier1.swift` `case .push2`, writing `sp[-1] = top; sp[0] = UInt256(item.imm); sp += 2` caused Apple Swift 6.2.4's release optimizer to drop both `stp` instructions for `sp[-1] = top`. Advancing `sp += 1` between the two stores emits both stores cleanly and restored **106/106 Release XCTests** and **270/270 benchmark parity**.
3. **Darwin ARM64 Mach-O jump tables prevent LLVM tail-duplication.** On Darwin ARM64 Mach-O, LLVM lowers large switches via PC-relative `adr xN, #0` (`AArch64::JumpTableDest32`, marked `isNotDuplicable`), leaving Swift's Tier 0 + Tier 1 loops with 2 indirect `br` instructions rather than 131 per-handler threaded-dispatch branches (unlike Linux x86-64). Despite that single-dispatch constraint, Swift still achieves `0.972×` warm geomean against `preserve_none` tail-call Zig on Apple M3 Max.
4. **High-resolution macOS timing.** `guillotine-swift-bench` uses `clock_gettime_nsec_np(CLOCK_UPTIME_RAW)` on Darwin (41.67 ns mach timebase resolution vs. 1,000 ns quantization from `CLOCK_MONOTONIC`).

## Verification and timing boundaries

* All **106 / 106 XCTest cases** passed natively in Release mode on macOS 26.2 Apple M3 Max.
* All **270 / 270 benchmark pairs** (3 interleaved rounds × 45 workloads × warm/cold) matched native macOS ARM64 Zig `guillotine-compare` on `success`, `gas_used`, and `output_hex` with zero tolerance (`0` mismatches).
* For each workload and mode, `scripts/bench_compare.py` ran Zig and Swift consecutively, reversing order on alternating workloads and rounds (`(index + rep) % 2`). Each invocation ran a preflight check, up to 20 warmups, then 15–200 timed samples targeting 1,500 ms.
* Warm reuses one EVM instance across samples (including adaptive Tier 0 → Tier 1 promotion). Cold drops cached bytecode analysis before each sample and times fresh machine initialization plus simulation against the loaded database. Both exclude teardown.
* EEST consensus coverage (`66,652 / 66,652` `tests@v21.0.3` state tests across Frontier–Osaka) continues to be verified via `./scripts/cf_run.sh`.

## Per-workload medians (Apple M3 Max, macOS 26.2)

Times are the median of three interleaved round medians, rounded to nanoseconds.

### Warm

| Workload | Gas | Zig ns | Swift ns | Swift / Zig |
|---|---:|---:|---:|---:|
| aggregation_router_v6 | 321324 | 189479 | 178292 | 0.94× |
| airdrop | 23435 | 833 | 458 | 0.55× |
| balancer_vault | 77348 | 47000 | 42916 | 0.91× |
| bswap64 | 21986 | 1166 | 958 | 0.82× |
| bswap64_opt | 21836 | 1292 | 792 | 0.61× |
| burntpix | 92399448 | 21727354 | 31200542 | 1.44× |
| cold_large_contract | 21036 | 500 | 167 | 0.33× |
| counter | 43363 | 792 | 334 | 0.42× |
| curve_3pool | 55057 | 11875 | 18958 | 1.60× |
| curve_stableswap | 157780 | 43125 | 68333 | 1.58× |
| curve_tricrypto2 | 100307 | 32417 | 42875 | 1.32× |
| deep_call_revert | 745513 | 15958 | 6583 | 0.41× |
| entry_point_v0_7 | 251245 | 182250 | 189104 | 1.04× |
| erc20_transfer | 13529850 | 4547980 | 6222354 | 1.37× |
| factorial | 87203 | 13458 | 27292 | 2.03× |
| fiat_token | 23445 | 666 | 375 | 0.56× |
| fibonacci | 84203 | 16583 | 24166 | 1.46× |
| hash_10k | 2572907 | 2370542 | 3944417 | 1.66× |
| loop_arithmetic | 154141 | 136208 | 83542 | 0.61× |
| loop_create2_deploy | 1103743 | 58875 | 32333 | 0.55× |
| loop_keccak_unique | 199200 | 465709 | 548980 | 1.18× |
| loop_memory | 143910 | 34375 | 61958 | 1.80× |
| loop_staticcall | 68576 | 26917 | 28000 | 1.04× |
| loop_storage | 427409 | 22000 | 28083 | 1.28× |
| loop_transient_storage | 540116 | 54792 | 74563 | 1.36× |
| onchain_lm_v2 | 456640284 | 123131541 | 202759791 | 1.65× |
| precompile_bls12_381 | 29320 | 3959 | 4541 | 1.15× |
| precompile_bn254_pairing | 140120 | 500167 | 685646 | 1.37× |
| precompile_ecrecover | 25676 | 28875 | 31959 | 1.11× |
| precompile_kzg | 73988 | 966355 | 1008709 | 1.04× |
| precompile_modexp | 3699628 | 1135855 | 1327667 | 1.17× |
| precompile_p256verify | 30460 | 54667 | 66875 | 1.22× |
| precompile_sha256 | 61900 | 1167 | 1375 | 1.18× |
| push0_proxy | 23652 | 500 | 208 | 0.42× |
| seaport | 24051 | 875 | 625 | 0.71× |
| snailtracer | 205087902 | 41030250 | 59991708 | 1.46× |
| succinct_staking | 49735 | 5166 | 5833 | 1.13× |
| uniswap_v2_pair | 23568 | 958 | 459 | 0.48× |
| uniswap_v3_pool | 79765 | 10855 | 16750 | 1.54× |
| uniswap_v4_pool_manager | 100521 | 9292 | 6417 | 0.69× |
| univ2_router | 22601 | 959 | 917 | 0.96× |
| universal_router | 116932 | 45167 | 44251 | 0.98× |
| usdc_proxy | 25644 | 750 | 416 | 0.55× |
| usdt | 41285 | 3375 | 3167 | 0.94× |
| weth | 51318 | 2125 | 1792 | 0.84× |

### Cold

| Workload | Gas | Zig ns | Swift ns | Swift / Zig |
|---|---:|---:|---:|---:|
| aggregation_router_v6 | 321324 | 369542 | 209583 | 0.57× |
| airdrop | 23435 | 1500 | 2209 | 1.47× |
| balancer_vault | 77348 | 83750 | 97792 | 1.17× |
| bswap64 | 21986 | 1500 | 2542 | 1.69× |
| bswap64_opt | 21836 | 1458 | 2583 | 1.77× |
| burntpix | 92399448 | 28675042 | 41335750 | 1.44× |
| cold_large_contract | 21036 | 750 | 1500 | 2.00× |
| counter | 43363 | 1105 | 1834 | 1.66× |
| curve_3pool | 55057 | 21000 | 41459 | 1.97× |
| curve_stableswap | 157780 | 42875 | 75958 | 1.77× |
| curve_tricrypto2 | 100307 | 70583 | 114917 | 1.63× |
| deep_call_revert | 745513 | 96584 | 31855 | 0.33× |
| entry_point_v0_7 | 251245 | 248104 | 229917 | 0.93× |
| erc20_transfer | 13529850 | 6251834 | 6825688 | 1.09× |
| factorial | 87203 | 16250 | 33125 | 2.04× |
| fiat_token | 23445 | 1125 | 2042 | 1.82× |
| fibonacci | 84203 | 17292 | 26250 | 1.52× |
| hash_10k | 2572907 | 2622625 | 3624188 | 1.38× |
| loop_arithmetic | 154141 | 185792 | 103583 | 0.56× |
| loop_create2_deploy | 1103743 | 95042 | 51125 | 0.54× |
| loop_keccak_unique | 199200 | 635125 | 638604 | 1.01× |
| loop_memory | 143910 | 53125 | 92041 | 1.73× |
| loop_staticcall | 68576 | 38813 | 41875 | 1.08× |
| loop_storage | 427409 | 42667 | 43417 | 1.02× |
| loop_transient_storage | 540116 | 63208 | 105209 | 1.66× |
| onchain_lm_v2 | 456640284 | 130906042 | 261472709 | 2.00× |
| precompile_bls12_381 | 29320 | 3791 | 4875 | 1.29× |
| precompile_bn254_pairing | 140120 | 464042 | 633542 | 1.37× |
| precompile_ecrecover | 25676 | 26875 | 30292 | 1.13× |
| precompile_kzg | 73988 | 801292 | 939646 | 1.17× |
| precompile_modexp | 3699628 | 944917 | 1103771 | 1.17× |
| precompile_p256verify | 30460 | 45417 | 56209 | 1.24× |
| precompile_sha256 | 61900 | 1042 | 1833 | 1.76× |
| push0_proxy | 23652 | 500 | 917 | 1.83× |
| seaport | 24051 | 1041 | 1625 | 1.56× |
| snailtracer | 205087902 | 30469917 | 41642125 | 1.37× |
| succinct_staking | 49735 | 11875 | 15709 | 1.32× |
| uniswap_v2_pair | 23568 | 1041 | 1666 | 1.60× |
| uniswap_v3_pool | 79765 | 12958 | 23334 | 1.80× |
| uniswap_v4_pool_manager | 100521 | 6875 | 12500 | 1.82× |
| univ2_router | 22601 | 1625 | 3125 | 1.92× |
| universal_router | 116932 | 63896 | 47667 | 0.75× |
| usdc_proxy | 25644 | 1042 | 1917 | 1.84× |
| usdt | 41285 | 3375 | 5458 | 1.62× |
| weth | 51318 | 2083 | 3083 | 1.48× |

## Reproduce on macOS

Build the macOS static C crypto dependencies once (into `$HOME/.cache/guillotine-swift/evm-deps-macos`) and run three interleaved rounds against a native macOS ARM64 Zig `guillotine-compare` binary:

```sh
# 1. Build native macOS ARM64 Zig comparator in Guillotine
zig build bench-compare-build -Doptimize=ReleaseFast -Dcpu=native

# 2. Build macOS static crypto deps and run 3 interleaved rounds (45 workloads × warm/cold)
./scripts/build_macos_deps.sh
./scripts/bench_macos.sh --rounds 3 \
  --zig /path/to/guillotine-compare \
  --workloads /path/to/Guillotine/bench/compare/workloads \
  --json /tmp/guillotine-swift-macos-m3max.json
```
