# Formal Verification (`everystate` TLA+ Model Checking + Trace Conformance)

All six core state machines of `nfss_tiger` are model-checked exhaustively with
[`everystate`](https://github.com/mattzcarey/everystate) (TLA+ / TLC-compatible checker, zero Java required),
validated against negative fault-injection mutations, and checked for trace conformance (`everystate conform`)
against real compiled Zig runs (`ReleaseSafe` with canaries active).

## One-Command Runner

```bash
bash tiger/verify/run_verify.sh
```

## Verified Specifications, Action-to-Code Mapping, Bounds & Assumptions

| Spec | Code Mapped | Bounds Checked | Safety & Liveness Properties | Negative Mutation (Confirmed Exit 12) |
|---|---|---|---|---|
| [`BlockScatter.tla`](BlockScatter.tla) | `tiger/src/scatter.zig`: `ClassifyStep`, `SetupPointers`, `PermutePickNext`, `PermuteSwapStep`, `WriteMarginStep` (all 4 branches) | `N=8, K=3, B=3` (all `3^8 = 6,561` bucket assignments; `128,226` distinct states, depth 22) + real Zig conformance at `N=70, K=32, B=3` (`BlockScatterReal.tla`) | `TypeOK`, `FlushNeverOverwritesUnread`, `MarginAssertionsHold`, `AtMostOneOverflow`, `BucketsPartitioned`, `EventuallyDone` | `BlockScatterBroken.cfg` (`FaultMode="FirstOverflowBucket"`): fails `AtMostOneOverflow` on `<<1,1,1,1,2,2,2,2>>` |
| [`TlsWorkspaceCanary.tla`](TlsWorkspaceCanary.tla) | `tiger/src/nfss_tiger.zig`: `InitThread`, `BeginSort`, `AcquireScratch`/`ReleaseScratch`, `EndSort` | `MaxCalls=4`, all 4 types × 3 union views (`73` distinct states, depth 6) | `TypeOK`, `NeverAbortsOnValidCalls`, `CanariesMatchActiveType`, `IdleMeansNoActiveScratch`, `EventuallyIdle` | `TlsWorkspaceCanaryBroken.cfg` (`UseLayoutTag=FALSE`): fails `NeverAbortsOnValidCalls` on `InitThread -> BeginSort("u32")` |
| [`WorkStack.tla`](WorkStack.tla) | `tiger/src/nfss_tiger.zig`: `drainWorkStack`, `enqueueLargeChild`, `partitionAndDispatch`, `dispatchChildren`, `prioritizeLargestWave` | `N=10, LeafCap=3, WorkStackCap=3, StagnantMax=2` (`118` distinct states, depth 6) | `TypeOK`, `StackBounded`, `StagnantBounded`, `DisjointPartitionCoverage`, `DoneImpliesAllSorted`, `EventuallyDone` | `WorkStackBroken.cfg` (`EnforceStagnantFallback=FALSE`): fails `StagnantBounded` at depth 4 |
| [`CookKimExtract.tla`](CookKimExtract.tla) | `tiger/src/runs.zig`: `cookKimExtractAndMerge`, `handleCookKimDrop`, 3-drop unwind loop + mid-unwind bailout `@memcpy` | `N=7, MaxVal=3, MaxDisplaced=4` (all `3^7 = 2,187` input arrays; `17,586` distinct states, depth 10) | `TypeOK`, `KeptNonDecreasing`, `CountInvariant`, `MultisetConserved`, `EventuallyTerminates` | `CookKimExtractBroken.cfg` (`RestoreOnUnwindBailout=FALSE`): fails `MultisetConserved` on `<<2,3,2,1,1,1,1>>` |
| [`CdfMonotonicity.tla`](CdfMonotonicity.tla) | `tiger/src/scatter.zig`: fixed-point integer piecewise-linear CDF table construction and lookup | `S=4, B=4, Span=15, FracScale=8, CoordScale=4, SampleN=4` | `TypeOK`, `SegIdxInBounds`, `ExactEndpoints`, `BoundsSafe`, `Monotone`, `EventuallyBuilt` | `CdfMonotonicityBroken.cfg` (`UseCorrectMaxCoord=FALSE`): fails `BoundsSafe` on off-by-one max coordinate |
| [`SplitOrdered.tla`](SplitOrdered.tla) | `tiger/src/runs.zig`: `splitOrderedIterative` (Sedgewick push-larger-first stack bounding + imbalance fallback) | `N=12, TargetChunk=3, BalanceDiv=4, MaxLogDepth=3` | `TypeOK`, `LogStackBounded`, `DisjointCoverage`, `DoneImpliesAllSorted`, `EventuallyDone` | `SplitOrderedBroken.cfg` (`PushLargerFirst=FALSE`): fails `LogStackBounded` |

## Scope & Orthogonal Verification

Model checking verifies the **design invariants** at the stated finite bounds. Codegen, SIMD intrinsics, IEEE-754 bit behavior, memory safety, and thread safety are covered orthogonally by:

1. `everystate conform` on real `ReleaseSafe` Zig execution traces (`tiger/src/conform_traces.zig`, including `N=70, K=32` real `BlockScatter` overflow),
2. Compile-time Knuth 0-1 principle + `-0.0`/`+0.0` preservation proofs (`tiger/src/networks.zig`),
3. Deterministic `ReleaseSafe` VOPR fuzzing across 16 adversarial patterns (`tiger/src/fuzz_vopr.zig`),
4. Native Zig coverage-guided fuzzing (`tiger/src/test_fuzz_cov.zig`) and Clang `libFuzzer + ASan + UBSan` (`tiger/fuzz_libfuzzer.cpp`),
5. Exact-end misaligned `ASan + UBSan` (`tiger/test_asan_abi.cpp`), full Zig + Clang `TSan` (`tiger/test_tsan_tls.cpp`), and macOS `malloc_logger` zero-allocation checking (`tiger/test_zero_alloc.c`).
