---- MODULE BlockScatter ----
\* Formal model of TigerStyle in-place block scatter, double-buffered cycle-leader
\* block permutation, and 4-branch margin cleanup (`tiger/src/scatter.zig`).
\*
\* Promise:
\*   1. Every input element (1..N) is conserved throughout classify, permute, and margin
\*      cleanup (no overwritten unread input, no lost/duplicated elements).
\*   2. `has_overflow` occurs at most once, and always for `overflow_bucket`.
\*   3. Every `writeOneBucketMargin` branch assertion holds and leaves `src` cleanly
\*      partitioned into contiguous bucket ranges `[bucket_starts[b], bucket_starts[b+1])`.
\*   4. Every input terminates in `phase = "done"`.
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  N,           \* array length (e.g., 8)
  K,           \* block_keys_count (e.g., 3)
  B,           \* total_buckets (e.g., 3)
  FaultMode    \* "None" or "FirstOverflowBucket" (for negative mutation check)

ASSUME N > K /\ K >= 2 /\ B >= 2

MaxBlk == N \div K

AlignUp(x) == IF x % K = 0 THEN x ELSE x + (K - (x % K))

Min(a, b) == IF a <= b THEN a ELSE b

\* Helper: overwrite a contiguous slice `arr[dstStart .. dstStart + len - 1]` with `vals[1..len]`
CopySlice(arr, dstStart, vals) ==
  [i \in 1..Len(arr) |->
    IF i >= dstStart /\ i < dstStart + Len(vals)
    THEN vals[i - dstStart + 1]
    ELSE arr[i]]

\* Helper: read `K` elements starting at 0-based block index `blk` (1-based offset `blk*K + 1`)
ReadBlock(arr, blk) == [j \in 1..K |-> arr[blk * K + j]]

\* Helper: write `K` elements into 0-based block index `blk`
WriteBlock(arr, blk, vals) == CopySlice(arr, blk * K + 1, vals)

VARIABLES
  bucketOf,        \* fixed mapping 1..N -> 1..B (bucket assignment for unique element IDs 1..N)
  phase,           \* "classify" | "setup" | "permute_pick" | "permute_step" | "margins" | "done"
  src,             \* sequence of length N holding element IDs (1..N)
  staging,         \* [1..B -> sequence of element IDs, len 0..K]
  bucket_counts,   \* [1..B -> 0..N]
  bucket_starts,   \* [1..(B+1) -> 0..N] (0-based offsets matching Zig code)
  write_blks,      \* [1..B -> 0..(MaxBlk + 2)]
  read_end_blks,   \* [1..B -> 0..MaxBlk]
  swap_bufs,       \* [0..1 -> sequence of length K of IDs (or <<>> initially)]
  overflow_buf,    \* sequence of length 0 or K of IDs
  has_overflow,    \* BOOLEAN
  overflow_bucket, \* 0 (null) or 1..B
  overflow_count,  \* how many times w_blk >= MaxBlk triggered (must be <= 1)
  actual_ovf_b,    \* 0 or 1..B: which bucket actually triggered overflow
  classify_i,      \* next 1-based input index to classify (1..N+1)
  write_pos,       \* 0-based flushed write cursor in `src` (multiple of K)
  read_b,          \* outer bucket index in permuteBlocks (1..B+1)
  dest_b,          \* active destination bucket in cycle-leader walk (0 or 1..B)
  cur_swap,        \* active swap buffer index (0 or 1)
  margin_b,        \* next bucket to run writeOneBucketMargin (1..B+1)
  flush_oob,       \* TRUE if flush ever clobbered unread input or went OOB
  margin_err       \* TRUE if any writeOneBucketMargin assertion or bounds check failed

vars == <<bucketOf, phase, src, staging, bucket_counts, bucket_starts,
          write_blks, read_end_blks, swap_bufs, overflow_buf, has_overflow,
          overflow_bucket, overflow_count, actual_ovf_b, classify_i, write_pos,
          read_b, dest_b, cur_swap, margin_b, flush_oob, margin_err>>

Init ==
  /\ bucketOf \in [1..N -> 1..B]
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

\* Models one element in `classifyLocallyInt` + `pushColdFlush` + `flushBlockCold` (`scatter.zig:135-276`)
ClassifyStep ==
  /\ phase = "classify"
  /\ classify_i <= N
  /\ LET x == src[classify_i]
         b == bucketOf[x]
         cur == staging[b]
     IN IF Len(cur) = K
        THEN \* flushBlockCold before appending x
             /\ flush_oob' = (flush_oob \/ (write_pos + K >= classify_i) \/ (write_pos + K > N))
             /\ src' = WriteBlock(src, write_pos \div K, cur)
             /\ write_pos' = write_pos + K
             /\ bucket_counts' = [bucket_counts EXCEPT ![b] = @ + K]
             /\ staging' = [staging EXCEPT ![b] = <<x>>]
             /\ classify_i' = classify_i + 1
             /\ UNCHANGED <<bucketOf, phase, bucket_starts, write_blks, read_end_blks,
                            swap_bufs, overflow_buf, has_overflow, overflow_bucket,
                            overflow_count, actual_ovf_b, read_b, dest_b, cur_swap,
                            margin_b, margin_err>>
        ELSE /\ staging' = [staging EXCEPT ![b] = Append(cur, x)]
             /\ classify_i' = classify_i + 1
             /\ UNCHANGED <<bucketOf, phase, src, bucket_counts, bucket_starts,
                            write_blks, read_end_blks, swap_bufs, overflow_buf,
                            has_overflow, overflow_bucket, overflow_count, actual_ovf_b,
                            write_pos, read_b, dest_b, cur_swap, margin_b,
                            flush_oob, margin_err>>

\* Models end of `dispatchClassify` + `setupPointers` (`scatter.zig:130, 321-346`)
SetupPointers ==
  /\ phase = "classify"
  /\ classify_i = N + 1
  /\ LET counts == [b \in 1..B |-> bucket_counts[b] + Len(staging[b])]
         \* Prefix sum for 0-based `bucket_starts[1..B+1]`
         RECURSIVE PrefSum(_)
         PrefSum(idx) == IF idx = 1 THEN 0 ELSE PrefSum(idx - 1) + counts[idx - 1]
         starts == [idx \in 1..(B + 1) |-> PrefSum(idx)]
         flushed_blks == write_pos \div K
         wblks == [b \in 1..B |-> AlignUp(starts[b]) \div K]
         rblks == [b \in 1..B |->
                    LET sb == AlignUp(starts[b]) \div K
                        eb == AlignUp(starts[b + 1]) \div K
                    IN IF sb >= flushed_blks THEN sb ELSE Min(eb, flushed_blks)]
         bigSet == {b \in 1..B : counts[b] > K}
         ovfB == IF bigSet = {} THEN 0
                 ELSE IF FaultMode = "FirstOverflowBucket"
                      THEN CHOOSE b \in bigSet : \A c \in bigSet : b <= c
                      ELSE CHOOSE b \in bigSet : \A c \in bigSet : b >= c
     IN /\ bucket_counts' = counts
        /\ bucket_starts' = starts
        /\ write_blks' = wblks
        /\ read_end_blks' = rblks
        /\ overflow_bucket' = ovfB
        /\ phase' = "permute_pick"
        /\ read_b' = 1
        /\ UNCHANGED <<bucketOf, src, staging, swap_bufs, overflow_buf, has_overflow,
                       overflow_count, actual_ovf_b, classify_i, write_pos,
                       dest_b, cur_swap, margin_b, flush_oob, margin_err>>

\* Models outer loop of `permuteBlocks` (`scatter.zig:359-366`): advance `read_b` or pop a cycle leader
PermutePickNext ==
  /\ phase = "permute_pick"
  /\ IF read_b > B
     THEN /\ phase' = "margins"
          /\ margin_b' = 1
          /\ UNCHANGED <<bucketOf, src, staging, bucket_counts, bucket_starts,
                         write_blks, read_end_blks, swap_bufs, overflow_buf, has_overflow,
                         overflow_bucket, overflow_count, actual_ovf_b, classify_i,
                         write_pos, read_b, dest_b, cur_swap, flush_oob, margin_err>>
     ELSE IF read_end_blks[read_b] > write_blks[read_b]
          THEN LET new_r == read_end_blks[read_b] - 1
                   blkData == ReadBlock(src, new_r)
               IN /\ read_end_blks' = [read_end_blks EXCEPT ![read_b] = new_r]
                  /\ swap_bufs' = [swap_bufs EXCEPT ![0] = blkData]
                  /\ dest_b' = bucketOf[blkData[1]]
                  /\ cur_swap' = 0
                  /\ phase' = "permute_step"
                  /\ UNCHANGED <<bucketOf, src, staging, bucket_counts, bucket_starts,
                                 write_blks, overflow_buf, has_overflow, overflow_bucket,
                                 overflow_count, actual_ovf_b, classify_i, write_pos,
                                 read_b, margin_b, flush_oob, margin_err>>
          ELSE /\ read_b' = read_b + 1
               /\ UNCHANGED <<bucketOf, phase, src, staging, bucket_counts, bucket_starts,
                              write_blks, read_end_blks, swap_bufs, overflow_buf, has_overflow,
                              overflow_bucket, overflow_count, actual_ovf_b, classify_i,
                              write_pos, dest_b, cur_swap, margin_b, flush_oob, margin_err>>

\* Models one iteration of `advanceSwapStep` (`scatter.zig:390-422`)
PermuteSwapStep ==
  /\ phase = "permute_step"
  /\ LET w_blk == write_blks[dest_b]
         w_next == [write_blks EXCEPT ![dest_b] = w_blk + 1]
     IN IF w_blk >= read_end_blks[dest_b]
        THEN IF w_blk >= MaxBlk
             THEN \* Park block in overflow_buf
                  /\ write_blks' = w_next
                  /\ overflow_buf' = swap_bufs[cur_swap]
                  /\ has_overflow' = TRUE
                  /\ overflow_count' = overflow_count + 1
                  /\ actual_ovf_b' = dest_b
                  /\ phase' = "permute_pick"
                  /\ dest_b' = 0
                  /\ UNCHANGED <<bucketOf, src, staging, bucket_counts, bucket_starts,
                                 read_end_blks, swap_bufs, overflow_bucket, classify_i,
                                 write_pos, read_b, cur_swap, margin_b, flush_oob, margin_err>>
             ELSE \* Write block into vacated slot and end cycle
                  /\ write_blks' = w_next
                  /\ src' = WriteBlock(src, w_blk, swap_bufs[cur_swap])
                  /\ phase' = "permute_pick"
                  /\ dest_b' = 0
                  /\ UNCHANGED <<bucketOf, staging, bucket_counts, bucket_starts,
                                 read_end_blks, swap_bufs, overflow_buf, has_overflow,
                                 overflow_bucket, overflow_count, actual_ovf_b, classify_i,
                                 write_pos, read_b, cur_swap, margin_b, flush_oob, margin_err>>
        ELSE LET incumbent == ReadBlock(src, w_blk)
                 inc_b == bucketOf[incumbent[1]]
             IN IF inc_b = dest_b
                THEN \* Skip already-in-place incumbent block
                     /\ write_blks' = w_next
                     /\ UNCHANGED <<bucketOf, phase, src, staging, bucket_counts, bucket_starts,
                                    read_end_blks, swap_bufs, overflow_buf, has_overflow,
                                    overflow_bucket, overflow_count, actual_ovf_b, classify_i,
                                    write_pos, read_b, dest_b, cur_swap, margin_b,
                                    flush_oob, margin_err>>
                ELSE \* Swap with incumbent and follow cycle
                     /\ write_blks' = w_next
                     /\ swap_bufs' = [swap_bufs EXCEPT ![1 - cur_swap] = incumbent]
                     /\ src' = WriteBlock(src, w_blk, swap_bufs[cur_swap])
                     /\ dest_b' = inc_b
                     /\ cur_swap' = 1 - cur_swap
                     /\ UNCHANGED <<bucketOf, phase, staging, bucket_counts, bucket_starts,
                                    read_end_blks, overflow_buf, has_overflow, overflow_bucket,
                                    overflow_count, actual_ovf_b, classify_i, write_pos,
                                    read_b, margin_b, flush_oob, margin_err>>

\* Models one bucket in `writeMargins` + `writeOneBucketMargin` (`scatter.zig:424-481`)
WriteMarginStep ==
  /\ phase = "margins"
  /\ IF margin_b > B
     THEN /\ phase' = "done"
          /\ UNCHANGED <<bucketOf, src, staging, bucket_counts, bucket_starts,
                         write_blks, read_end_blks, swap_bufs, overflow_buf, has_overflow,
                         overflow_bucket, overflow_count, actual_ovf_b, classify_i,
                         write_pos, read_b, dest_b, cur_swap, margin_b, flush_oob, margin_err>>
     ELSE LET b == margin_b
              bstart == bucket_starts[b]
              bend == bucket_starts[b + 1]
          IN IF bstart = bend
             THEN /\ margin_b' = margin_b + 1
                  /\ UNCHANGED <<bucketOf, phase, src, staging, bucket_counts, bucket_starts,
                                 write_blks, read_end_blks, swap_bufs, overflow_buf, has_overflow,
                                 overflow_bucket, overflow_count, actual_ovf_b, classify_i,
                                 write_pos, read_b, dest_b, cur_swap, flush_oob, margin_err>>
             ELSE LET aligned == AlignUp(bstart)
                      bwrite == write_blks[b] * K
                      frag == staging[b]
                      flen == Len(frag)
                      is_ovf == has_overflow /\ (overflow_bucket = b)
                  IN IF is_ovf
                     THEN \* Branch 1: overflow_buf splits across head_gap and tail
                          LET head_gap == aligned - bstart
                              tail_from_ovf == K - head_gap
                              tail_base == bwrite - K
                              ok == /\ Len(overflow_buf) = K
                                    /\ bwrite >= K
                                    /\ head_gap <= K
                                    /\ tail_base + tail_from_ovf + flen = bend
                                    /\ bstart + head_gap <= N
                                    /\ tail_base + tail_from_ovf + flen <= N
                              ovf_head == SubSeq(overflow_buf, 1, head_gap)
                              ovf_tail == SubSeq(overflow_buf, head_gap + 1, K)
                              s1 == IF ok THEN CopySlice(src, bstart + 1, ovf_head) ELSE src
                              s2 == IF ok THEN CopySlice(s1, tail_base + 1, ovf_tail) ELSE src
                              s3 == IF ok THEN CopySlice(s2, tail_base + tail_from_ovf + 1, frag) ELSE src
                          IN /\ margin_err' = (margin_err \/ ~ok)
                             /\ src' = s3
                             /\ margin_b' = margin_b + 1
                             /\ UNCHANGED <<bucketOf, phase, staging, bucket_counts, bucket_starts,
                                            write_blks, read_end_blks, swap_bufs, overflow_buf,
                                            has_overflow, overflow_bucket, overflow_count,
                                            actual_ovf_b, classify_i, write_pos, read_b,
                                            dest_b, cur_swap, flush_oob>>
                     ELSE IF bwrite > aligned /\ bwrite > bend
                     THEN \* Branch 2: excess elements beyond bend moved to head gap
                          LET excess == bwrite - bend
                              ok == /\ bwrite <= N
                                    /\ bstart + excess + flen = aligned
                              ex_slice == SubSeq(src, bend + 1, bwrite)
                              s1 == IF ok THEN CopySlice(src, bstart + 1, ex_slice) ELSE src
                              s2 == IF ok THEN CopySlice(s1, bstart + excess + 1, frag) ELSE src
                          IN /\ margin_err' = (margin_err \/ ~ok)
                             /\ src' = s2
                             /\ margin_b' = margin_b + 1
                             /\ UNCHANGED <<bucketOf, phase, staging, bucket_counts, bucket_starts,
                                            write_blks, read_end_blks, swap_bufs, overflow_buf,
                                            has_overflow, overflow_bucket, overflow_count,
                                            actual_ovf_b, classify_i, write_pos, read_b,
                                            dest_b, cur_swap, flush_oob>>
                     ELSE IF bwrite = aligned
                     THEN \* Branch 3: zero full blocks, entire bucket is in frag
                          LET ok == (flen = bend - bstart)
                              s1 == IF ok THEN CopySlice(src, bstart + 1, frag) ELSE src
                          IN /\ margin_err' = (margin_err \/ ~ok)
                             /\ src' = s1
                             /\ margin_b' = margin_b + 1
                             /\ UNCHANGED <<bucketOf, phase, staging, bucket_counts, bucket_starts,
                                            write_blks, read_end_blks, swap_bufs, overflow_buf,
                                            has_overflow, overflow_bucket, overflow_count,
                                            actual_ovf_b, classify_i, write_pos, read_b,
                                            dest_b, cur_swap, flush_oob>>
                     ELSE \* Branch 4: frag splits across head_gap and tail
                          LET head_gap == aligned - bstart
                              ok == /\ head_gap <= flen
                                    /\ bwrite + (flen - head_gap) = bend
                              f_head == SubSeq(frag, 1, head_gap)
                              f_tail == SubSeq(frag, head_gap + 1, flen)
                              s1 == IF ok THEN CopySlice(src, bstart + 1, f_head) ELSE src
                              s2 == IF ok THEN CopySlice(s1, bwrite + 1, f_tail) ELSE src
                          IN /\ margin_err' = (margin_err \/ ~ok)
                             /\ src' = s2
                             /\ margin_b' = margin_b + 1
                             /\ UNCHANGED <<bucketOf, phase, staging, bucket_counts, bucket_starts,
                                            write_blks, read_end_blks, swap_bufs, overflow_buf,
                                            has_overflow, overflow_bucket, overflow_count,
                                            actual_ovf_b, classify_i, write_pos, read_b,
                                            dest_b, cur_swap, flush_oob>>

DoneStutter ==
  /\ phase = "done"
  /\ UNCHANGED vars

Next ==
  \/ ClassifyStep
  \/ SetupPointers
  \/ PermutePickNext
  \/ PermuteSwapStep
  \/ WriteMarginStep
  \/ DoneStutter

Spec ==
  /\ Init
  /\ [][Next]_vars
  /\ WF_vars(ClassifyStep)
  /\ WF_vars(SetupPointers)
  /\ WF_vars(PermutePickNext)
  /\ WF_vars(PermuteSwapStep)
  /\ WF_vars(WriteMarginStep)

\* --- Properties ---

TypeOK ==
  /\ phase \in {"classify", "setup", "permute_pick", "permute_step", "margins", "done"}
  /\ Len(src) = N
  /\ \A i \in 1..N : src[i] \in 1..N
  /\ \A b \in 1..B : Len(staging[b]) <= K
  /\ has_overflow \in BOOLEAN
  /\ overflow_bucket \in 0..B
  /\ cur_swap \in 0..1

FlushNeverOverwritesUnread == ~flush_oob

MarginAssertionsHold == ~margin_err

AtMostOneOverflow ==
  /\ overflow_count <= 1
  /\ (has_overflow => (overflow_bucket /= 0 /\ actual_ovf_b = overflow_bucket))

\* Exact permutation + exact bucket partitioning upon completion
BucketsPartitioned ==
  phase = "done" =>
    /\ {src[i] : i \in 1..N} = 1..N
    /\ \A b \in 1..B :
         \A i \in (bucket_starts[b] + 1)..bucket_starts[b + 1] :
           bucketOf[src[i]] = b

EventuallyDone == <>(phase = "done")
====
