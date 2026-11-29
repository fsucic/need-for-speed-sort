# `nfss_tiger`

Exploratory single-threaded, low-memory Zig 0.16 implementation inspired by [Need for Speed Sort](https://arxiv.org/abs/2607.11850), exported over a C/C++ ABI in [`include/nfss_tiger.h`](include/nfss_tiger.h).

## Properties

- **Single-threaded & fixed memory:** one `664.8 KiB` (`680,704 B`) static thread-local workspace per thread, zero warm heap allocations, zero call-stack recursion.
- **Portable across ARM64 & x86-64:** cache-buffered block scatter, branchless BlockQuicksort, transposed 8×8 sorting networks, and optional AVX-512F `vpcompress` acceleration on AVX-512 targets.
- **Types supported:** `uint64_t`, `int64_t`, `uint32_t`, and IEEE-754 `double` (NaNs placed last, `-0.0`/`+0.0` bit counts preserved).

## Build & Usage

Requires Zig 0.16+.

```bash
cd tiger
zig build -Doptimize=ReleaseFast
```

Emits `zig-out/lib/libnfss_tiger.a` and `zig-out/include/nfss_tiger.h`.

```c
#include "nfss_tiger.h"

nfss_tiger_init_thread();              // optional: warms TLS workspace up front
nfss_tiger_sort_u64(data, len);        // also _i64, _u32, _f64
```

In C++, `#include "nfss_tiger.h"` also provides `nfs_tiger::sort(begin, end)` for contiguous iterators.

## Testing, Fuzzing & Verification

```bash
cd tiger
bash scripts/check.sh                  # TigerStyle audit, workspace check, zero-alloc (macOS), adversarial suite
zig build test                         # ReleaseSafe adversarial suite + comptime Knuth 0-1 proofs
zig build fuzz                         # 16-pattern ReleaseSafe deterministic VOPR fuzzer
zig build fuzz-cov --fuzz=50K          # native Zig 0.16 coverage-guided fuzzer
bash verify/run.sh                     # 6 TLA+ specs, negative mutations, and real-trace conformance
```

## Directory Layout

```text
tiger/
├── build.zig                # Library, tests, fuzzers, and trace generator targets
├── include/
│   └── nfss_tiger.h         # Public C/C++ ABI header
├── src/                     # Core sort modules (zero test/fuzz clutter)
│   ├── nfss_tiger.zig       # C ABI, TLS workspace, bounded WorkStack & dispatch
│   ├── config.zig           # Portable cache-budget geometry & derived params
│   ├── keys.zig             # IEEE-754 order transforms & interval classifiers
│   ├── networks.zig         # SIMD sorting networks, Knuth 0-1 proofs & heapsort
│   ├── simd_qsort.zig       # Canonical BlockQuicksort & AVX-512 vpcompress partitioner
│   ├── scatter.zig          # Unified block scatter (equal-width + piecewise-linear CDF)
│   ├── leaves.zig           # L1/L2 leaf finishers (dense count, active-bit SP-LSD, placement)
│   ├── runs.zig             # Adaptive natural-run merge & Cook-Kim disorder repair
│   └── duplicates.zig       # Unified pre-seeded hash counter (u32 large + u16 leaf)
├── tests/                   # Adversarial tests, VOPR/coverage/libFuzzer, ASan, TSan, zero-alloc
├── verify/                  # TLA+ specs (`specs/`), real execution traces (`traces/`), `run.sh`
└── scripts/                 # TigerStyle auditor (`audit_tigerstyle.py`) & `check.sh`
```
