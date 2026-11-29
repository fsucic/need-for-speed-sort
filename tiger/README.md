# `nfss_tiger`

Exploratory single-threaded, low-memory Zig 0.16 implementation inspired by [Need for Speed Sort](https://arxiv.org/abs/2607.11850), exported over a C/C++ ABI in [`nfss_tiger.h`](nfss_tiger.h).

## Properties

- **Single-threaded & fixed memory:** one `664.8 KiB` (`680,704 B`) static thread-local workspace per thread, zero warm heap allocations, zero call-stack recursion.
- **Portable across ARM64 & x86-64:** shared cache-buffered block scatter, branchless BlockQuicksort, transposed 8×8 sorting networks, and optional AVX-512F `vpcompress` acceleration when compiled on AVX-512 targets.
- **Types supported:** `uint64_t`, `int64_t`, `uint32_t`, and IEEE-754 `double` (NaNs placed last, `-0.0`/`+0.0` bit counts preserved).

## Build & Usage

Requires Zig 0.16+.

```bash
cd tiger
zig build -Doptimize=ReleaseFast
```

This emits `zig-out/lib/libnfss_tiger.a` and `zig-out/include/nfss_tiger.h`.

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
zig build test                         # ReleaseSafe adversarial tests + comptime Knuth 0-1 proofs
zig build fuzz                         # 78,528-case deterministic VOPR fuzzer (16 patterns)
zig build fuzz-cov --fuzz=50K          # native Zig 0.16 coverage-guided fuzzer
bash verify/run_verify.sh              # 6 TLA+ specs, negative mutations, and real-trace conformance
```

C/C++ sanitizer and libFuzzer harnesses live directly in `tiger/`:
- [`test_asan_abi.cpp`](test_asan_abi.cpp): exact-end misaligned ASan + UBSan redzone checks across the C ABI.
- [`test_tsan_tls.cpp`](test_tsan_tls.cpp): multi-threaded TLS isolation check under Zig + Clang TSan.
- [`test_zero_alloc.c`](test_zero_alloc.c): macOS `malloc_logger` zero-allocation proof.
- [`fuzz_libfuzzer.cpp`](fuzz_libfuzzer.cpp): Clang `libFuzzer` + ASan + UBSan harness.

## Layout

- `src/nfss_tiger.zig` — C ABI entry points, bounded `WorkStack`, TLS workspace with ReleaseSafe canaries
- `src/scatter.zig` — piecewise-linear CDF + cache-buffered block scatter
- `src/leaves.zig` — L1/L2 leaf finishers, dense counting, active-bit SP-LSD radix
- `src/runs.zig` — Cook-Kim nearly-sorted repair & in-place block run merge
- `src/duplicates.zig` — equality-bucket peeling & hash-counted heavy-duplicate handling
- `src/simd_qsort.zig` — portable BlockQuicksort + AVX-512F `vpcompress` partitioner
- `src/networks.zig` — transposed 8×8 SIMD sorting networks + comptime Knuth 0-1 proofs
- `src/keys.zig`, `src/config.zig` — IEEE-754 order-preserving key transforms & cache-budget constants
- `verify/` — TLA+ specs, negative mutation configs, and trace conformance harness
