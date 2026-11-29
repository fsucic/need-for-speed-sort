---- MODULE WorkStack ----
\* Formal model of the iterative work-stack scheduler, largest-wave prioritization,
\* stagnant-pass detection, and introsort fallback (`tiger/src/nfss_tiger.zig:232-388`).
\*
\* Promise:
\*   1. Every index in 1..N is covered by EITHER `sorted` OR exactly one pending frame
\*      on `stack` (zero dropped elements, zero overlapping concurrent frames).
\*   2. `Len(stack) <= WorkStackCap` always (zero stack overflow, zero recursion).
\*   3. `stagnant <= StagnantMax` for every frame on `stack`.
\*   4. Under any adversarial partition skew (including repeated total stalls), the sort
\*      terminates with `sorted = 1..N` and `stack = <<>>`.
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  N,                       \* total elements (e.g., 10)
  LeafCap,                 \* leaf_keys_max threshold (e.g., 3)
  WorkStackCap,            \* work_stack_capacity (e.g., 3)
  StagnantMax,             \* stagnant_passes_max (e.g., 2)
  EnforceStagnantFallback  \* TRUE = production guard; FALSE = negative mutation (infinite stall!)

ASSUME N > LeafCap /\ LeafCap >= 2 /\ WorkStackCap >= 2 /\ StagnantMax >= 1

RangeSet(s, len) == {i \in 1..N : i >= s /\ i < s + len}

VARIABLES
  stack,  \* sequence of [start: 1..N, len: 1..N, stagnant: 0..(StagnantMax+1)]
  sorted, \* subset of 1..N known sorted
  phase   \* "draining" | "done"

vars == <<stack, sorted, phase>>

Init ==
  /\ stack = <<[start |-> 1, len |-> N, stagnant |-> 0]>>
  /\ sorted = {}
  /\ phase = "draining"

\* Models `drainWorkStack` popping a leaf / small / homogeneous item (`nfss_tiger.zig:262-276`)
FinishLeafOrSmall ==
  /\ phase = "draining"
  /\ Len(stack) > 0
  /\ LET top == stack[Len(stack)]
         rest == SubSeq(stack, 1, Len(stack) - 1)
     IN /\ top.len <= LeafCap
        /\ sorted' = sorted \cup RangeSet(top.start, top.len)
        /\ stack' = rest
        /\ phase' = IF rest = <<>> THEN "done" ELSE "draining"

\* Models homogeneous early exit (`Leaves.isHomogeneous(slice)`) for any size (`nfss_tiger.zig:271`)
FinishHomogeneous ==
  /\ phase = "draining"
  /\ Len(stack) > 0
  /\ LET top == stack[Len(stack)]
         rest == SubSeq(stack, 1, Len(stack) - 1)
     IN /\ top.len > LeafCap
        /\ sorted' = sorted \cup RangeSet(top.start, top.len)
        /\ stack' = rest
        /\ phase' = IF rest = <<>> THEN "done" ELSE "draining"

\* Models a stagnant (degenerate) partition where one child retains the entire parent (`len > stall_limit`)
\* (`enqueueLargeChild`, `nfss_tiger.zig:343-360`)
PartitionStagnant ==
  /\ phase = "draining"
  /\ Len(stack) > 0
  /\ LET top == stack[Len(stack)]
         rest == SubSeq(stack, 1, Len(stack) - 1)
     IN /\ top.len > LeafCap
        /\ IF EnforceStagnantFallback /\ (top.stagnant >= StagnantMax \/ Len(rest) >= WorkStackCap)
           THEN \* Fallback to iterativeIntroSort
                /\ sorted' = sorted \cup RangeSet(top.start, top.len)
                /\ stack' = rest
                /\ phase' = IF rest = <<>> THEN "done" ELSE "draining"
           ELSE \* Re-enqueue with incremented stagnant counter
                /\ stack' = Append(rest, [start |-> top.start,
                                          len |-> top.len,
                                          stagnant |-> IF top.stagnant <= StagnantMax
                                                       THEN top.stagnant + 1
                                                       ELSE top.stagnant])
                /\ UNCHANGED <<sorted, phase>>

\* Models `partitionAndDispatch` + `dispatchChildren` + `prioritizeLargestWave` (`nfss_tiger.zig:282-388`)
\* Splits `top` into two non-empty children `[top.start, cut)` and `[cut, top.start + top.len)`
\* (generalizes k-way partition into arbitrary binary split; handles leaf finish, stack-full
\* fallback to `iterativeIntroSort`, and largest-deepest ordering).
PartitionSplit ==
  /\ phase = "draining"
  /\ Len(stack) > 0
  /\ LET top == stack[Len(stack)]
         rest == SubSeq(stack, 1, Len(stack) - 1)
     IN /\ top.len > LeafCap
        /\ \E leftLen \in 1..(top.len - 1) :
             LET rightLen == top.len - leftLen
                 lStart == top.start
                 rStart == top.start + leftLen
                 lLarge == leftLen > LeafCap
                 rLarge == rightLen > LeafCap
                 \* Small/leaf children are finished immediately (`Small.sortSmall` / `Leaves.finishLeaf`)
                 immSorted == (IF ~lLarge THEN RangeSet(lStart, leftLen) ELSE {})
                              \cup (IF ~rLarge THEN RangeSet(rStart, rightLen) ELSE {})
                 \* Large children pushed if space remains, else finished via `iterativeIntroSort`
                 lFrame == [start |-> lStart, len |-> leftLen, stagnant |-> 0]
                 rFrame == [start |-> rStart, len |-> rightLen, stagnant |-> 0]
             IN IF lLarge /\ rLarge
                THEN \* Two large children: check stack capacity + `prioritizeLargestWave` (largest deeper)
                     IF Len(rest) + 2 <= WorkStackCap
                     THEN LET deeper == IF leftLen >= rightLen THEN lFrame ELSE rFrame
                              shallower == IF leftLen >= rightLen THEN rFrame ELSE lFrame
                          IN /\ stack' = Append(Append(rest, deeper), shallower)
                             /\ sorted' = sorted \cup immSorted
                             /\ phase' = "draining"
                     ELSE IF Len(rest) + 1 <= WorkStackCap
                     THEN \* First large child pushed, second spills to `iterativeIntroSort`
                          /\ stack' = Append(rest, lFrame)
                          /\ sorted' = sorted \cup immSorted \cup RangeSet(rStart, rightLen)
                          /\ phase' = "draining"
                     ELSE \* Both spill to `iterativeIntroSort`
                          /\ stack' = rest
                          /\ sorted' = sorted \cup RangeSet(top.start, top.len)
                          /\ phase' = IF rest = <<>> THEN "done" ELSE "draining"
                ELSE IF lLarge
                THEN IF Len(rest) + 1 <= WorkStackCap
                     THEN /\ stack' = Append(rest, lFrame)
                          /\ sorted' = sorted \cup immSorted
                          /\ phase' = "draining"
                     ELSE /\ stack' = rest
                          /\ sorted' = sorted \cup RangeSet(top.start, top.len)
                          /\ phase' = IF rest = <<>> THEN "done" ELSE "draining"
                ELSE IF rLarge
                THEN IF Len(rest) + 1 <= WorkStackCap
                     THEN /\ stack' = Append(rest, rFrame)
                          /\ sorted' = sorted \cup immSorted
                          /\ phase' = "draining"
                     ELSE /\ stack' = rest
                          /\ sorted' = sorted \cup RangeSet(top.start, top.len)
                          /\ phase' = IF rest = <<>> THEN "done" ELSE "draining"
                ELSE \* Both children finished immediately as leaves!
                     /\ stack' = rest
                     /\ sorted' = sorted \cup RangeSet(top.start, top.len)
                     /\ phase' = IF rest = <<>> THEN "done" ELSE "draining"

DoneStutter ==
  /\ phase = "done"
  /\ UNCHANGED vars

Next ==
  \/ FinishLeafOrSmall
  \/ FinishHomogeneous
  \/ PartitionStagnant
  \/ PartitionSplit
  \/ DoneStutter

Spec ==
  /\ Init
  /\ [][Next]_vars
  /\ WF_vars(FinishLeafOrSmall)
  /\ WF_vars(FinishHomogeneous)
  /\ WF_vars(PartitionStagnant)
  /\ WF_vars(PartitionSplit)

\* --- Properties ---

TypeOK ==
  /\ phase \in {"draining", "done"}
  /\ sorted \subseteq 1..N
  /\ \A i \in 1..Len(stack) :
       /\ stack[i].start \in 1..N
       /\ stack[i].len \in 1..N
       /\ stack[i].start + stack[i].len - 1 <= N

StackBounded == Len(stack) <= WorkStackCap

StagnantBounded == \A i \in 1..Len(stack) : stack[i].stagnant <= StagnantMax

\* Exact disjoint partition of 1..N across `sorted` and all pending stack frames
DisjointPartitionCoverage ==
  /\ \A i \in 1..Len(stack) :
       RangeSet(stack[i].start, stack[i].len) \cap sorted = {}
  /\ \A i \in 1..Len(stack) : \A j \in 1..Len(stack) :
       i /= j => RangeSet(stack[i].start, stack[i].len) \cap RangeSet(stack[j].start, stack[j].len) = {}
  /\ (sorted \cup UNION {RangeSet(stack[i].start, stack[i].len) : i \in 1..Len(stack)}) = 1..N

DoneImpliesAllSorted ==
  phase = "done" => (sorted = 1..N /\ stack = <<>>)

EventuallyDone == <>(phase = "done")
====
