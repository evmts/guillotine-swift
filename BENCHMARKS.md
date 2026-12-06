# Cloudflare benchmarks

The clean verification run used Cloudflare job `da00a7e84073aa9a30cb3c91` on 2026-12-06 UTC, four vCPUs, Linux x86-64 and Swift 6.4.3 in release mode. Both revisions were built from source without a build cache. The earlier revision was reconstructed from the parent diff in a separate directory inside the container.

## Time relative to Zig

Each cell is a geometric mean of 45 ratios of median transaction times (Swift divided by Zig). Lower is faster. The last column takes the median of three round geomeans. Before is `4a393844`. Its previously published results were 0.913–0.929× warm and 0.994–1.015× cold.

| Mode | Swift revision | Round 1 | Round 2 | Round 3 | Median |
|---|---|---:|---:|---:|---:|
| Warm | Before | 0.933× | 0.948× | 0.961× | 0.948× |
| Warm | After | 0.943× | 0.934× | 0.958× | 0.943× |
| Cold | Before | 1.040× | 1.030× | 1.075× | 1.040× |
| Cold | After | 1.011× | 0.978× | 1.002× | 1.002× |

The median round geomean fell 0.5% warm and 3.7% cold relative to the paired baseline. The warm change is smaller than the variation between rounds. Cold improved in all three rounds. Against Zig, Swift took about 6% less time warm and was effectively even cold.

Warm median times fell 17.4% on `onchain_lm_v2`, 17.0% on `factorial` and 16.6% on `loop_arithmetic`. Results were mixed elsewhere. Warm `hash_10k` rose 40.8%, warm `bswap64_opt` rose 73.0% and cold `loop_storage` rose 63.2%. These shared-host measurements do not isolate the causes.

A separate three-round comparison before the CLI lifetime fix (job `0a70dfdbe39db629445d8a58`) also had zero mismatches. The median geomeans moved from 0.952× to 0.924× warm and 1.016× to 0.990× cold. Warm `hash_10k` fell 0.8% and cold `loop_storage` fell 16.5% in that run. Both reversed direction in the final run. The three arithmetic improvements above held across both runs.

## Verification and timing boundaries

* All 76 XCTest cases passed (43 Swift EVM and 33 C interop).
* Each of adaptive, baseline and fused passed 66,652 of 66,652 EEST `tests@v21.0.3` state tests with zero failures. The independent inventory counted 83,559 posts in 10,693 files and excluded only the 16,907 Amsterdam entries.
* Each round compared all 45 workloads warm and cold. Both Swift binaries matched Zig on success, gas and output for all 90 pairs in each round. No result was selected based on timing.
* The reference binary was the cached ReleaseFast `guillotine-compare`, previously identified as `cbf0abf`, with SHA-256 `03074a2cd7a456aa766641785727d2aef053c341b911460c911e990c6f019ca7`.
* For each pair the harness ran Zig, current Swift and prior Swift consecutively, reversing the order on alternate workloads and rounds. Each process ran a preflight, up to 20 warmups with an adaptive budget, then 15–200 samples targeting 1.5 seconds.
* Warm reuses the machine and can include adaptive promotion. Cold times initialization and simulation against the loaded database. Both exclude teardown. Swift includes the outer object allocation and resets code analysis outside the timer. Zig allocates its outer object before timing. See the [audit](PERF_REVIEW.md) for state isolation and remaining limitations.

## Per-workload medians

Times are the median of three reported round medians, rounded to nanoseconds. Change compares the two Swift columns. The ratio of these medians can differ from a median of round ratios.

### Warm

| Workload | Gas | Zig ns | Before ns | After ns | After / Zig | Change vs before |
|---|---:|---:|---:|---:|---:|---:|
| aggregation_router_v6 | 321324 | 148020 | 143416 | 150410 | 1.02× | +4.9% |
| airdrop | 23435 | 730 | 400 | 350 | 0.48× | -12.5% |
| balancer_vault | 77348 | 37046 | 36075 | 36134 | 0.98× | +0.2% |
| bswap64 | 21986 | 691 | 430 | 470 | 0.68× | +9.3% |
| bswap64_opt | 21836 | 900 | 370 | 640 | 0.71× | +73.0% |
| burntpix | 92399448 | 23613261 | 27760829 | 26887113 | 1.14× | -3.1% |
| cold_large_contract | 21036 | 500 | 160 | 220 | 0.44× | +37.5% |
| counter | 43363 | 860 | 309 | 330 | 0.38× | +6.8% |
| curve_3pool | 55057 | 10105 | 15010 | 14670 | 1.45× | -2.3% |
| curve_stableswap | 157780 | 25225 | 51110 | 41930 | 1.66× | -18.0% |
| curve_tricrypto2 | 100307 | 25425 | 33060 | 29285 | 1.15× | -11.4% |
| deep_call_revert | 745513 | 15240 | 7120 | 5390 | 0.35× | -24.3% |
| entry_point_v0_7 | 251245 | 158850 | 215780 | 192590 | 1.21× | -10.7% |
| erc20_transfer | 13529850 | 6053260 | 6517271 | 6446066 | 1.06× | -1.1% |
| factorial | 87203 | 13635 | 19730 | 16380 | 1.20× | -17.0% |
| fiat_token | 23445 | 700 | 360 | 350 | 0.50× | -2.8% |
| fibonacci | 84203 | 12080 | 12670 | 13310 | 1.10× | +5.1% |
| hash_10k | 2572907 | 3376593 | 3918974 | 5518240 | 1.63× | +40.8% |
| loop_arithmetic | 154141 | 59501 | 80096 | 66825 | 1.12× | -16.6% |
| loop_create2_deploy | 1103743 | 62500 | 33305 | 36120 | 0.58× | +8.5% |
| loop_keccak_unique | 199200 | 585566 | 973626 | 960181 | 1.64× | -1.4% |
| loop_memory | 143910 | 39840 | 45974 | 41795 | 1.05× | -9.1% |
| loop_staticcall | 68576 | 31755 | 28794 | 33895 | 1.07× | +17.7% |
| loop_storage | 427409 | 27220 | 34426 | 24185 | 0.89× | -29.7% |
| loop_transient_storage | 540116 | 71710 | 94920 | 95530 | 1.33× | +0.6% |
| onchain_lm_v2 | 456640284 | 159687770 | 224346357 | 185220442 | 1.16× | -17.4% |
| precompile_bls12_381 | 29320 | 2980 | 3420 | 4010 | 1.35× | +17.3% |
| precompile_bn254_pairing | 140120 | 596205 | 990566 | 789890 | 1.32× | -20.3% |
| precompile_ecrecover | 25676 | 27495 | 36085 | 36700 | 1.33× | +1.7% |
| precompile_kzg | 73988 | 950456 | 1274476 | 1307581 | 1.38× | +2.6% |
| precompile_modexp | 3699628 | 1815292 | 1643622 | 1242311 | 0.68× | -24.4% |
| precompile_p256verify | 30460 | 49561 | 65156 | 63175 | 1.27× | -3.0% |
| precompile_sha256 | 61900 | 1240 | 1880 | 1820 | 1.47× | -3.2% |
| push0_proxy | 23652 | 410 | 270 | 210 | 0.51× | -22.2% |
| seaport | 24051 | 880 | 720 | 805 | 0.91× | +11.8% |
| snailtracer | 205087902 | 35055186 | 43982119 | 44063393 | 1.26× | +0.2% |
| succinct_staking | 49735 | 3610 | 5120 | 5210 | 1.44× | +1.8% |
| uniswap_v2_pair | 23568 | 870 | 490 | 380 | 0.44× | -22.4% |
| uniswap_v3_pool | 79765 | 6365 | 10140 | 10020 | 1.57× | -1.2% |
| uniswap_v4_pool_manager | 100521 | 8125 | 5555 | 5490 | 0.68× | -1.2% |
| univ2_router | 22601 | 940 | 720 | 730 | 0.78× | +1.4% |
| universal_router | 116932 | 40505 | 37685 | 34345 | 0.85× | -8.9% |
| usdc_proxy | 25644 | 730 | 400 | 500 | 0.68× | +25.0% |
| usdt | 41285 | 4460 | 2510 | 3305 | 0.74× | +31.7% |
| weth | 51318 | 2300 | 2340 | 2345 | 1.02× | +0.2% |

### Cold

| Workload | Gas | Zig ns | Before ns | After ns | After / Zig | Change vs before |
|---|---:|---:|---:|---:|---:|---:|
| aggregation_router_v6 | 321324 | 315056 | 204170 | 238166 | 0.76× | +16.7% |
| airdrop | 23435 | 1360 | 1170 | 1170 | 0.86× | +0.0% |
| balancer_vault | 77348 | 79240 | 77480 | 83625 | 1.06× | +7.9% |
| bswap64 | 21986 | 1420 | 1420 | 1300 | 0.92× | -8.5% |
| bswap64_opt | 21836 | 1620 | 1560 | 840 | 0.52× | -46.2% |
| burntpix | 92399448 | 27158384 | 29612756 | 39463434 | 1.45× | +33.3% |
| cold_large_contract | 21036 | 680 | 400 | 450 | 0.66× | +12.5% |
| counter | 43363 | 1189 | 616 | 620 | 0.52× | +0.6% |
| curve_3pool | 55057 | 17456 | 38280 | 28635 | 1.64× | -25.2% |
| curve_stableswap | 157780 | 49365 | 86845 | 72095 | 1.46× | -17.0% |
| curve_tricrypto2 | 100307 | 85820 | 69415 | 86370 | 1.01× | +24.4% |
| deep_call_revert | 745513 | 136601 | 140925 | 130820 | 0.96× | -7.2% |
| entry_point_v0_7 | 251245 | 264340 | 217090 | 210730 | 0.80× | -2.9% |
| erc20_transfer | 13529850 | 7103331 | 6590441 | 6440666 | 0.91× | -2.3% |
| factorial | 87203 | 14060 | 23715 | 14800 | 1.05× | -37.6% |
| fiat_token | 23445 | 1180 | 640 | 629 | 0.53× | -1.7% |
| fibonacci | 84203 | 14730 | 18444 | 18360 | 1.25× | -0.5% |
| hash_10k | 2572907 | 3529793 | 4894879 | 4811574 | 1.36× | -1.7% |
| loop_arithmetic | 154141 | 62095 | 89895 | 68780 | 1.11× | -23.5% |
| loop_create2_deploy | 1103743 | 67835 | 36880 | 34540 | 0.51× | -6.3% |
| loop_keccak_unique | 199200 | 619736 | 681530 | 660665 | 1.07× | -3.1% |
| loop_memory | 143910 | 38265 | 49854 | 46815 | 1.22× | -6.1% |
| loop_staticcall | 68576 | 25960 | 39640 | 35880 | 1.38× | -9.5% |
| loop_storage | 427409 | 28240 | 26460 | 43195 | 1.53× | +63.2% |
| loop_transient_storage | 540116 | 71785 | 126980 | 76416 | 1.06× | -39.8% |
| onchain_lm_v2 | 456640284 | 172962142 | 222992886 | 189790637 | 1.10× | -14.9% |
| precompile_bls12_381 | 29320 | 3530 | 4040 | 4620 | 1.31× | +14.4% |
| precompile_bn254_pairing | 140120 | 556415 | 1009271 | 749561 | 1.35× | -25.7% |
| precompile_ecrecover | 25676 | 25424 | 37740 | 38115 | 1.50× | +1.0% |
| precompile_kzg | 73988 | 900241 | 1750902 | 1332271 | 1.48× | -23.9% |
| precompile_modexp | 3699628 | 1314286 | 1616401 | 1219231 | 0.93× | -24.6% |
| precompile_p256verify | 30460 | 47665 | 65140 | 65340 | 1.37× | +0.3% |
| precompile_sha256 | 61900 | 1270 | 2010 | 1910 | 1.50× | -5.0% |
| push0_proxy | 23652 | 690 | 450 | 271 | 0.39× | -39.8% |
| seaport | 24051 | 1590 | 1340 | 860 | 0.54× | -35.8% |
| snailtracer | 205087902 | 40051485 | 51783166 | 57136600 | 1.43× | +10.3% |
| succinct_staking | 49735 | 21850 | 16165 | 14520 | 0.66× | -10.2% |
| uniswap_v2_pair | 23568 | 1400 | 1120 | 1280 | 0.91× | +14.3% |
| uniswap_v3_pool | 79765 | 14490 | 24760 | 22060 | 1.52× | -10.9% |
| uniswap_v4_pool_manager | 100521 | 8950 | 12245 | 11550 | 1.29× | -5.7% |
| univ2_router | 22601 | 1909 | 1610 | 2560 | 1.34× | +59.0% |
| universal_router | 116932 | 88570 | 54305 | 50610 | 0.57× | -6.8% |
| usdc_proxy | 25644 | 1600 | 1010 | 960 | 0.60× | -5.0% |
| usdt | 41285 | 3470 | 5410 | 4095 | 1.18× | -24.3% |
| weth | 51318 | 3096 | 2200 | 2200 | 0.71× | +0.0% |

## Earlier optimization history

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
  jj diff --git --from 4a393844 --to @ Sources > "$diff_file"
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
