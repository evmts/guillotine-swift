# Benchmarks

Every number on this page was measured inside a Cloudflare Container (`./scripts/cf_run.sh`) on 2026-12-06. Nothing was built or run on a developer machine.

| | |
|---|---|
| Host | Cloudflare Container, 4 vCPU AMD EPYC, 11 GB, Linux 6.18 (x86_64) |
| Swift | 6.4.3, `swift build -c release` with the flags in `Package.swift` |
| Reference | Zig Guillotine `guillotine-compare` (commit `cbf0abf`, ReleaseFast) |
| Workloads | 45 cross-EVM workloads (`alloy-rs/evm2` fixtures plus Guillotine stress cases) |
| Harness | `scripts/bench_compare.py`: warmup 20, 15 to 200 samples, 1.5 s target, median |

## Result

| Mode | Parity (success, gas, output) | Geomean time vs Zig Guillotine, run 1 | Run 2 |
|---|---|---:|---:|
| Warm steady state | 45 / 45 | 0.913x | 0.929x |
| Cold first run | 45 / 45 | 1.015x | 0.994x |

Below 1.00x means guillotine-swift is faster. Warm, the Swift interpreter is about 8% faster than the Zig interpreter over the 45 workloads; cold, the two are level. The container is shared, so single workloads move by 10 to 30% between runs; the two full runs above bound the geomean noise.

Where Swift is slower: straight arithmetic loops (`factorial`, `curve_*`, `onchain_lm_v2`), where Zig's tail-call dispatch costs less per opcode than a Swift `switch`, and the precompile workloads, which measure the C crypto libraries in `/opt/evm-deps` rather than the interpreter. Where Swift is faster: transaction setup and teardown, calls, storage, and CREATE2 (`counter`, `usdc_proxy`, `deep_call_revert`, `loop_create2_deploy`).

## Correctness gates

| Gate | Result |
|---|---|
| EEST `tests@v21.0.3` state tests, Frontier to Osaka | `passed=66652 failed=0 total=66652` |
| Same suite, `--tier baseline` (Tier 0 only) | 66,652 / 66,652 |
| Same suite, `--tier fused` (Tier 1 only) | 66,652 / 66,652 |
| Same suite, adaptive with forced promotion and demotion (3 stress settings) | 66,652 / 66,652 each |
| Negative control: 30 fixtures with tampered pre-state balances | 983 failures reported, as expected |
| Unit tests (`swift test`) | 70 tests, 0 failures |
| Cross-EVM parity, warm and cold | `PARITY SUMMARY: workloads=45 mismatches=0` |

The 10,693 fixture files hold 83,559 cases; 16,907 target Amsterdam, which this EVM does not implement, and are skipped. A full run of the 66,652 cases takes 3 to 4 seconds on 4 threads.

## Per-workload times (run 1)

Median nanoseconds per transaction. `vs zig` is guillotine-swift time divided by Zig time.

### Warm steady state

| workload | gas_used | parity | zig ns | guillotine-swift ns | vs zig |
|---|---:|---|---:|---:|---:|
| aggregation_router_v6 | 321324 | ok | 124684 | 125910 | 1.01x |
| airdrop | 23435 | ok | 580 | 270 | 0.47x |
| balancer_vault | 77348 | ok | 31170 | 33680 | 1.08x |
| bswap64 | 21986 | ok | 980 | 400 | 0.41x |
| bswap64_opt | 21836 | ok | 630 | 370 | 0.59x |
| burntpix | 92399448 | ok | 18406909 | 20353944 | 1.11x |
| cold_large_contract | 21036 | ok | 430 | 160 | 0.37x |
| counter | 43363 | ok | 610 | 249 | 0.41x |
| curve_3pool | 55057 | ok | 10510 | 14760 | 1.40x |
| curve_stableswap | 157780 | ok | 23070 | 37175 | 1.61x |
| curve_tricrypto2 | 100307 | ok | 18670 | 22385 | 1.20x |
| deep_call_revert | 745513 | ok | 14144 | 6495 | 0.46x |
| entry_point_v0_7 | 251245 | ok | 125820 | 169005 | 1.34x |
| erc20_transfer | 13529850 | ok | 4908090 | 5395630 | 1.10x |
| factorial | 87203 | ok | 8670 | 13660 | 1.58x |
| fiat_token | 23445 | ok | 480 | 270 | 0.56x |
| fibonacci | 84203 | ok | 9910 | 12215 | 1.23x |
| hash_10k | 2572907 | ok | 2756810 | 3423515 | 1.24x |
| loop_arithmetic | 154141 | ok | 53270 | 68620 | 1.29x |
| loop_create2_deploy | 1103743 | ok | 52015 | 25965 | 0.50x |
| loop_keccak_unique | 199200 | ok | 513134 | 587480 | 1.14x |
| loop_memory | 143910 | ok | 32656 | 35424 | 1.08x |
| loop_staticcall | 68576 | ok | 21805 | 24275 | 1.11x |
| loop_storage | 427409 | ok | 19565 | 24240 | 1.24x |
| loop_transient_storage | 540116 | ok | 67019 | 65870 | 0.98x |
| onchain_lm_v2 | 456640284 | ok | 127770742 | 189685819 | 1.48x |
| precompile_bls12_381 | 29320 | ok | 2780 | 3180 | 1.14x |
| precompile_bn254_pairing | 140120 | ok | 507020 | 621875 | 1.23x |
| precompile_ecrecover | 25676 | ok | 22415 | 30150 | 1.35x |
| precompile_kzg | 73988 | ok | 749705 | 1096640 | 1.46x |
| precompile_modexp | 3699628 | ok | 1089620 | 1021835 | 0.94x |
| precompile_p256verify | 30460 | ok | 40340 | 52150 | 1.29x |
| precompile_sha256 | 61900 | ok | 1130 | 1710 | 1.51x |
| push0_proxy | 23652 | ok | 450 | 220 | 0.49x |
| seaport | 24051 | ok | 1080 | 570 | 0.53x |
| snailtracer | 205087902 | ok | 28590588 | 36842133 | 1.29x |
| succinct_staking | 49735 | ok | 3460 | 3990 | 1.15x |
| uniswap_v2_pair | 23568 | ok | 820 | 309 | 0.38x |
| uniswap_v3_pool | 79765 | ok | 6070 | 7730 | 1.27x |
| uniswap_v4_pool_manager | 100521 | ok | 9085 | 4095 | 0.45x |
| univ2_router | 22601 | ok | 630 | 660 | 1.05x |
| universal_router | 116932 | ok | 32485 | 31864 | 0.98x |
| usdc_proxy | 25644 | ok | 540 | 331 | 0.61x |
| usdt | 41285 | ok | 2640 | 2449 | 0.93x |
| weth | 51318 | ok | 1710 | 1440 | 0.84x |

geomean guillotine-swift / zig (warm): 0.913x over 45 workloads

### Cold first run

| workload | gas_used | parity | zig ns | guillotine-swift ns | vs zig |
|---|---:|---|---:|---:|---:|
| aggregation_router_v6 | 321324 | ok | 254795 | 185205 | 0.73x |
| airdrop | 23435 | ok | 960 | 690 | 0.72x |
| balancer_vault | 77348 | ok | 70850 | 54730 | 0.77x |
| bswap64 | 21986 | ok | 970 | 1330 | 1.37x |
| bswap64_opt | 21836 | ok | 1000 | 1331 | 1.33x |
| burntpix | 92399448 | ok | 20663939 | 21926718 | 1.06x |
| cold_large_contract | 21036 | ok | 630 | 280 | 0.44x |
| counter | 43363 | ok | 850 | 371 | 0.44x |
| curve_3pool | 55057 | ok | 11845 | 21385 | 1.81x |
| curve_stableswap | 157780 | ok | 37454 | 64685 | 1.73x |
| curve_tricrypto2 | 100307 | ok | 63790 | 47985 | 0.75x |
| deep_call_revert | 745513 | ok | 107115 | 110670 | 1.03x |
| entry_point_v0_7 | 251245 | ok | 180710 | 157150 | 0.87x |
| erc20_transfer | 13529850 | ok | 5528145 | 5697540 | 1.03x |
| factorial | 87203 | ok | 9260 | 15640 | 1.69x |
| fiat_token | 23445 | ok | 1060 | 610 | 0.58x |
| fibonacci | 84203 | ok | 10570 | 13870 | 1.31x |
| hash_10k | 2572907 | ok | 3099784 | 4264990 | 1.38x |
| loop_arithmetic | 154141 | ok | 56425 | 85305 | 1.51x |
| loop_create2_deploy | 1103743 | ok | 53250 | 36695 | 0.69x |
| loop_keccak_unique | 199200 | ok | 532545 | 666345 | 1.25x |
| loop_memory | 143910 | ok | 33115 | 38970 | 1.18x |
| loop_staticcall | 68576 | ok | 19269 | 25200 | 1.31x |
| loop_storage | 427409 | ok | 24050 | 25310 | 1.05x |
| loop_transient_storage | 540116 | ok | 64340 | 72460 | 1.13x |
| onchain_lm_v2 | 456640284 | ok | 133707362 | 183039289 | 1.37x |
| precompile_bls12_381 | 29320 | ok | 2860 | 3320 | 1.16x |
| precompile_bn254_pairing | 140120 | ok | 498895 | 615705 | 1.23x |
| precompile_ecrecover | 25676 | ok | 25885 | 30340 | 1.17x |
| precompile_kzg | 73988 | ok | 798694 | 1048715 | 1.31x |
| precompile_modexp | 3699628 | ok | 1074170 | 1012110 | 0.94x |
| precompile_p256verify | 30460 | ok | 43280 | 50845 | 1.17x |
| precompile_sha256 | 61900 | ok | 1040 | 1431 | 1.38x |
| push0_proxy | 23652 | ok | 515 | 424 | 0.82x |
| seaport | 24051 | ok | 1105 | 840 | 0.76x |
| snailtracer | 205087902 | ok | 37614408 | 47711287 | 1.27x |
| succinct_staking | 49735 | ok | 18295 | 10000 | 0.55x |
| uniswap_v2_pair | 23568 | ok | 950 | 1190 | 1.25x |
| uniswap_v3_pool | 79765 | ok | 11890 | 13375 | 1.12x |
| uniswap_v4_pool_manager | 100521 | ok | 9160 | 12000 | 1.31x |
| univ2_router | 22601 | ok | 1400 | 1530 | 1.09x |
| universal_router | 116932 | ok | 87075 | 39410 | 0.45x |
| usdc_proxy | 25644 | ok | 1020 | 990 | 0.97x |
| usdt | 41285 | ok | 4766 | 3980 | 0.84x |
| weth | 51318 | ok | 2170 | 2100 | 0.97x |

geomean guillotine-swift / zig (cold): 1.015x over 45 workloads

PARITY SUMMARY: workloads=45 mismatches=0

## What moved the numbers

Each step was measured on Cloudflare against the same Zig binary. The geomeans are from the run made at that step, so compare neighbors, not distant rows.

| Step | Warm | Cold |
|---|---:|---:|
| First correct build: whole-contract Tier 1 analysis, `Dictionary` state | 1.48x | 2.27x |
| Lazy Tier 1 compilation, local JUMPDEST validation, on-stack replacement, open-addressing state tables | 1.10x | 1.13x |
| Top-of-stack register caching, 128-bit carry chains, more superinstructions | 0.88x | 1.14x |
| Compile only executed basic blocks; demote on-stack-replaced frames at cold blocks; threaded dispatch; scalar limb stores; division in C | 0.91x | 1.02x |

Findings that generalize to other Swift interpreters:

1. **`a.addingReportingOverflow(b)` chains joined with `||` compile to branches.** Routing 256-bit add, subtract and compare through `UInt128` halves gives `ADD/ADC` and `SUB/SBB` chains. `snailtracer` went from 107 ms to 40 ms.
2. **`UInt64.dividingFullWidth` compiles to the `__udivti3` library call**, not the `DIV` instruction. Division moved to C (`Sources/CEvmDeps/uint256.c`) with inline `divq`. `loop_arithmetic` went from 97 µs to 53 µs.
3. **A vector load of a word whose limbs were stored one at a time cannot be store-forwarded.** `perf` showed 58% of the Tier 1 loop on one `vptest ymm`. `-vectorize-slp=false -combiner-store-merging=false` keeps words as four scalar limbs.
4. **LLVM 20 stopped tail-duplicating large `switch` dispatch blocks.** `-tail-dup-pred-size`, `-tail-dup-succ-size` and `-tail-dup-indirect-size` restore one indirect jump per handler (131 instead of 2).
5. **Compiling code that never runs dominated cold DeFi transactions.** Ending each Tier 1 unit at `JUMPI` and writing the fall-through over its stub on first use halved cold time on router workloads.

## Reproduce

```sh
# Unit tests
./scripts/cf_run.sh "swift build -c release && swift test"

# EEST, 66,652 cases
NEED_EEST=1 ./scripts/cf_run.sh "swift build -c release && .build/release/guillotine-swift-eest --dir \$EEST_DIR --threads 4"

# 45-workload parity and timing against Zig Guillotine
NEED_BENCH=1 ./scripts/cf_run.sh "swift build -c release && python3 scripts/bench_compare.py --workloads /tmp/workloads --swift .build/release/guillotine-swift-bench --zig /tmp/bins/guillotine-compare"
```
