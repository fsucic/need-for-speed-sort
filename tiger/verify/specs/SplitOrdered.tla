---- MODULE SplitOrdered ----
\* Formal model of `splitOrderedIterative` (`tiger/src/runs.zig`), verifying:
\*   1. Pushing the larger half first bounds stack depth strictly to `<= MaxLogDepth`.
\*   2. The `min(left, right) < len \div BalanceDiv` fallback prevents zero-progress splits.
\*   3. Every index in `1..N` is covered by EITHER `sorted` OR exactly one pending range.
\*   4. Termination (`EventuallyDone`) holds under all adversarial pivot outcomes.
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  N,                  \* total keys (e.g., 12)
  TargetChunk,        \* Cook-Kim leaf chunk threshold (e.g., 3)
  BalanceDiv,         \* stagnation balance divisor (e.g., 4, modeling len/8)
  MaxLogDepth,        \* tight log2(N) stack depth cap (e.g., 3 for N=12, Target=3)
  PushLargerFirst     \* TRUE = production Sedgewick ordering; FALSE = negative mutation (deep stack!)

ASSUME N > TargetChunk /\ TargetChunk >= 2 /\ BalanceDiv >= 2 /\ MaxLogDepth >= 2

RangeSet(lo, hi) == {i \in 1..N : i >= lo /\ i <= hi}

VARIABLES
  stack,   \* sequence of [lo: 1..N, hi: 1..N]
  sorted,  \* subset of 1..N finished
  phase    \* "running" | "done"

vars == <<stack, sorted, phase>>

Init ==
  /\ stack = <<[lo |-> 1, hi |-> N]>>
  /\ sorted = {}
  /\ phase = "running"

FinishLeaf ==
  /\ phase = "running"
  /\ Len(stack) > 0
  /\ LET top == stack[Len(stack)]
         rest == SubSeq(stack, 1, Len(stack) - 1)
         len == top.hi - top.lo + 1
     IN /\ len <= TargetChunk
        /\ sorted' = sorted \cup RangeSet(top.lo, top.hi)
        /\ stack' = rest
        /\ phase' = IF rest = <<>> THEN "done" ELSE "running"

SplitOrFallback ==
  /\ phase = "running"
  /\ Len(stack) > 0
  /\ LET top == stack[Len(stack)]
         rest == SubSeq(stack, 1, Len(stack) - 1)
         len == top.hi - top.lo + 1
     IN /\ len > TargetChunk
        /\ \E leftLen \in 0..len :
             LET rightLen == len - leftLen
                 minSide == IF leftLen <= rightLen THEN leftLen ELSE rightLen
                 lFrame == [lo |-> top.lo, hi |-> top.lo + leftLen - 1]
                 rFrame == [lo |-> top.lo + leftLen, hi |-> top.hi]
             IN IF minSide * BalanceDiv < len
                THEN \* Unbalanced pivot -> fallback to sort_general_fn
                     /\ sorted' = sorted \cup RangeSet(top.lo, top.hi)
                     /\ stack' = rest
                     /\ phase' = IF rest = <<>> THEN "done" ELSE "running"
                ELSE \* Balanced split: push larger deeper (TRUE) or smaller deeper (FALSE mutation)
                     LET firstPush == IF PushLargerFirst
                                      THEN (IF leftLen >= rightLen THEN lFrame ELSE rFrame)
                                      ELSE (IF leftLen < rightLen THEN lFrame ELSE rFrame)
                         secondPush == IF PushLargerFirst
                                       THEN (IF leftLen >= rightLen THEN rFrame ELSE lFrame)
                                       ELSE (IF leftLen < rightLen THEN rFrame ELSE lFrame)
                     IN /\ stack' = Append(Append(rest, firstPush), secondPush)
                        /\ sorted' = sorted
                        /\ phase' = "running"

DoneStutter ==
  /\ phase = "done"
  /\ UNCHANGED vars

Next == FinishLeaf \/ SplitOrFallback \/ DoneStutter

Spec == Init /\ [][Next]_vars /\ WF_vars(FinishLeaf \/ SplitOrFallback)

TypeOK ==
  /\ phase \in {"running", "done"}
  /\ sorted \subseteq 1..N
  /\ \A i \in 1..Len(stack) : stack[i].lo >= 1 /\ stack[i].hi <= N /\ stack[i].lo <= stack[i].hi

LogStackBounded == Len(stack) <= MaxLogDepth

PendingUnion == UNION {RangeSet(stack[i].lo, stack[i].hi) : i \in 1..Len(stack)}

DisjointCoverage ==
  /\ (sorted \cup PendingUnion) = 1..N
  /\ (sorted \cap PendingUnion) = {}
  /\ \A i \in 1..Len(stack) : \A j \in (i + 1)..Len(stack) :
       (RangeSet(stack[i].lo, stack[i].hi) \cap RangeSet(stack[j].lo, stack[j].hi)) = {}

DoneImpliesAllSorted == (phase = "done") => (sorted = 1..N /\ stack = <<>>)

EventuallyDone == <>(phase = "done")
====
