# Autoresearch Session: `nfss_tiger` Sub-896 KiB Cross-Architecture Optimization

## Objective
Maximize single-core, single-threaded sorting throughput across **both** Apple Silicon (M4 Max ARM64) and AMD EPYC Zen 5 (x86-64) while cutting total static workspace memory to **`<= 896 KiB` (`917,504` bytes)** — strictly matching or beating Filip Ljubic's new `nfss_r5.h` (`classic5`) and `nfss_radix_lowmem2.h` (`lowmem2`) using **clean, explainable, mathematical/algorithmic improvements** first (and minimal portable/dynamic arch tuning only where warranted).

## Hard Guardrails (Every `keep` MUST pass `checks.sh`)
1. **1 CPU, 1 thread** (zero threads, zero atomics, zero OpenMP).
2. **Workspace `<= 896 KiB` (`917,504` bytes)** static fixed scratch (from Round 1 v11 onward), **0 warm dynamic allocations**, **`< 4 KiB` call stack**, **0 recursion**.
3. **Strict TigerStyle** (`tiger/scripts/audit_tigerstyle.py`): `<= 70` lines/fn, `>= 2.00` assertions/fn, 0 tautologies, 0 recursion, 0 heap allocs.
4. **100% correctness**: all 34 distributions + all 8 bit-exact/IEEE `edge_*` distributions across `u64,i64,u32,f64`, adversarial tests, zero-alloc test, and `everystate` TLA+ formal proofs + trace conformance (`tiger/verify/run_verify.sh`).

## Metrics
- **Primary (`higher is better`)**: `xarch_gm_vs_best_filip` — geometric mean of `min(classic5, lowmem2) / tiger` across 28 representative cells × 2 architectures (56 arch-cells: `10K`, `100K`, `10M`, `100M` incl. all 4 real SOSD datasets & `f64`).
- **Secondary**: `ws_bytes`, `m4_gm_vs_best`, `zen5_gm_vs_best`, `m4_10k`, `zen5_10k`, `m4_osm_100m`, `zen5_osm_100m`, `m4_unif_100m`, `zen5_unif_100m`.

## Files in Scope
- `tiger/src/{config,keys,networks,runs,duplicates,scatter,leaves,nfss_tiger}.zig`
- `tiger/verify/*.{tla,cfg,sh}` & `tiger/src/conform_traces.zig`

## Planned Rounds
- **Round 1 (v11)**: Sub-896 KiB workspace + lazy page touch + 1-check `u32`-count hash table + 8-key SIMD Cook-Kim & iterative `split_ordered` + branch-predicted `tail1` merge + non-leaf dense counting + sparse-leaf `overflow` spill + zero-fat `10K` path.
- **Round 2 (v12)**: In-word zero-space staging (`half_scatter` + `PackedRange`) fused into 2-digit counting radix leaf + `OR^AND` zero-entropy digit skipping + fused Herf `f64` bijection + Bresenham division-free inverse bounds + cache-set padding / inline block swaps.
- **Round 3 (v13)**: Skew-gated Eytzinger 255-splitter tree (`IPS4o`) vs 256-knot piecewise-linear CDF (`Learned Sort 2.0`) to crack `osm` (45.1x skew) & extreme skew + equality-bucket short-circuit.
- **Round 4 (v14)**: Portable SIMD sorting/offset-page networks (32-wide AVX-512 / 8-wide NEON + `VQSort`/`AlphaDev` base cases) + expanded TLA+ & comptime 0-1 formal proofs.
