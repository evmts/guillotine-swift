# Cloudflare benchmarks

The verification run used Cloudflare job `60343319b913eff52adde206` on 2026-12-06 UTC, four vCPUs, Linux x86-64 and Swift 6.4.3 in release mode. Both revisions were built from source in that container without a build cache. The earlier revision (`121efbc2`) was reconstructed from the reversed source diff in a separate directory.

## Time relative to Zig

Each cell is a geometric mean of 45 ratios of median transaction times (Swift divided by Zig). Lower is faster. Median is the median of the three round geomeans. Speed is its reciprocal, the direction the fleet board uses (above 1.00× is faster than Zig).

| Mode | Swift revision | Round 1 | Round 2 | Round 3 | Median | Speed vs Zig |
|---|---|---:|---:|---:|---:|---:|
| Warm | Before | 0.890× | 0.845× | 0.956× | 0.890× | 1.124× |
| Warm | After | 0.873× | 0.859× | 0.898× | 0.873× | 1.145× |
| Cold | Before | 1.024× | 0.980× | 1.000× | 1.000× | 1.000× |
| Cold | After | 0.935× | 0.891× | 0.920× | 0.920× | 1.087× |

Cold improved in all three rounds. Warm improved in two rounds of three, and the warm round geomeans of one binary vary by more than the gap between the two binaries, so the warm geomean gain is not established by this run. The per-workload changes below are larger than that noise where the code changed.

Largest warm gains: `precompile_sha256` -33.7%, `counter` -21.6%, `precompile_kzg` -18.3%, `loop_arithmetic` -15.4%, `weth` -14.9%, `precompile_bls12_381` -11.7%. Largest warm losses: `factorial` +13.3%, `balancer_vault` +30.2%, `bswap64_opt` +32.1%, `uniswap_v3_pool` +33.7%. Largest cold gains: `deep_call_revert` -93.1%, `airdrop` -29.4%, `precompile_sha256` -27.7%, `fibonacci` -20.4%, `precompile_kzg` -18.0%, `erc20_transfer` -16.2%. Largest cold losses: `precompile_ecrecover` +9.3%, `usdc_proxy` +31.6%, `fiat_token` +49.2%, `bswap64` +85.8%. Shared-host timings of workloads under a few microseconds move by tens of percent between rounds.

A same-container bisect of the four stacked changes (minimum of 90 samples, one binary per change) attributes cold `deep_call_revert` (110 µs to 8 µs) to the storage change. The mechanism was not isolated. The same bisect shows that tight loops depend on the code layout of the Tier 1 function: the tracing change, which adds no code to that loop, made `factorial` 8% faster on top of `121efbc2` and 11% slower on top of the arithmetic change, and moved `curve_stableswap` by 9%. Three LLVM block-alignment settings (`-align-all-nofallthru-blocks=4` and `=5`, `-align-all-blocks=4`) did not remove this in a 18-workload comparison and were not adopted. Treat single-workload changes under about 10% as layout noise unless the changed code is on that workload's path.

The sprint target was 1.25× faster than Zig. This run measures 1.15× warm and 1.09× cold on the 45-workload suite. The target was not reached.

## 214-workload `evm-hillclimb` suites

One round per suite in Cloudflare job `8757cd74a950a1f4cdcf8ba1`, same binary and Zig reference, `--target-ms 400`. Every workload matched Zig on success, gas and output in both modes.

| Suite | Workloads | Warm time / Zig | Warm speed | Cold time / Zig | Cold speed | Mismatches |
|---|---:|---:|---:|---:|---:|---:|
| `dev` | 214 | 0.886× | 1.129× | 0.853× | 1.172× | 0 |
| `holdout` | 214 | 0.888× | 1.126× | 0.868× | 1.152× | 0 |

## What changed since `121efbc2`

* **Arithmetic.** `PUSH c; SWAP1; DIV` and `MOD` take a divisor prepared at analysis time: zero and powers of two become masks and shifts, and other one-limb divisors carry a Möller–Granlund reciprocal in the schedule. Full-width multiply is column-wise.
* **Storage.** Slots live in a dense append-only array behind an open-addressing bucket array and a 64-line direct-mapped memo. Undo records hold slot indices, so revert does not hash. A journal entry shrank from 72 to 40 bytes.
* **Hashing and logs.** The Keccak permutation is row-wise with rolling parity, with direct 32-byte and 64-byte entry points and a constant for empty input. Logs are RLP-encoded into one flat buffer when emitted.
* **Precompiles.** P256VERIFY reuses its key, point and signature objects per thread. SHA-256 avoids the per-call algorithm fetch. The KZG check moves its scalar multiplication to G1 and precomputes both G2 line tables. BN254 pairing already shared one Miller loop.
* **Tracing.** `--trace` and `--trace-profile` run on a separate specialization of the interpreter. The same-container comparison of the tracing change alone showed no slowdown on the timed path.

## Verification and timing boundaries

* All 106 XCTest cases passed (66 Swift EVM and 40 C interop).
* Each of adaptive, baseline and fused passed 66,652 of 66,652 EEST `tests@v21.0.3` state tests with zero failures. The independent inventory counted 83,559 posts in 10,693 files and excluded only the 16,907 Amsterdam entries.
* Each round compared all 45 workloads warm and cold: 270 of 270 workload, mode and round pairs matched Zig on success, gas and output, for both Swift binaries.
* `scripts/trace_check.py` validated `--trace` and `--trace-profile` for all 45 workloads: 41 step traces (the four workloads above 6 million gas are profiled only) and 90 profiles, warm and cold. It checks field order and types, canonical hex, step numbering, that each `gasCost` equals the gas difference to the next step of the same frame, that the summary equals the untraced result, and that profile counts equal the counts in the step trace.
* The reference binary was the cached ReleaseFast `guillotine-compare`, previously identified as `cbf0abf`, with SHA-256 `03074a2cd7a456aa766641785727d2aef053c341b911460c911e990c6f019ca7`.
* For each pair the harness ran Zig, current Swift and prior Swift consecutively, reversing the order on alternate workloads and rounds. Each process ran a preflight, up to 20 warmups with an adaptive budget, then 15–200 samples targeting 1.5 seconds.
* Warm reuses the machine and can include adaptive promotion. Cold times initialization and simulation against the loaded database. Both exclude teardown. Swift includes the outer object allocation and resets code analysis outside the timer. Zig allocates its outer object before timing. See the [audit](PERF_REVIEW.md) for state isolation and remaining limitations.

## Per-workload medians

Times are the median of three reported round medians, rounded to nanoseconds. Change compares the two Swift columns. The ratio of these medians can differ from a median of round ratios.

### Warm

| Workload | Gas | Zig ns | Before ns | After ns | After / Zig | Change vs before |
|---|---:|---:|---:|---:|---:|---:|
| aggregation_router_v6 | 321324 | 130490 | 120481 | 120216 | 0.92× | -0.2% |
| airdrop | 23435 | 576 | 320 | 300 | 0.52× | -6.2% |
| balancer_vault | 77348 | 24742 | 22264 | 28983 | 1.17× | +30.2% |
| bswap64 | 21986 | 741 | 530 | 531 | 0.72× | +0.2% |
| bswap64_opt | 21836 | 751 | 470 | 621 | 0.83× | +32.1% |
| burntpix | 92399448 | 28176597 | 26457047 | 28379121 | 1.01× | +7.3% |
| cold_large_contract | 21036 | 440 | 160 | 160 | 0.36× | +0.0% |
| counter | 43363 | 1036 | 370 | 290 | 0.28× | -21.6% |
| curve_3pool | 55057 | 8613 | 13676 | 12394 | 1.44× | -9.4% |
| curve_stableswap | 157780 | 30306 | 48268 | 47852 | 1.58× | -0.9% |
| curve_tricrypto2 | 100307 | 21628 | 30125 | 29429 | 1.36× | -2.3% |
| deep_call_revert | 745513 | 14576 | 6154 | 5834 | 0.40× | -5.2% |
| entry_point_v0_7 | 251245 | 149218 | 168378 | 163365 | 1.09× | -3.0% |
| erc20_transfer | 13529850 | 5707002 | 6678731 | 5958630 | 1.04× | -10.8% |
| factorial | 87203 | 12654 | 14862 | 16840 | 1.33× | +13.3% |
| fiat_token | 23445 | 616 | 311 | 330 | 0.54× | +6.1% |
| fibonacci | 84203 | 19003 | 14221 | 15684 | 0.83× | +10.3% |
| hash_10k | 2572907 | 3276862 | 4085710 | 3642270 | 1.11× | -10.9% |
| loop_arithmetic | 154141 | 52238 | 59114 | 50020 | 0.96× | -15.4% |
| loop_create2_deploy | 1103743 | 68758 | 30716 | 29384 | 0.43× | -4.3% |
| loop_keccak_unique | 199200 | 592930 | 695458 | 637842 | 1.08× | -8.3% |
| loop_memory | 143910 | 40416 | 46875 | 44587 | 1.10× | -4.9% |
| loop_staticcall | 68576 | 23695 | 28814 | 27191 | 1.15× | -5.6% |
| loop_storage | 427409 | 24222 | 30241 | 30300 | 1.25× | +0.2% |
| loop_transient_storage | 540116 | 84842 | 75368 | 70286 | 0.83× | -6.7% |
| onchain_lm_v2 | 456640284 | 166640563 | 197092063 | 193722717 | 1.16× | -1.7% |
| precompile_bls12_381 | 29320 | 3325 | 4446 | 3926 | 1.18× | -11.7% |
| precompile_bn254_pairing | 140120 | 582810 | 829118 | 804758 | 1.38× | -2.9% |
| precompile_ecrecover | 25676 | 28202 | 39554 | 37812 | 1.34× | -4.4% |
| precompile_kzg | 73988 | 910712 | 1318824 | 1077607 | 1.18× | -18.3% |
| precompile_modexp | 3699628 | 1302820 | 1358088 | 1339264 | 1.03× | -1.4% |
| precompile_p256verify | 30460 | 52444 | 64847 | 59624 | 1.14× | -8.1% |
| precompile_sha256 | 61900 | 1072 | 1918 | 1272 | 1.19× | -33.7% |
| push0_proxy | 23652 | 681 | 191 | 210 | 0.31× | +9.9% |
| seaport | 24051 | 911 | 621 | 626 | 0.69× | +0.8% |
| snailtracer | 205087902 | 34991112 | 41212596 | 44128282 | 1.26× | +7.1% |
| succinct_staking | 49735 | 4257 | 4802 | 4496 | 1.06× | -6.4% |
| uniswap_v2_pair | 23568 | 631 | 380 | 371 | 0.59× | -2.4% |
| uniswap_v3_pool | 79765 | 7927 | 8978 | 12003 | 1.51× | +33.7% |
| uniswap_v4_pool_manager | 100521 | 10256 | 6244 | 6345 | 0.62× | +1.6% |
| univ2_router | 22601 | 801 | 631 | 661 | 0.83× | +4.8% |
| universal_router | 116932 | 32218 | 30872 | 30265 | 0.94× | -2.0% |
| usdc_proxy | 25644 | 630 | 381 | 361 | 0.57× | -5.2% |
| usdt | 41285 | 3014 | 2874 | 2684 | 0.89× | -6.6% |
| weth | 51318 | 1978 | 1878 | 1598 | 0.81× | -14.9% |

### Cold

| Workload | Gas | Zig ns | Before ns | After ns | After / Zig | Change vs before |
|---|---:|---:|---:|---:|---:|---:|
| aggregation_router_v6 | 321324 | 281072 | 195212 | 202590 | 0.72× | +3.8% |
| airdrop | 23435 | 1082 | 1092 | 771 | 0.71× | -29.4% |
| balancer_vault | 77348 | 62318 | 68392 | 67060 | 1.08× | -1.9% |
| bswap64 | 21986 | 1192 | 871 | 1618 | 1.36× | +85.8% |
| bswap64_opt | 21836 | 1142 | 951 | 972 | 0.85× | +2.2% |
| burntpix | 92399448 | 28728615 | 28075315 | 29110794 | 1.01× | +3.7% |
| cold_large_contract | 21036 | 551 | 320 | 330 | 0.60× | +3.1% |
| counter | 43363 | 971 | 451 | 451 | 0.46× | +0.0% |
| curve_3pool | 55057 | 17372 | 26210 | 24132 | 1.39× | -7.9% |
| curve_stableswap | 157780 | 45884 | 64667 | 68027 | 1.48× | +5.2% |
| curve_tricrypto2 | 100307 | 76816 | 57486 | 58338 | 0.76× | +1.5% |
| deep_call_revert | 745513 | 109234 | 116300 | 8072 | 0.07× | -93.1% |
| entry_point_v0_7 | 251245 | 194241 | 197452 | 201036 | 1.03× | +1.8% |
| erc20_transfer | 13529850 | 6562547 | 6881946 | 5769221 | 0.88× | -16.2% |
| factorial | 87203 | 14191 | 19018 | 18097 | 1.28× | -4.8% |
| fiat_token | 23445 | 1412 | 712 | 1062 | 0.75× | +49.2% |
| fibonacci | 84203 | 17706 | 22289 | 17742 | 1.00× | -20.4% |
| hash_10k | 2572907 | 3477523 | 4803773 | 4388250 | 1.26× | -8.6% |
| loop_arithmetic | 154141 | 52203 | 61432 | 53560 | 1.03× | -12.8% |
| loop_create2_deploy | 1103743 | 70706 | 36295 | 30902 | 0.44× | -14.9% |
| loop_keccak_unique | 199200 | 603671 | 676440 | 641132 | 1.06× | -5.2% |
| loop_memory | 143910 | 40356 | 60176 | 54086 | 1.34× | -10.1% |
| loop_staticcall | 68576 | 27431 | 28734 | 29384 | 1.07× | +2.3% |
| loop_storage | 427409 | 32398 | 30796 | 28453 | 0.88× | -7.6% |
| loop_transient_storage | 540116 | 85258 | 75303 | 71362 | 0.84× | -5.2% |
| onchain_lm_v2 | 456640284 | 175822369 | 194563409 | 198834177 | 1.13× | +2.2% |
| precompile_bls12_381 | 29320 | 3410 | 4026 | 4016 | 1.18× | -0.2% |
| precompile_bn254_pairing | 140120 | 554056 | 809514 | 798788 | 1.44× | -1.3% |
| precompile_ecrecover | 25676 | 28323 | 38072 | 41613 | 1.47× | +9.3% |
| precompile_kzg | 73988 | 918514 | 1260726 | 1034292 | 1.13× | -18.0% |
| precompile_modexp | 3699628 | 1250767 | 1336690 | 1339124 | 1.07× | +0.2% |
| precompile_p256verify | 30460 | 50421 | 64111 | 65434 | 1.30× | +2.1% |
| precompile_sha256 | 61900 | 1392 | 1482 | 1072 | 0.77× | -27.7% |
| push0_proxy | 23652 | 601 | 310 | 301 | 0.50× | -2.9% |
| seaport | 24051 | 1868 | 952 | 931 | 0.50× | -2.2% |
| snailtracer | 205087902 | 42679578 | 52600493 | 52537569 | 1.23× | -0.1% |
| succinct_staking | 49735 | 17086 | 12684 | 11928 | 0.70× | -6.0% |
| uniswap_v2_pair | 23568 | 1062 | 881 | 881 | 0.83× | +0.0% |
| uniswap_v3_pool | 79765 | 14296 | 16284 | 16776 | 1.17× | +3.0% |
| uniswap_v4_pool_manager | 100521 | 7301 | 9394 | 9143 | 1.25× | -2.7% |
| univ2_router | 22601 | 1552 | 1893 | 1953 | 1.26× | +3.2% |
| universal_router | 116932 | 65784 | 38388 | 38488 | 0.59× | +0.3% |
| usdc_proxy | 25644 | 1162 | 1096 | 1442 | 1.24× | +31.6% |
| usdt | 41285 | 3906 | 4346 | 4166 | 1.07× | -4.1% |
| weth | 51318 | 2474 | 2384 | 2308 | 0.93× | -3.2% |

## Earlier optimization history

Each step was measured on Cloudflare against the same Zig binary. The geomeans are from the run made at that step, so compare neighbors, not distant rows.

| Step | Warm | Cold |
|---|---:|---:|
| First correct build: whole-contract Tier 1 analysis, `Dictionary` state | 1.48x | 2.27x |
| Lazy Tier 1 compilation, local JUMPDEST validation, on-stack replacement, open-addressing state tables | 1.10x | 1.13x |
| Top-of-stack register caching, 128-bit carry chains, more superinstructions | 0.88x | 1.14x |
| Compile only executed basic blocks; demote on-stack-replaced frames at cold blocks; threaded dispatch; scalar limb stores; division in C | 0.91x | 1.02x |
| Indexed-load, signed-shift and paired-DUP superinstructions; schedule safety fixes (`121efbc2`) | 0.94x | 1.00x |

Findings that generalize to other Swift interpreters:

1. **`a.addingReportingOverflow(b)` chains joined with `||` compile to branches.** Routing 256-bit add, subtract and compare through `UInt128` halves gives `ADD/ADC` and `SUB/SBB` chains. `snailtracer` went from 107 ms to 40 ms.
2. **`UInt64.dividingFullWidth` compiles to the `__udivti3` library call**, not the `DIV` instruction. Division moved to C (`Sources/CEvmDeps/uint256.c`) with inline `divq`. `loop_arithmetic` went from 97 µs to 53 µs.
3. **A vector load of a word whose limbs were stored one at a time cannot be store-forwarded.** `perf` showed 58% of the Tier 1 loop on one `vptest ymm`. `-vectorize-slp=false -combiner-store-merging=false` keeps words as four scalar limbs.
4. **LLVM 20 stopped tail-duplicating large `switch` dispatch blocks.** `-tail-dup-pred-size`, `-tail-dup-succ-size` and `-tail-dup-indirect-size` restore one indirect jump per handler (131 instead of 2).
6. **Inlining a storage fast path into the Tier 1 loop cost more than it saved.** A warm-SLOAD memo hit inlined into the handler made `loop_storage` 7% faster and `snailtracer`, `burntpix` and `fibonacci` 6–7% slower in the same container. The host call stays out of line.
7. **A reciprocal pays only when it is computed at analysis time.** For `PUSH c; SWAP1; DIV` the compiler stores the Möller–Granlund reciprocal in the schedule (`loop_arithmetic` −26%). Computing it at run time for one-limb divisors was 3–5% slower than `divq`.
5. **Compiling code that never runs dominated cold DeFi transactions.** Ending each Tier 1 unit at `JUMPI` and writing the fall-through over its stub on first use halved cold time on router workloads.

## Reproduce

Run the current revision in one clean container.

```sh
NEED_EEST=1 NEED_BENCH=1 ./scripts/cf_run.sh 'bash scripts/verify.sh'
```

For a paired comparison at the audited revision, the following command also reconstructs the previous source in the container. Run from the repository root with a clean working copy. The temporary patch contains source only.

```sh
(
  set -eu
  diff_file=$(mktemp ./baseline.XXXXXX)
  trap 'rm -f "$diff_file"' EXIT
  jj diff --git --from 121efbc2 --to @ Sources > "$diff_file"
  NEED_EEST=1 NEED_BENCH=1 ./scripts/cf_run.sh "
    mkdir /tmp/before
    cp -R Package.swift Sources Tests /tmp/before/
    cd /tmp/before
    command -v patch || apt-get install -qq -y patch
    patch -R -p1 < /work/$diff_file
    swift build -c release --product guillotine-swift-bench
    cd /work
    bash scripts/verify.sh --before /tmp/before/.build/release/guillotine-swift-bench"
)
```
