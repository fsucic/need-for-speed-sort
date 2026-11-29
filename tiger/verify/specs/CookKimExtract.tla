---- MODULE CookKimExtract ----
\* Formal model of spike-resilient Cook-Kim near-sorted extraction, 3-drop multi-key
\* spike unwinding, and dual bailout restoration (`tiger/src/runs.zig:526-604`).
\*
\* Promise:
\*   1. At every step during scan & unwind, `data[1..kept_len]` is non-decreasing.
\*   2. Every input key is conserved across `data[1..kept_len]`, `scratch[1..disp_len]`,
\*      and the unread tail `data[r..N]` (exact multiset preservation).
\*   3. On EITHER bailout path (before drop OR mid-unwind when `disp_len == MaxDisplaced`),
\*      `data[1..N]` is restored to an exact permutation of the original input.
\*   4. Every input terminates in either "extracted" or "bailed".
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  N,                      \* array length (e.g., 6)
  MaxVal,                 \* domain of key values 1..MaxVal (e.g., 4)
  MaxDisplaced,           \* max_displaced cap (e.g., 3)
  RestoreOnUnwindBailout  \* TRUE = production `@memcpy`; FALSE = negative mutation (forgets restore!)

ASSUME N >= 4 /\ MaxVal >= 2 /\ MaxDisplaced >= 1 /\ MaxDisplaced < N

CountVal(seq, len, v) ==
  Cardinality({i \in 1..len : seq[i] = v})

CountTail(seq, startIdx, endIdx, v) ==
  Cardinality({i \in startIdx..endIdx : seq[i] = v})

CopyScratchIntoData(dataSeq, kept, scrSeq, disp) ==
  [i \in 1..N |->
    IF i > kept /\ i <= kept + disp
    THEN scrSeq[i - kept]
    ELSE dataSeq[i]]

VARIABLES
  orig,         \* original input sequence (immutable reference for multiset invariant)
  data,         \* working array (length N)
  scratch,      \* displaced buffer (length 0..MaxDisplaced)
  kept_len,     \* length of sorted prefix in `data[1..kept_len]`
  disp_len,     \* Len(scratch)
  r,            \* next unread index in `data` (2..N+1)
  consec_drops, \* consecutive drops since last keep/swap/unwind
  phase,        \* "scan" | "unwind" | "extracted" | "bailed"
  unwind_ref,   \* max of last 3 dropped keys during spike unwind
  unwound       \* unwind iteration counter (0..4)

vars == <<orig, data, scratch, kept_len, disp_len, r, consec_drops, phase, unwind_ref, unwound>>

Init ==
  /\ orig \in [1..N -> 1..MaxVal]
  /\ data = orig
  /\ scratch = <<>>
  /\ kept_len = 1
  /\ disp_len = 0
  /\ r = 2
  /\ consec_drops = 0
  /\ phase = "scan"
  /\ unwind_ref = 1
  /\ unwound = 0

\* Models one step of `cookKimExtractAndMerge` + `handleCookKimDrop` (`runs.zig:533-586`)
ScanStep ==
  /\ phase = "scan"
  /\ r <= N
  /\ LET x == data[r]
     IN IF x >= data[kept_len]
        THEN \* In-order: append to kept prefix
             /\ data' = [data EXCEPT ![kept_len + 1] = x]
             /\ kept_len' = kept_len + 1
             /\ consec_drops' = 0
             /\ r' = r + 1
             /\ UNCHANGED <<orig, scratch, disp_len, phase, unwind_ref, unwound>>
        ELSE IF disp_len = MaxDisplaced
        THEN \* Bailout path 1 (`runs.zig:541-545`): restore scratch into gap [kept_len+1 .. r-1]
             /\ data' = CopyScratchIntoData(data, kept_len, scratch, disp_len)
             /\ phase' = "bailed"
             /\ UNCHANGED <<orig, scratch, kept_len, disp_len, r, consec_drops, unwind_ref, unwound>>
        ELSE IF kept_len >= 2 /\ x >= data[kept_len - 1]
        THEN \* Replace high top of kept (`runs.zig:569-575`)
             /\ scratch' = Append(scratch, data[kept_len])
             /\ data' = [data EXCEPT ![kept_len] = x]
             /\ disp_len' = disp_len + 1
             /\ consec_drops' = 0
             /\ r' = r + 1
             /\ UNCHANGED <<orig, kept_len, phase, unwind_ref, unwound>>
        ELSE IF kept_len = 1
        THEN \* Replace single-element kept (`runs.zig:576-582`)
             /\ scratch' = Append(scratch, data[1])
             /\ data' = [data EXCEPT ![1] = x]
             /\ disp_len' = disp_len + 1
             /\ consec_drops' = 0
             /\ r' = r + 1
             /\ UNCHANGED <<orig, kept_len, phase, unwind_ref, unwound>>
        ELSE \* Drop x into scratch (`runs.zig:583-593`)
             LET newScr == Append(scratch, x)
                 newDisp == disp_len + 1
                 newConsec == consec_drops + 1
             IN IF newConsec >= 3
                THEN LET d0 == newScr[newDisp - 2]
                         d1 == newScr[newDisp - 1]
                         d2 == newScr[newDisp]
                         m01 == IF d0 < d1 THEN d1 ELSE d0
                         ref == IF m01 < d2 THEN d2 ELSE m01
                     IN /\ scratch' = newScr
                        /\ disp_len' = newDisp
                        /\ consec_drops' = newConsec
                        /\ unwind_ref' = ref
                        /\ unwound' = 0
                        /\ r' = r + 1
                        /\ phase' = "unwind"
                        /\ UNCHANGED <<orig, data, kept_len>>
                ELSE /\ scratch' = newScr
                     /\ disp_len' = newDisp
                     /\ consec_drops' = newConsec
                     /\ r' = r + 1
                     /\ UNCHANGED <<orig, data, kept_len, phase, unwind_ref, unwound>>

\* Models the bounded multi-key high-spike unwind loop (`runs.zig:594-602`) and bailout path 2 (`runs.zig:546-550`)
UnwindStep ==
  /\ phase = "unwind"
  /\ IF unwound < 4 /\ kept_len > 1 /\ unwind_ref < data[kept_len]
     THEN IF disp_len = MaxDisplaced
          THEN \* Bailout path 2: hit MaxDisplaced mid-unwind!
               /\ data' = IF RestoreOnUnwindBailout
                          THEN CopyScratchIntoData(data, kept_len, scratch, disp_len)
                          ELSE data
               /\ phase' = "bailed"
               /\ UNCHANGED <<orig, scratch, kept_len, disp_len, r, consec_drops, unwind_ref, unwound>>
          ELSE /\ scratch' = Append(scratch, data[kept_len])
               /\ kept_len' = kept_len - 1
               /\ disp_len' = disp_len + 1
               /\ unwound' = unwound + 1
               /\ UNCHANGED <<orig, data, r, consec_drops, phase, unwind_ref>>
     ELSE \* Unwind finished: resume scan
          /\ consec_drops' = 0
          /\ phase' = "scan"
          /\ UNCHANGED <<orig, data, scratch, kept_len, disp_len, r, unwind_ref, unwound>>

\* Models completion of scan (`runs.zig:552-556`)
FinishExtract ==
  /\ phase = "scan"
  /\ r = N + 1
  /\ phase' = "extracted"
  /\ UNCHANGED <<orig, data, scratch, kept_len, disp_len, r, consec_drops, unwind_ref, unwound>>

DoneStutter ==
  /\ phase \in {"extracted", "bailed"}
  /\ UNCHANGED vars

Next == ScanStep \/ UnwindStep \/ FinishExtract \/ DoneStutter

Spec ==
  /\ Init
  /\ [][Next]_vars
  /\ WF_vars(ScanStep)
  /\ WF_vars(UnwindStep)
  /\ WF_vars(FinishExtract)

\* --- Properties ---

TypeOK ==
  /\ phase \in {"scan", "unwind", "extracted", "bailed"}
  /\ kept_len \in 1..N
  /\ disp_len \in 0..MaxDisplaced
  /\ Len(scratch) = disp_len
  /\ r \in 2..(N + 1)
  /\ unwound \in 0..4

KeptNonDecreasing ==
  phase \in {"scan", "unwind", "extracted"} =>
    \A i \in 1..(kept_len - 1) : data[i] <= data[i + 1]

CountInvariant ==
  /\ (phase \in {"scan", "unwind"} => kept_len + disp_len = r - 1)
  /\ (phase = "extracted" => kept_len + disp_len = N)

\* Exact multiset conservation in every single state, including both bailout paths!
MultisetConserved ==
  \A v \in 1..MaxVal :
    LET origCnt == CountVal(orig, N, v)
    IN IF phase = "bailed"
       THEN CountVal(data, N, v) = origCnt
       ELSE CountVal(data, kept_len, v)
            + CountVal(scratch, disp_len, v)
            + CountTail(data, r, N, v) = origCnt

EventuallyTerminates == <>(phase \in {"extracted", "bailed"})
====
