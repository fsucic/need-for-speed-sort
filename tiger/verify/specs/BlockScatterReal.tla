---- MODULE BlockScatterReal ----
\* Conformance harness binding `BlockScatter` to real Zig `tiger/src/scatter.zig` parameters
\* (`block_keys_count = 32`, `N = 70`, `B = 3`) on a concrete overflow-triggering input
\* (bucket 1: 1 key, bucket 2: 65 keys -> triggers real `has_overflow = TRUE` at w_blk=2 >= MaxBlk=2,
\* bucket 3: 4 keys -> exercises Branch 1 overflow + Branch 3 aligned-only in one real Zig run!).
EXTENDS BlockScatter

RealBucketOf == [i \in 1..70 |-> IF i = 1 THEN 1 ELSE IF i <= 66 THEN 2 ELSE 3]

InitReal ==
  /\ bucketOf = RealBucketOf
  /\ phase = "classify"
  /\ src = [i \in 1..N |-> i]
  /\ staging = [b \in 1..B |-> <<>>]
  /\ bucket_counts = [b \in 1..B |-> 0]
  /\ bucket_starts = [b \in 1..(B + 1) |-> 0]
  /\ write_blks = [b \in 1..B |-> 0]
  /\ read_end_blks = [b \in 1..B |-> 0]
  /\ swap_bufs = [s \in 0..1 |-> <<>>]
  /\ overflow_buf = <<>>
  /\ has_overflow = FALSE
  /\ overflow_bucket = 0
  /\ overflow_count = 0
  /\ actual_ovf_b = 0
  /\ classify_i = 1
  /\ write_pos = 0
  /\ read_b = 1
  /\ dest_b = 0
  /\ cur_swap = 0
  /\ margin_b = 1
  /\ flush_oob = FALSE
  /\ margin_err = FALSE

SpecReal == InitReal /\ [][Next]_vars
====
