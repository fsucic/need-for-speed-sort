# Formal Verification (`everystate` TLA+ Model Checking + Trace Conformance)

All six core state machines of `nfss_tiger` are model-checked exhaustively with
[`everystate`](https://github.com/mattzcarey/everystate) (TLA+ / TLC-compatible checker, zero Java required),
validated against negative fault-injection mutations, and checked for trace conformance (`everystate conform`)
against real compiled Zig runs (`ReleaseSafe` with canaries active).

## One-Command Runner

```bash
bash tiger/verify/run.sh
```

## Verified Specifications

| Spec | Code Mapped | Bounds Checked | Safety & Liveness Properties | Negative Mutation (Confirmed Exit 12) |
|---|---|---|---|---|
| [`specs/BlockScatter.tla`](specs/BlockScatter.tla) | `src/scatter.zig`: `partition`, `setupPointers`, `permuteBlocks`, `advanceSwapStep`, `writeMargins` | `N=8, K=3, B=3` (`128,226` states, depth 22) + real Zig conformance at `N=70, K=32, B=3` (`specs/BlockScatterReal.tla`) | `TypeOK`, `FlushNeverOverwritesUnread`, `MarginAssertionsHold`, `AtMostOneOverflow`, `BucketsPartitioned`, `EventuallyDone` | `specs/BlockScatterBroken.cfg` (`FaultMode="FirstOverflowBucket"`): fails `AtMostOneOverflow` |
| [`specs/TlsWorkspaceCanary.tla`](specs/TlsWorkspaceCanary.tla) | `src/nfss_tiger.zig`: `nfss_tiger_init_thread`, `getTlsWorkspace`, `ScratchMem` union, exit canary check | `MaxCalls=4`, all 4 types × 3 union views (`73` states, depth 6) | `TypeOK`, `NeverAbortsOnValidCalls`, `CanariesMatchActiveType`, `IdleMeansNoActiveScratch`, `EventuallyIdle` | `specs/TlsWorkspaceCanaryBroken.cfg` (`UseLayoutTag=FALSE`): fails `NeverAbortsOnValidCalls` |
| [`specs/WorkStack.tla`](specs/WorkStack.tla) | `src/nfss_tiger.zig`: `drainWorkStack`, `enqueueLargeChild`, `partitionAndDispatch`, `dispatchChildren`, `prioritizeLargestWave` | `N=10, LeafCap=3, WorkStackCap=3, StagnantMax=2` (`118` states, depth 6) | `TypeOK`, `StackBounded`, `StagnantBounded`, `DisjointPartitionCoverage`, `DoneImpliesAllSorted`, `EventuallyDone` | `specs/WorkStackBroken.cfg` (`EnforceStagnantFallback=FALSE`): fails `StagnantBounded` |
| [`specs/CookKimExtract.tla`](specs/CookKimExtract.tla) | `src/runs.zig`: `cookKimExtractAndMerge`, `handleCookKimDrop`, 3-drop unwind + mid-unwind bailout restore | `N=7, MaxVal=3, MaxDisplaced=4` (`17,586` states, depth 10) | `TypeOK`, `KeptNonDecreasing`, `CountInvariant`, `MultisetConserved`, `EventuallyTerminates` | `specs/CookKimExtractBroken.cfg` (`RestoreOnUnwindBailout=FALSE`): fails `MultisetConserved` |
| [`specs/CdfMonotonicity.tla`](specs/CdfMonotonicity.tla) | `src/scatter.zig`: fixed-point integer piecewise-linear CDF build & lookup | `S=4, B=4, Span=15, FracScale=8, CoordScale=4, SampleN=4` | `TypeOK`, `SegIdxInBounds`, `ExactEndpoints`, `BoundsSafe`, `Monotone`, `EventuallyBuilt` | `specs/CdfMonotonicityBroken.cfg` (`UseCorrectMaxCoord=FALSE`): fails `BoundsSafe` |
| [`specs/SplitOrdered.tla`](specs/SplitOrdered.tla) | `src/runs.zig`: `splitOrderedIterative` (push-larger-first stack bound + imbalance fallback) | `N=12, TargetChunk=3, BalanceDiv=4, MaxLogDepth=3` | `TypeOK`, `LogStackBounded`, `DisjointCoverage`, `DoneImpliesAllSorted`, `EventuallyDone` | `specs/SplitOrderedBroken.cfg` (`PushLargerFirst=FALSE`): fails `LogStackBounded` |

## Orthogonal Verification Layers

1. Real `ReleaseSafe` execution traces (`verify/conform_traces.zig` -> `everystate conform`).
2. Compile-time Knuth 0-1 principle + IEEE-754 `-0.0`/`+0.0` preservation proofs (`src/networks.zig`).
3. Deterministic 16-pattern VOPR fuzzing (`tests/fuzz_vopr.zig`).
4. Coverage-guided Zig fuzzing (`tests/fuzz_cov.zig`) and Clang `libFuzzer + ASan + UBSan` (`tests/fuzz_libfuzzer.cpp`).
5. Exact-end misaligned `ASan + UBSan` (`tests/asan_abi.cpp`), Zig + Clang `TSan` (`tests/tsan_tls.cpp`), and macOS `malloc_logger` zero-allocation proof (`tests/zero_alloc.c`).
