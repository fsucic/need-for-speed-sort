# Formal Verification (`everystate` TLA+ Model Checking + Trace Conformance)

All four core state machines of `nfss_tiger` are model-checked exhaustively with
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
| [`BlockScatter.tla`](BlockScatter.tla) | `tiger/src/scatter.zig`: `ClassifyStep` (`classifyLocallyInt`/`pushColdFlush`/`flushBlockCold`), `SetupPointers` (`setupPointers`), `PermutePickNext` (`permuteBlocks`), `PermuteSwapStep` (`advanceSwapStep`), `WriteMarginStep` (`writeMargins`/`writeOneBucketMargin`, all 4 branches) | `N=8, K=3, B=3` (all `3^8 = 6,561` bucket assignments; `128,226` distinct states, depth 22) + real Zig conformance at `N=70, K=32, B=3` (`BlockScatterReal.tla`) | `TypeOK`, `FlushNeverOverwritesUnread`, `MarginAssertionsHold`, `AtMostOneOverflow`, `BucketsPartitioned` (bijection + bucket order), `EventuallyDone` | `BlockScatterBroken.cfg` (`FaultMode="FirstOverflowBucket"`): fails `AtMostOneOverflow` on `<<1,1,1,1,2,2,2,2>>` |
| [`TlsWorkspaceCanary.tla`](TlsWorkspaceCanary.tla) | `tiger/src/nfss_tiger.zig`: `InitThread` (`nfss_tiger_init_thread`), `BeginSort` (`nfss_tiger_sort_{u64,i64,u32,f64}` + `getTlsWorkspace`), `AcquireScratch`/`ReleaseScratch` (`ScratchMem` union `full`/`leaf`/`dup`), `EndSort` (`sortWithWorkspace` exit canary check) | `MaxCalls=4`, all 4 types × 3 union views (`73` distinct states, depth 6) | `TypeOK`, `NeverAbortsOnValidCalls`, `CanariesMatchActiveType`, `IdleMeansNoActiveScratch`, `EventuallyIdle` | `TlsWorkspaceCanaryBroken.cfg` (`UseLayoutTag=FALSE`, reproduces v8 single-bool bug): fails `NeverAbortsOnValidCalls` on `InitThread -> BeginSort("u32")` |
| [`WorkStack.tla`](WorkStack.tla) | `tiger/src/nfss_tiger.zig`: `FinishLeafOrSmall`/`FinishHomogeneous` (`drainWorkStack`), `PartitionStagnant` (`enqueueLargeChild` stall detection + introsort fallback), `PartitionSplit` (`partitionAndDispatch` + `dispatchChildren` + `prioritizeLargestWave`) | `N=10, LeafCap=3, WorkStackCap=3, StagnantMax=2` (`118` distinct states, depth 6) | `TypeOK`, `StackBounded`, `StagnantBounded`, `DisjointPartitionCoverage`, `DoneImpliesAllSorted`, `EventuallyDone` | `WorkStackBroken.cfg` (`EnforceStagnantFallback=FALSE`): fails `StagnantBounded` at depth 4 |
| [`CookKimExtract.tla`](CookKimExtract.tla) | `tiger/src/runs.zig`: `ScanStep` (`cookKimExtractAndMerge` + `handleCookKimDrop`), `UnwindStep` (3-drop multi-key high-spike unwind loop + mid-unwind bailout `@memcpy`), `FinishExtract` | `N=7, MaxVal=3, MaxDisplaced=4` (all `3^7 = 2,187` input arrays; `17,586` distinct states, depth 10) | `TypeOK`, `KeptNonDecreasing`, `CountInvariant`, `MultisetConserved`, `EventuallyTerminates` | `CookKimExtractBroken.cfg` (`RestoreOnUnwindBailout=FALSE`): fails `MultisetConserved` on `<<2,3,2,1,1,1,1>>` |

## Honest Scope & What the Models Leave Out

- Model checking proves the **design invariants** at the stated finite bounds (e.g., `N=8, K=3, B=3` for `BlockScatter`,
  `N=7, MaxVal=3, MaxDisplaced=4` for `CookKimExtract`, `MaxCalls=4` for `TlsWorkspaceCanary`). It does **not**
  verify compiler codegen, SIMD intrinsics, IEEE-754 rounding edge cases, or full-scale `N=10^8` pointer arithmetic.
- Those remaining layers are covered orthogonally by:
  1. `everystate conform` on real `ReleaseSafe` Zig execution traces (`tiger/src/conform_traces.zig`, including `N=70, K=32` real `BlockScatter` overflow),
  2. Exact sorted raw-bit oracle VOPR fuzzing across all 8 `(u64/i64/u32/f64) × (apple_silicon/x86_proxy)` configurations (`tiger/src/fuzz_vopr.zig`),
  3. Permanent adversarial regression tests (`tiger/src/test_adversarial.zig`),
  4. Clang ASan+UBSan C++ ABI harness, and macOS `malloc_logger` zero-allocation proof (`tiger/test_zero_alloc.c`).
