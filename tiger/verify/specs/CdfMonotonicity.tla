---- MODULE CdfMonotonicity ----
\* Formal model of the fixed-point integer Piecewise-Linear CDF (`tiger/src/scatter.zig`).
\*
\* Promise:
\*   1. For every valid sample histogram `segCnt[1..S]` and every key `x \in 0..Span`,
\*      `Classify(x) \in 0..(B - 1)` (zero out-of-bounds buckets, zero runtime clamp needed).
\*   2. For every pair `x1 <= x2`, `Classify(x1) <= Classify(x2)` (strict order preservation).
\*   3. Exact endpoint coverage: `base[1] = 0` and `base[S] + delta[S] = MaxCoord`.
EXTENDS Naturals, Sequences

CONSTANTS
  S,                   \* number of coarse segments (e.g., 4)
  B,                   \* number of output buckets (e.g., 4)
  Span,                \* key span `high - low` (e.g., 15)
  FracScale,           \* fractional fixed-point scale (e.g., 8, modeling 2^32)
  CoordScale,          \* bucket coordinate fixed-point scale (e.g., 4, modeling 2^16)
  SampleN,             \* sample count (e.g., 4)
  UseCorrectMaxCoord   \* TRUE = `(B * CoordScale) - 1`; FALSE = `B * CoordScale` (off-by-one!)

ASSUME S >= 2 /\ B >= 2 /\ Span >= S /\ FracScale >= 2 /\ CoordScale >= 2 /\ SampleN >= 2

MaxCoord == IF UseCorrectMaxCoord THEN (B * CoordScale) - 1 ELSE B * CoordScale
Recip == (S * FracScale) \div (Span + 1)

FixedPos(x) == x * Recip
SegIdx(x) == (FixedPos(x) \div FracScale) + 1
Frac(x) == FixedPos(x) % FracScale

VARIABLES
  phase,   \* "choose_sample" | "built"
  segCnt,  \* function [1..S -> 0..SampleN] summing to SampleN
  base,    \* function [1..S -> 0..MaxCoord]
  delta    \* function [1..S -> 0..MaxCoord]

vars == <<phase, segCnt, base, delta>>

RECURSIVE PrefixSum(_, _)
PrefixSum(cnt, k) == IF k = 0 THEN 0 ELSE PrefixSum(cnt, k - 1) + cnt[k]

Coord(r) == (r * MaxCoord) \div SampleN

Classify(x) ==
  LET k == SegIdx(x)
      f == Frac(x)
      c == base[k] + ((f * delta[k]) \div FracScale)
  IN c \div CoordScale

Init ==
  /\ phase = "choose_sample"
  /\ segCnt = [k \in 1..S |-> 0]
  /\ base = [k \in 1..S |-> 0]
  /\ delta = [k \in 1..S |-> 0]

BuildCdf ==
  /\ phase = "choose_sample"
  /\ \E cnt \in [1..S -> 0..SampleN] :
       /\ PrefixSum(cnt, S) = SampleN
       /\ segCnt' = cnt
       /\ base' = [k \in 1..S |-> Coord(PrefixSum(cnt, k - 1))]
       /\ delta' = [k \in 1..S |-> Coord(PrefixSum(cnt, k)) - Coord(PrefixSum(cnt, k - 1))]
       /\ phase' = "built"

DoneStutter ==
  /\ phase = "built"
  /\ UNCHANGED vars

Next == BuildCdf \/ DoneStutter

Spec == Init /\ [][Next]_vars /\ WF_vars(BuildCdf)

TypeOK ==
  /\ phase \in {"choose_sample", "built"}
  /\ \A k \in 1..S : segCnt[k] \in 0..SampleN

SegIdxInBounds ==
  \A x \in 0..Span : SegIdx(x) \in 1..S

ExactEndpoints ==
  phase = "built" => (base[1] = 0 /\ base[S] + delta[S] = MaxCoord)

BoundsSafe ==
  phase = "built" => \A x \in 0..Span : Classify(x) \in 0..(B - 1)

Monotone ==
  phase = "built" => \A x1 \in 0..Span : \A x2 \in x1..Span : Classify(x1) <= Classify(x2)

EventuallyBuilt == <>(phase = "built")
====
