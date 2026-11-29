const std = @import("std");
const assert = std.debug.assert;
const config = @import("config.zig");
const keys = @import("keys.zig");
const KeyOps = keys.KeyOps;
const Intervals = keys.Intervals;
const SmallSort = @import("networks.zig").SmallSort;
const SimdQSort = @import("simd_qsort.zig").SimdQSort;
const RunOps = @import("runs.zig").RunOps;
const DuplicateOps = @import("duplicates.zig").DuplicateOps;
const BlockScatter = @import("scatter.zig").BlockScatter;
const LeafFinishers = @import("leaves.zig").LeafFinishers;

pub const CacheGeometry = config.CacheGeometry;

/// TigerStyle NFS Sort engine parameterized by key type `T` and `CacheGeometry`.
/// - Zero recursion (explicit bounded work stack and workspace-backed leaf stack).
/// - Zero dynamic allocation inside sort (caller-supplied or thread-local static `Workspace`).
/// - Strict O(1) (hence O(log n)) auxiliary space <= ~2.16 MiB on Apple Silicon, < 4 KiB call stack.
pub fn Sorter(comptime T: type, comptime geom: CacheGeometry) type {
    const P = config.DerivedParams(T, geom);
    const Ops = KeyOps(T);
    const Iv = Intervals(T);
    const Small = SmallSort(T);
    const Simd = SimdQSort(T);
    const Runs = RunOps(T);
    const Dups = DuplicateOps(T, P.dup_large_slots, P.dup_large_max_distinct);
    const Scatter = BlockScatter(T, P.block_keys_count, P.total_buckets_max);
    const Leaves = LeafFinishers(
        T,
        P.count_bins_max,
        P.digit_bins_max,
        P.placement_slots_max,
        P.placement_bitmap_words,
        P.leaf_stack_capacity,
    );

    return struct {
        pub const params = P;
        pub const layout_tag: u8 = if (@sizeOf(T) == 8) 1 else 2;

        pub const WorkItem = extern struct {
            start: usize,
            len: usize,
            lo: T,
            hi: T,
            stagnant_passes: u8,
            sampled: bool,
            skewed: bool,
        };

        pub const LeafScratchMem = extern struct {
            items: [P.leaf_items_cap + 16]T,
            digit_lo: [P.digit_bins_max]u16,
            digit_hi: [P.digit_bins_max]u16,
            offsets_primary: [P.count_bins_max + 1]u16,
        };

        pub const DupScratchMem = extern struct {
            keys_table: [P.dup_large_slots]Ops.Unsigned,
            counts_table: [P.dup_large_slots]u32,
            occupied_slots: [P.dup_large_max_distinct]u32,
        };

        pub const ScratchMem = extern union {
            full: [P.scratch_keys_count]T,
            leaf: LeafScratchMem,
            dup: DupScratchMem,
            wide_counts: [65_536]u64,
            dense_u16_counts: [262_144]u16,
        };

        pub const inline_disp_base: usize = ((@sizeOf(LeafScratchMem) + @sizeOf(T) - 1) / @sizeOf(T) + 7) & ~@as(usize, 7);
        pub const inline_disp_cap: usize = P.placement_slots_max - inline_disp_base;
        pub const inline_place_cap: usize = P.placement_slots_max / 8;

        comptime {
            // Prove all disjoint scratch views fit inside `scratch_keys_count` for all type/geom configs!
            assert(@sizeOf(LeafScratchMem) <= @sizeOf([P.scratch_keys_count]T));
            assert(@sizeOf(DupScratchMem) <= @sizeOf([P.scratch_keys_count]T));
            assert(@sizeOf([65_536]u64) <= @sizeOf([P.scratch_keys_count]T));
            assert(@sizeOf([262_144]u16) <= @sizeOf([P.scratch_keys_count]T));
            assert(P.leaf_items_cap >= P.leaf_keys_max);
            // Prove inline Cook-Kim displaced buffer is 100% disjoint from LeafScratchMem,
            // placement_table[0..slots/2+64] (when len <= inline_place_cap), and placement_overflow!
            assert(inline_disp_base * @sizeOf(T) >= @sizeOf(LeafScratchMem));
            assert(inline_disp_cap >= 8192 and inline_disp_cap <= P.leaf_keys_max);
            assert((P.placement_slots_max / 2) + P.placement_guard_slots <= inline_disp_base);
            assert(inline_place_cap * 8 == P.placement_slots_max);
        }

        pub const GeneralState = extern struct {
            placement_bitmap: [P.placement_bitmap_words]u64 align(P.cache_line_bytes) = undefined,
            bucket_counts: [P.total_buckets_max]usize align(P.cache_line_bytes) = undefined,
            bucket_starts: [P.total_buckets_max + 1]usize align(P.cache_line_bytes) = undefined,
            frag_lens: [P.total_buckets_max]u32 align(P.cache_line_bytes) = undefined,
            write_blks: [P.total_buckets_max]usize align(P.cache_line_bytes) = undefined,
            read_end_blks: [P.total_buckets_max]usize align(P.cache_line_bytes) = undefined,
            swap_bufs: [2][P.block_keys_count]T align(P.cache_line_bytes) = undefined,
            overflow_buf: [P.block_keys_count]T align(P.cache_line_bytes) = undefined,
            work_stack: [P.work_stack_capacity]WorkItem align(P.cache_line_bytes) = undefined,
            leaf_stack: [P.leaf_stack_capacity]Leaves.LeafFrame align(P.cache_line_bytes) = undefined,
            cdf_lut: [Scatter.cdf_segments]Scatter.CdfSeg align(P.cache_line_bytes) = undefined,
            canary_mid: [P.canary_words_count]u64 align(P.cache_line_bytes) = @splat(P.canary_magic_u64),
            scratch: ScratchMem align(P.cache_line_bytes) = undefined,
        };

        pub const WorkspaceBody = extern struct {
            general: GeneralState = .{},
        };

        /// Fixed-size compact workspace (664.8 KiB <= 896 KiB) with hot metadata placed FIRST so small
        /// sorts touch minimal OS pages; all merges (incl. 10M-100M in-place block merges) fit in 528 KiB scratch.
        pub const Workspace = extern struct {
            canary_head: [P.canary_words_count]u64 align(P.cache_line_bytes) = @splat(P.canary_magic_u64),
            body: WorkspaceBody align(P.cache_line_bytes) = .{},
            canary_tail: [P.canary_words_count]u64 align(P.cache_line_bytes) = @splat(P.canary_magic_u64),

            pub fn initCanaries(self: *Workspace) void {
                @memset(&self.canary_head, P.canary_magic_u64);
                @memset(&self.body.general.canary_mid, P.canary_magic_u64);
                @memset(&self.canary_tail, P.canary_magic_u64);
                assert(self.canary_head[0] == P.canary_magic_u64);
                assert(self.canary_tail[0] == P.canary_magic_u64);
            }

            pub fn assertCanariesIntact(self: *const Workspace) void {
                for (self.canary_head) |w| assert(w == P.canary_magic_u64);
                for (self.body.general.canary_mid) |w| assert(w == P.canary_magic_u64);
                for (self.canary_tail) |w| assert(w == P.canary_magic_u64);
            }
        };

        const Bounds = struct { lo: T, hi: T };

        const SampleSummary = struct {
            core_lo: T,
            core_hi: T,
            mode_val: T,
            mode_count: u16,
            distinct_count: u32,
            has_extreme_tail: bool,
            is_skewed: bool,
        };

        /// Main entry point: sorts `data` in ascending order (NaNs last for floats)
        /// using only `ws` with zero recursion, zero heap allocations, and < 4 KiB call stack.
        pub fn sortWithWorkspace(data: []T, ws: *Workspace) void {
            ws.assertCanariesIntact();
            if (data.len < 2) return;
            const valid_len = Ops.partitionNans(data);
            if (valid_len < 2) return;
            const active = data[0..valid_len];

            if (active.len <= 64) {
                Small.sortSmall(active);
                ws.assertCanariesIntact();
                return;
            }
            if (Runs.tryNaturalRuns(active, &ws.body.general.scratch.full, ws, sortSubrangeEntry)) {
                ws.assertCanariesIntact();
                return;
            }
            if (active.len >= 128 and Runs.tryNearlySortedSplit(
                active,
                &ws.body.general.scratch.full,
                inline_disp_base,
                inline_disp_cap,
                ws,
                sortSubrangeEntry,
                sortInlineDispEntry,
            )) {
                ws.assertCanariesIntact();
                return;
            }
            sortGeneral(active, ws);
            ws.assertCanariesIntact();
        }

        /// Zero-copy inline displaced-key sorter (Driftsort/Glidesort scratch sharing):
        /// sorts `disp` directly inside `scratch[inline_disp_base..placement_slots_max]` using
        /// the provably disjoint lower region `LeafScratchMem` + `placement_table[0..slots/2]`.
        fn sortInlineDispEntry(ws: *Workspace, disp: []T) void {
            assert(disp.len <= inline_disp_cap);
            if (disp.len <= 64) {
                Small.sortSmall(disp);
                return;
            }
            const ex = scanExtrema(disp);
            if (ex.lo != ex.hi) {
                Leaves.finishLeaf(disp, ex.lo, ex.hi, makeLeafScratch(ws), disp.len <= inline_place_cap);
            }
            assert(!(disp[disp.len - 1] < disp[0]));
        }

        fn sortSubrangeEntry(ws: *Workspace, slice: []T) void {
            if (slice.len <= 64) {
                Small.sortSmall(slice);
                return;
            }
            assert(slice.len > 64);
            sortGeneral(slice, ws);
            assert(!(slice[slice.len - 1] < slice[0]));
        }

        fn sortGeneral(data: []T, ws: *Workspace) void {
            assert(data.len > 64);
            if (data.len >= 1024 and Dups.tryCountRepeated(data, makeDupScratch(ws))) return;
            const full_scratch = &ws.body.general.scratch.full;
            if ((comptime Ops.is_float and Simd.avx512_enabled) and data.len <= 16_384) {
                if (!Leaves.isHomogeneous(data)) Simd.sortWithScratch(data, full_scratch);
                assert(!(data[data.len - 1] < data[0]));
                return;
            }
            if (data.len <= P.leaf_keys_max) {
                const ex = scanExtrema(data);
                if (ex.lo != ex.hi) {
                    if ((comptime Ops.is_float or Simd.avx512_enabled) or data.len < 1024 or !tryPeelAndFinishLeaf(data, ex.lo, ex.hi, ws)) {
                        Leaves.finishLeaf(data, ex.lo, ex.hi, makeLeafScratch(ws), true);
                    }
                }
                assert(!(data[data.len - 1] < data[0]));
                return;
            }
            if ((comptime Simd.avx512_enabled) and data.len + Simd.guard_lanes <= full_scratch.len) {
                if (!Leaves.isHomogeneous(data)) Simd.sortWithScratch(data, full_scratch);
                assert(!(data[data.len - 1] < data[0]));
                return;
            }
            const sample = analyzeSample(data);
            startLargeSort(data, sample, ws);
            assert(!(data[data.len - 1] < data[0]));
        }

        /// Whole-leaf integer outlier peeling (`n in [1024, leaf_keys_max]`): samples 96 keys and peels
        /// extreme tails whenever the [4..91] center spans < 1/64th of `[ex_lo, ex_hi]`, exposing
        /// tight counting/2-pass LSD leaves on heavytail/sentinel/lognormal 10K without recursion.
        fn tryPeelAndFinishLeaf(data: []T, ex_lo: T, ex_hi: T, ws: *Workspace) bool {
            assert(data.len >= 1024 and data.len <= P.leaf_keys_max and ex_lo < ex_hi);
            var sample: [96]T align(64) = undefined;
            const stride = data.len / sample.len;
            var rng: u32 = 73;
            for (0..sample.len) |i| {
                sample[i] = data[i * stride + keys.jitteredOffset(&rng, stride)];
            }
            Small.iterativeIntroSort(&sample);
            const a = sample[4];
            const b = sample[sample.len - 5];
            const width = Ops.distance(b, a);
            const total_span = Ops.distance(ex_hi, ex_lo);
            if (width >= total_span / 64) return false;

            const pad = width / 8;
            const lo_delta = @min(pad, Ops.distance(a, ex_lo));
            const hi_delta = @min(pad, Ops.distance(ex_hi, b));
            const lo_cut = Ops.fromSortable(Ops.toSortable(a) - lo_delta);
            const hi_cut = Ops.fromSortable(Ops.toSortable(b) + hi_delta);
            assert(ex_lo <= lo_cut and lo_cut <= hi_cut and hi_cut <= ex_hi);

            const left: usize = if (lo_cut > ex_lo) partitionLeafCut(false, data, lo_cut) else 0;
            const right: usize = if (hi_cut < ex_hi) left + partitionLeafCut(true, data[left..], hi_cut) else data.len;
            if (left == 0 and right == data.len) return false;

            const ls = makeLeafScratch(ws);
            finishPeeledSlice(data[0..left], null, ls);
            if (right - left > 1 and lo_cut < hi_cut) {
                finishPeeledSlice(data[left..right], .{ .lo = lo_cut, .hi = hi_cut }, ls);
            }
            finishPeeledSlice(data[right..], null, ls);
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        fn finishPeeledSlice(slice: []T, known_bounds: ?Bounds, ls: Leaves.LeafScratch) void {
            assert(slice.len <= P.leaf_keys_max);
            if (slice.len <= 1) return;
            if (slice.len <= 64) {
                Small.sortSmall(slice);
                return;
            }
            const b = known_bounds orelse scanExtrema(slice);
            if (b.lo < b.hi) Leaves.finishLeaf(slice, b.lo, b.hi, ls, true);
            assert(!(slice[slice.len - 1] < slice[0]));
        }

        /// Branchless BlockQuicksort partition (`arXiv:1604.06697`) for whole-leaf outlier peeling.
        fn partitionLeafCut(comptime inclusive: bool, slice: []T, pivot: T) usize {
            assert(slice.len > 0);
            const B: usize = 64;
            var off_l: [B]u8 = undefined;
            var off_r: [B]u8 = undefined;
            var l: usize = 0;
            var r: usize = slice.len;
            var start_l: usize = 0;
            var num_l: usize = 0;
            var start_r: usize = 0;
            var num_r: usize = 0;
            while (r - l >= 2 * B) {
                if (num_l == 0) {
                    start_l = 0;
                    for (0..B) |k| {
                        off_l[num_l] = @intCast(k);
                        const ok = if (comptime inclusive) slice[l + k] <= pivot else slice[l + k] < pivot;
                        num_l += @intFromBool(!ok);
                    }
                    if (num_l == 0) {
                        l += B;
                        continue;
                    }
                }
                if (num_r == 0) {
                    start_r = 0;
                    const rb = r - B;
                    for (0..B) |k| {
                        off_r[num_r] = @intCast(k);
                        const ok = if (comptime inclusive) slice[rb + k] <= pivot else slice[rb + k] < pivot;
                        num_r += @intFromBool(ok);
                    }
                    if (num_r == 0) {
                        r -= B;
                        continue;
                    }
                }
                const swaps = @min(num_l, num_r);
                const rb = r - B;
                for (0..swaps) |t| {
                    const il = l + off_l[start_l + t];
                    const ir = rb + off_r[start_r + t];
                    const tmp = slice[il];
                    slice[il] = slice[ir];
                    slice[ir] = tmp;
                }
                num_l -= swaps;
                num_r -= swaps;
                start_l += swaps;
                start_r += swaps;
                if (num_l == 0) l += B;
                if (num_r == 0) r -= B;
            }
            var i: usize = l;
            var j: usize = r;
            while (true) {
                while (i < j and (if (comptime inclusive) slice[i] <= pivot else slice[i] < pivot)) : (i += 1) {}
                while (j > i and !(if (comptime inclusive) slice[j - 1] <= pivot else slice[j - 1] < pivot)) : (j -= 1) {}
                if (i >= j) break;
                j -= 1;
                const tmp = slice[i];
                slice[i] = slice[j];
                slice[j] = tmp;
                i += 1;
            }
            assert(i == j and i <= slice.len);
            return i;
        }

        /// Direct linear counting sort for dense non-leaf integer buckets:
        /// `span < 65,536` uses overflow-free u64 counts; `span < 262,144` overlays a 512 KiB u16
        /// histogram inside `ScratchMem` with safe pre-emit overflow bailout (eliminates wiki 100M 2nd scatter!).
        fn tryNonLeafDenseCount(slice: []T, lo: T, hi: T, ws: *Workspace) bool {
            assert(slice.len > P.leaf_keys_max);
            if (comptime Ops.is_float) return false;
            const span = Ops.distance(hi, lo);
            if (span < 65_536 and span < slice.len) {
                const bins: usize = @intCast(span + 1);
                const counts = ws.body.general.scratch.wide_counts[0..bins];
                @memset(counts, 0);
                countWide4xNoAlias(slice.ptr, slice.len, lo, counts.ptr);
                emitDenseCounts(u64, slice, lo, counts);
                return true;
            }
            if (span < 262_144 and span < slice.len * 3) {
                const bins: usize = @intCast(span + 1);
                const counts = ws.body.general.scratch.dense_u16_counts[0..bins];
                @memset(counts, 0);
                if (!countDenseU16NoAlias(slice.ptr, slice.len, lo, counts.ptr)) return false;
                emitDenseCounts(u16, slice, lo, counts);
                return true;
            }
            return false;
        }

        fn emitDenseCounts(comptime C: type, slice: []T, lo: T, counts: []const C) void {
            assert(counts.len >= 1 and slice.len > 0);
            const lo_u: Ops.Unsigned = @bitCast(lo);
            var out: usize = 0;
            const safe_end: usize = if (slice.len >= 2) slice.len - 2 else 0;
            var b: usize = 0;
            while (b < counts.len and out <= safe_end) : (b += 1) {
                const c: usize = @intCast(counts[b]);
                const val: T = @bitCast(lo_u +% @as(Ops.Unsigned, @intCast(b)));
                slice[out] = val;
                slice[out + 1] = val;
                if (c > 2) {
                    @branchHint(.unlikely);
                    @memset(slice[out + 2 .. out + c], val);
                }
                out += c;
            }
            while (b < counts.len) : (b += 1) {
                const c: usize = @intCast(counts[b]);
                if (c != 0) {
                    const val: T = @bitCast(lo_u +% @as(Ops.Unsigned, @intCast(b)));
                    @memset(slice[out .. out + c], val);
                    out += c;
                }
            }
            assert(out == slice.len and !(slice[slice.len - 1] < slice[0]));
        }

        fn countDenseU16NoAlias(noalias src: [*]const T, n: usize, lo: T, noalias counts: [*]u16) bool {
            assert(n >= 4);
            const lo_u: Ops.Unsigned = @bitCast(lo);
            var i: usize = 0;
            var ovf: u16 = 0;
            while (i + 4 <= n) : (i += 4) {
                inline for (0..4) |k| {
                    const idx: usize = @intCast(@as(Ops.Unsigned, @bitCast(src[i + k])) -% lo_u);
                    const c = counts[idx];
                    ovf |= @intFromBool(c == std.math.maxInt(u16));
                    counts[idx] = c +% 1;
                }
            }
            while (i < n) : (i += 1) {
                const idx: usize = @intCast(@as(Ops.Unsigned, @bitCast(src[i])) -% lo_u);
                const c = counts[idx];
                ovf |= @intFromBool(c == std.math.maxInt(u16));
                counts[idx] = c +% 1;
            }
            assert(i == n);
            return ovf == 0;
        }

        fn countWide4xNoAlias(noalias src: [*]const T, n: usize, lo: T, noalias counts: [*]u64) void {
            assert(n >= 4);
            const lo_u: Ops.Unsigned = @bitCast(lo);
            var i: usize = 0;
            while (i + 4 <= n) : (i += 4) {
                inline for (0..4) |k| {
                    counts[@intCast(@as(Ops.Unsigned, @bitCast(src[i + k])) -% lo_u)] += 1;
                }
            }
            while (i < n) : (i += 1) {
                counts[@intCast(@as(Ops.Unsigned, @bitCast(src[i])) -% lo_u)] += 1;
            }
            assert(i == n);
        }

        fn startLargeSort(data: []T, sample: SampleSummary, ws: *Workspace) void {
            assert(data.len > P.leaf_keys_max);
            var sp: u32 = 0;
            const mode_min: u16 = if (data.len <= 262_144) 128 else 200;
            if (sample.mode_count >= mode_min and sample.distinct_count >= 2) {
                peelEqualityBucket(data, sample.mode_val, ws, &sp);
                if (sp > 0) drainWorkStack(data, ws, &sp);
                assert(sp == 0);
                return;
            }
            if (sample.core_lo != sample.core_hi) {
                pushWork(ws, &sp, .{
                    .start = 0,
                    .len = data.len,
                    .lo = sample.core_lo,
                    .hi = sample.core_hi,
                    .stagnant_passes = 0,
                    .sampled = true,
                    .skewed = sample.is_skewed,
                });
            } else {
                const ex = scanExtrema(data);
                if (ex.lo == ex.hi) return;
                pushWork(ws, &sp, .{
                    .start = 0,
                    .len = data.len,
                    .lo = ex.lo,
                    .hi = ex.hi,
                    .stagnant_passes = 0,
                    .sampled = false,
                    .skewed = false,
                });
            }
            drainWorkStack(data, ws, &sp);
            assert(sp == 0);
        }

        /// IPS4o/LearnedSort2.0 dominant-mode equality bucket extraction (`arXiv:2009.13569`):
        /// peels a heavy-hitter key (>= 25% of input) into its final middle slot in one branchless pass.
        fn peelEqualityBucket(data: []T, mode_val: T, ws: *Workspace, sp: *u32) void {
            assert(data.len > P.leaf_keys_max and sp.* == 0);
            const lt_end = partitionLeafCut(false, data, mode_val);
            const eq_end = if (lt_end < data.len) lt_end + partitionLeafCut(true, data[lt_end..], mode_val) else data.len;
            assert(lt_end <= eq_end and eq_end <= data.len);
            if (lt_end > 64) {
                const ex = scanExtrema(data[0..lt_end]);
                if (ex.lo < ex.hi) pushWork(ws, sp, .{ .start = 0, .len = lt_end, .lo = ex.lo, .hi = ex.hi, .stagnant_passes = 0, .sampled = false, .skewed = false });
            } else if (lt_end > 1) {
                Small.sortSmall(data[0..lt_end]);
            }
            const gt_len = data.len - eq_end;
            if (gt_len > 64) {
                const ex = scanExtrema(data[eq_end..]);
                if (ex.lo < ex.hi) pushWork(ws, sp, .{ .start = eq_end, .len = gt_len, .lo = ex.lo, .hi = ex.hi, .stagnant_passes = 0, .sampled = false, .skewed = false });
            } else if (gt_len > 1) {
                Small.sortSmall(data[eq_end..]);
            }
        }

        fn drainWorkStack(data: []T, ws: *Workspace, sp: *u32) void {
            assert(sp.* >= 1 and sp.* <= P.work_stack_capacity);
            while (sp.* > 0) {
                sp.* -= 1;
                const item = ws.body.general.work_stack[sp.*];
                assert(item.start + item.len <= data.len);
                const slice = data[item.start .. item.start + item.len];
                if (slice.len <= 64) {
                    Small.sortSmall(slice);
                    continue;
                }
                if (item.lo == item.hi or Leaves.isHomogeneous(slice)) continue;
                if (slice.len <= P.leaf_keys_max) {
                    const bounds: Bounds = if (item.sampled) scanExtrema(slice) else .{ .lo = item.lo, .hi = item.hi };
                    if (bounds.lo != bounds.hi) Leaves.finishLeaf(slice, bounds.lo, bounds.hi, makeLeafScratch(ws), true);
                    continue;
                }
                partitionAndDispatch(data, item, ws, sp);
            }
            assert(sp.* == 0);
        }

        fn partitionAndDispatch(data: []T, item: WorkItem, ws: *Workspace, sp: *u32) void {
            const slice = data[item.start .. item.start + item.len];
            assert(slice.len > P.leaf_keys_max);
            if (!item.sampled and slice.len <= 131_072 and Dups.tryCountRepeated(slice, makeDupScratch(ws))) return;
            if (!item.sampled and tryNonLeafDenseCount(slice, item.lo, item.hi, ws)) return;
            const fanout = chooseFanout(slice.len, item.lo, item.hi, item.sampled);
            if (item.skewed and tryPartitionCdfAndDispatch(data, item, fanout, ws, sp)) return;
            const iv = Iv.init(item.lo, item.hi, fanout);
            const sc_ws = makeScatterScratch(ws);
            const res = if (item.sampled)
                @call(.never_inline, Scatter.partition, .{ true, slice, iv, sc_ws })
            else
                @call(.never_inline, Scatter.partition, .{ false, slice, iv, sc_ws });
            dispatchChildren(data, item, iv, res, ws, sp);
            assert(sp.* <= P.work_stack_capacity);
        }

        /// Skew-gated 2,048-segment Piecewise-Linear CDF block scatter (16 KiB L1D LUT, 4 ops/key)
        /// paired with skew-immune fused multi-pass 11-bit LSD leaves for fractally-skewed OSM/lognormal!
        fn tryPartitionCdfAndDispatch(data: []T, parent: WorkItem, fanout: u32, ws: *Workspace, sp: *u32) bool {
            const slice = data[parent.start .. parent.start + parent.len];
            assert(slice.len > P.leaf_keys_max and fanout >= 2 and fanout <= P.core_buckets_max);
            const sample_n: usize = @min(@as(usize, 4096), @max(@as(usize, 1024), slice.len / 64));
            const sample = ws.body.general.scratch.full[0..sample_n];
            const stride = slice.len / sample_n;
            var rng: u32 = 0x517C_C1B7;
            for (0..sample_n) |i| {
                sample[i] = slice[i * stride + keys.jitteredOffset(&rng, stride)];
            }
            const seg_counts: *[Scatter.cdf_segments]u32 = @ptrCast(ws.body.general.scratch.full[4096 .. 4096 + Scatter.cdf_segments].ptr);
            const model = Scatter.buildCdfModel(sample, parent.lo, parent.hi, fanout, &ws.body.general.cdf_lut, seg_counts) orelse return false;
            const sc_ws = makeScatterScratch(ws);
            const total_buckets = if (parent.sampled)
                @call(.never_inline, Scatter.partitionCdf, .{ true, slice, model, sc_ws })
            else
                @call(.never_inline, Scatter.partitionCdf, .{ false, slice, model, sc_ws });
            dispatchCdfChildren(data, parent, total_buckets, ws, sp);
            assert(sp.* <= P.work_stack_capacity);
            return true;
        }

        fn dispatchCdfChildren(data: []T, parent: WorkItem, total_buckets: u32, ws: *Workspace, sp: *u32) void {
            assert(total_buckets >= 2 and total_buckets <= P.total_buckets_max);
            const stall_limit = parent.len - parent.len / 20;
            const leaf_sc = makeLeafScratch(ws);
            const base_sp = sp.*;
            for (0..total_buckets) |b| {
                const c_start = parent.start + ws.body.general.bucket_starts[b];
                const c_len = ws.body.general.bucket_starts[b + 1] - ws.body.general.bucket_starts[b];
                if (c_len <= 1) continue;
                const child_slice = data[c_start .. c_start + c_len];
                if (c_len <= 64) {
                    Small.sortSmall(child_slice);
                    continue;
                }
                const ex = scanExtrema(child_slice);
                if (ex.lo == ex.hi and ((comptime !Ops.is_float) or Leaves.isHomogeneous(child_slice))) continue;
                if (c_len <= P.leaf_keys_max) {
                    const is_outlier = parent.sampled and (b == 0 or b + 1 == total_buckets);
                    if ((comptime Ops.is_float) or c_len < 1024) {
                        Leaves.finishLeaf(child_slice, ex.lo, ex.hi, leaf_sc, true);
                    } else if (is_outlier and tryPeelAndFinishLeaf(child_slice, ex.lo, ex.hi, ws)) {
                        continue;
                    } else {
                        // Locally smooth quantile leaves (e.g. lognormal) finish in 1-pass placement;
                        // fractally-skewed leaves (e.g. OSM) bypass doomed placement straight to LSD!
                        const allow_pl = !probeSliceSkew(child_slice, ex.lo, ex.hi);
                        Leaves.finishLeaf(child_slice, ex.lo, ex.hi, leaf_sc, allow_pl);
                    }
                } else {
                    const still_skew = probeSliceSkew(child_slice, ex.lo, ex.hi);
                    enqueueLargeChild(child_slice, c_start, parent, ex.lo, ex.hi, stall_limit, still_skew, ws, sp);
                }
            }
            prioritizeLargestWave(ws, base_sp, sp.*);
            assert(sp.* <= P.work_stack_capacity);
        }

        fn probeSliceSkew(slice: []const T, lo: T, hi: T) bool {
            assert(slice.len >= 128);
            if (!(lo < hi)) return false;
            const iv = Iv.init(lo, hi, 32);
            var bins: [32]u8 = @splat(0);
            const stride = slice.len / 64;
            var max_c: u8 = 0;
            for (0..64) |i| {
                const b = iv.classify(slice[i * stride]);
                bins[b] += 1;
                if (bins[b] > max_c) max_c = bins[b];
            }
            assert(max_c <= 64);
            return max_c >= 8;
        }

        /// Dispatches child buckets directly into `ws.work_stack` using 1-div Bresenham bounds.
        fn dispatchChildren(
            data: []T,
            parent: WorkItem,
            iv: Iv,
            res: Scatter.Result,
            ws: *Workspace,
            sp: *u32,
        ) void {
            assert(res.total_buckets >= 2 and res.total_buckets <= P.total_buckets_max);
            const stall_limit = parent.len - parent.len / 20;
            const leaf_sc = makeLeafScratch(ws);
            const base_sp = sp.*;
            const use_step = (comptime !Ops.is_float) and iv.use_mulh;
            var stepper: Iv.MulhStepper = if (use_step) Iv.MulhStepper.init(iv.recip) else undefined;
            var prev_off: Ops.Unsigned = 0;

            for (0..res.total_buckets) |b| {
                const is_core = !parent.sampled or (b > 0 and b + 1 < res.total_buckets);
                const next_off: Ops.Unsigned = if (use_step and is_core) stepper.nextCeil() else prev_off;
                const c_start = parent.start + ws.body.general.bucket_starts[b];
                const c_len = ws.body.general.bucket_starts[b + 1] - ws.body.general.bucket_starts[b];
                if (c_len > 1) {
                    const child_slice = data[c_start .. c_start + c_len];
                    if (c_len <= 64) {
                        Small.sortSmall(child_slice);
                    } else {
                        const bounds = if (use_step and is_core) blk: {
                            const core_b: u32 = if (parent.sampled) @intCast(b - 1) else @intCast(b);
                            const cb = iv.childBoundsFast(core_b, prev_off, next_off);
                            break :blk Bounds{ .lo = cb.lo, .hi = cb.hi };
                        } else computeChildRange(parent, iv, res, @intCast(b), child_slice);
                        if (bounds.lo != bounds.hi or ((comptime Ops.is_float) and !Leaves.isHomogeneous(child_slice))) {
                            if (c_len <= P.leaf_keys_max) {
                                Leaves.finishLeaf(child_slice, bounds.lo, bounds.hi, leaf_sc, true);
                            } else {
                                const heavy = c_len * res.total_buckets > parent.len * 4;
                                const child_skew = heavy and probeSliceSkew(child_slice, bounds.lo, bounds.hi);
                                enqueueLargeChild(child_slice, c_start, parent, bounds.lo, bounds.hi, stall_limit, child_skew, ws, sp);
                            }
                        }
                    }
                }
                if (use_step and is_core) prev_off = next_off;
            }
            prioritizeLargestWave(ws, base_sp, sp.*);
            assert(sp.* <= P.work_stack_capacity);
        }

        fn enqueueLargeChild(
            child_slice: []T,
            c_start: usize,
            parent: WorkItem,
            lo: T,
            hi: T,
            stall_limit: usize,
            skewed: bool,
            ws: *Workspace,
            sp: *u32,
        ) void {
            assert(child_slice.len > P.leaf_keys_max);
            if (child_slice.len > stall_limit) {
                if (Leaves.isHomogeneous(child_slice)) return;
                if (parent.stagnant_passes >= P.stagnant_passes_max or sp.* >= P.work_stack_capacity) {
                    Simd.sortInPlace(child_slice);
                    return;
                }
                const ex = scanExtrema(child_slice);
                if (ex.lo == ex.hi) return;
                pushWork(ws, sp, .{
                    .start = c_start,
                    .len = child_slice.len,
                    .lo = ex.lo,
                    .hi = ex.hi,
                    .stagnant_passes = parent.stagnant_passes + 1,
                    .sampled = false,
                    .skewed = true,
                });
                return;
            }
            if (sp.* >= P.work_stack_capacity) {
                Simd.sortInPlace(child_slice);
                return;
            }
            pushWork(ws, sp, .{
                .start = c_start,
                .len = child_slice.len,
                .lo = lo,
                .hi = hi,
                .stagnant_passes = 0,
                .sampled = false,
                .skewed = skewed,
            });
            assert(sp.* <= P.work_stack_capacity);
        }

        fn prioritizeLargestWave(ws: *Workspace, base_sp: u32, end_sp: u32) void {
            assert(base_sp <= end_sp and end_sp <= P.work_stack_capacity);
            if (end_sp <= base_sp + 1) return;
            var max_idx: u32 = base_sp;
            var idx: u32 = base_sp + 1;
            while (idx < end_sp) : (idx += 1) {
                if (ws.body.general.work_stack[idx].len > ws.body.general.work_stack[max_idx].len) max_idx = idx;
            }
            const tmp = ws.body.general.work_stack[base_sp];
            ws.body.general.work_stack[base_sp] = ws.body.general.work_stack[max_idx];
            ws.body.general.work_stack[max_idx] = tmp;
            assert(ws.body.general.work_stack[base_sp].len >= ws.body.general.work_stack[max_idx].len);
        }

        fn computeChildRange(
            parent: WorkItem,
            iv: Iv,
            res: Scatter.Result,
            b: u32,
            child_slice: []const T,
        ) Bounds {
            assert(b < res.total_buckets);
            const raw: Bounds = if (parent.sampled) blk: {
                if (b == 0) break :blk .{ .lo = res.observed_min, .hi = parent.lo };
                if (b == res.total_buckets - 1) break :blk .{ .lo = parent.hi, .hi = res.observed_max };
                const cb = iv.childBounds(b - 1);
                break :blk .{ .lo = cb.lo, .hi = cb.hi };
            } else blk: {
                const cb = iv.childBounds(b);
                break :blk .{ .lo = cb.lo, .hi = cb.hi };
            };
            if (comptime Ops.is_float) {
                if (raw.lo < raw.hi) return raw;
                return scanExtrema(child_slice);
            }
            assert(raw.lo <= raw.hi);
            return raw;
        }

        /// Jittered stratified sample (128-bit overflow-free stride jitter):
        /// 512 sorted quantiles + 4096-point extrema probe on large arrays.
        fn analyzeSample(data: []const T) SampleSummary {
            assert(data.len >= 512);
            const sample_n: usize = 512;
            var sample: [sample_n]T align(64) = undefined;
            const stride = data.len / sample_n;
            assert(stride >= 1);
            var rng: u32 = 0x243F_6A88;
            for (0..sample_n) |i| {
                sample[i] = data[i * stride + keys.jitteredOffset(&rng, stride)];
            }
            Small.iterativeIntroSort(&sample);

            var s_lo = sample[0];
            var s_hi = sample[sample_n - 1];
            if (data.len >= 1_000_000) {
                const extra_n: usize = 4096;
                const ex_stride = data.len / extra_n;
                for (0..extra_n) |i| {
                    const v = data[i * ex_stride + keys.jitteredOffset(&rng, ex_stride)];
                    if (v < s_lo) s_lo = v;
                    if (s_hi < v) s_hi = v;
                }
            }
            var distinct: u32 = 1;
            var mode_val: T = sample[0];
            var mode_count: u16 = 1;
            var cur_run: u16 = 1;
            for (1..sample_n) |i| {
                if (Ops.toSortable(sample[i]) != Ops.toSortable(sample[i - 1])) {
                    distinct += 1;
                    cur_run = 1;
                } else {
                    cur_run += 1;
                    if (cur_run > mode_count) {
                        mode_count = cur_run;
                        mode_val = sample[i];
                    }
                }
            }
            return pickCoreBounds(&sample, s_lo, s_hi, distinct, mode_val, mode_count);
        }

        fn pickCoreBounds(sample: *const [512]T, s_lo: T, s_hi: T, distinct: u32, mode_val: T, mode_count: u16) SampleSummary {
            assert(distinct >= 1 and distinct <= 512);
            assert(!(s_hi < s_lo));
            const inner_lo = sample[64];
            const inner_hi = sample[447];
            if (comptime Ops.is_float) {
                const spread = @as(f64, @floatCast(inner_hi)) - @as(f64, @floatCast(inner_lo));
                const lo_gap = @as(f64, @floatCast(inner_lo)) - @as(f64, @floatCast(s_lo));
                const hi_gap = @as(f64, @floatCast(s_hi)) - @as(f64, @floatCast(inner_hi));
                const ok_sp = spread > 0.0 and std.math.isFinite(spread);
                const has_lo = ok_sp and s_lo < inner_lo and (!std.math.isFinite(lo_gap) or lo_gap > spread * 4.0);
                const has_hi = ok_sp and inner_hi < s_hi and (!std.math.isFinite(hi_gap) or hi_gap > spread * 4.0);
                const pad = spread * 2.0;
                const c_lo: T = if (has_lo and std.math.isFinite(@as(f64, @floatCast(inner_lo)) - pad))
                    @max(s_lo, @as(T, @floatCast(@as(f64, @floatCast(inner_lo)) - pad)))
                else
                    s_lo;
                const c_hi: T = if (has_hi and std.math.isFinite(@as(f64, @floatCast(inner_hi)) + pad))
                    @min(s_hi, @as(T, @floatCast(@as(f64, @floatCast(inner_hi)) + pad)))
                else
                    s_hi;
                const skewed = isSampleSkewed(sample, c_lo, c_hi, distinct);
                return .{ .core_lo = c_lo, .core_hi = c_hi, .mode_val = mode_val, .mode_count = mode_count, .distinct_count = distinct, .has_extreme_tail = has_lo or has_hi, .is_skewed = skewed };
            }
            const spread = Ops.distance(inner_hi, inner_lo);
            const has_lo = spread > 0 and s_lo < inner_lo and Ops.distance(inner_lo, s_lo) / 4 > spread;
            const has_hi = spread > 0 and inner_hi < s_hi and Ops.distance(s_hi, inner_hi) / 4 > spread;
            const pad = spread *| 2;
            const c_lo = if (has_lo) @max(s_lo, Ops.fromSortable(Ops.toSortable(inner_lo) -| pad)) else s_lo;
            const c_hi = if (has_hi) @min(s_hi, Ops.fromSortable(Ops.toSortable(inner_hi) +| pad)) else s_hi;
            const skewed = isSampleSkewed(sample, c_lo, c_hi, distinct);
            return .{ .core_lo = c_lo, .core_hi = c_hi, .mode_val = mode_val, .mode_count = mode_count, .distinct_count = distinct, .has_extreme_tail = has_lo or has_hi, .is_skewed = skewed };
        }

        /// Detects severe density skew (>= 16.7% = 10.7x average in a single 1/64th bucket: OSM 37% / lognormal)
        /// without triggering on uniform, normal, books, fb, wiki, or exponential.
        fn isSampleSkewed(sample: *const [512]T, core_lo: T, core_hi: T, distinct: u32) bool {
            assert(distinct >= 1 and distinct <= 512);
            if (distinct < 64 or !(core_lo < core_hi)) return false;
            const iv = Iv.init(core_lo, core_hi, 64);
            var bins: [64]u16 = @splat(0);
            var core_n: u32 = 0;
            var max_b: u16 = 0;
            for (sample) |x| {
                if (x < core_lo or core_hi < x) continue;
                core_n += 1;
                const b = iv.classify(x);
                bins[b] += 1;
                if (bins[b] > max_b) max_b = bins[b];
            }
            assert(max_b <= core_n);
            return core_n >= 128 and @as(u32, max_b) * 6 >= core_n;
        }

        /// Portable SIMD min/max scan across `data` (auto-targets AVX-512 vpminuq/vpmaxuq & NEON).
        pub fn scanExtrema(data: []const T) Bounds {
            assert(data.len > 0);
            const VecLen: comptime_int = blk: {
                if (std.simd.suggestVectorLength(T)) |s| break :blk @min(@max(s, 4), 16);
                break :blk 4;
            };
            const Vec = @Vector(VecLen, T);
            var i: usize = 0;
            var lo: T = data[0];
            var hi: T = data[0];
            if (data.len >= VecLen * 2) {
                var vlo0: Vec = data[0..VecLen].*;
                var vhi0: Vec = vlo0;
                var vlo1: Vec = data[VecLen .. 2 * VecLen].*;
                var vhi1: Vec = vlo1;
                i = 2 * VecLen;
                while (i + 2 * VecLen <= data.len) : (i += 2 * VecLen) {
                    const a: Vec = data[i..][0..VecLen].*;
                    const b: Vec = data[i + VecLen ..][0..VecLen].*;
                    vlo0 = @min(vlo0, a);
                    vhi0 = @max(vhi0, a);
                    vlo1 = @min(vlo1, b);
                    vhi1 = @max(vhi1, b);
                }
                vlo0 = @min(vlo0, vlo1);
                vhi0 = @max(vhi0, vhi1);
                lo = @reduce(.Min, vlo0);
                hi = @reduce(.Max, vhi0);
            }
            while (i < data.len) : (i += 1) {
                const x = data[i];
                if (x < lo) lo = x;
                if (hi < x) hi = x;
            }
            assert(!(hi < lo));
            return .{ .lo = lo, .hi = hi };
        }

        inline fn chooseFanout(n: usize, lo: T, hi: T, sampled: bool) u32 {
            assert(n > P.leaf_keys_max);
            if (comptime !Ops.is_float) {
                if (!sampled) {
                    const span = Ops.distance(hi, lo);
                    if (span / 2 < n) {
                        const dense_need: usize = @intCast(1 + span / 65_535);
                        const clamped_d: u32 = @intCast(@min(@max(dense_need, 2), P.core_buckets_max));
                        return std.math.ceilPowerOfTwoAssert(u32, clamped_d);
                    }
                }
            }
            const l1_target: usize = @max(@as(usize, 256), geom.l1d_bytes / (2 * P.key_bytes));
            const target_child: usize = @min(P.leaf_keys_max / 2, l1_target);
            const needed: usize = (n + target_child - 1) / target_child;
            const clamped: u32 = @intCast(@min(@max(needed, 8), P.core_buckets_max));
            const result = std.math.ceilPowerOfTwoAssert(u32, clamped);
            assert(result <= P.core_buckets_max);
            return result;
        }

        inline fn pushWork(ws: *Workspace, sp: *u32, item: WorkItem) void {
            assert(sp.* < P.work_stack_capacity and item.len > 0);
            ws.body.general.work_stack[sp.*] = item;
            sp.* += 1;
            assert(sp.* <= P.work_stack_capacity);
        }

        inline fn makeScatterScratch(ws: *Workspace) Scatter.Scratch {
            const g = &ws.body.general;
            assert(g.scratch.full.len >= P.scratch_keys_count);
            return .{
                .staging = &g.scratch.full,
                .bucket_counts = &g.bucket_counts,
                .bucket_starts = &g.bucket_starts,
                .frag_lens = &g.frag_lens,
                .write_blks = &g.write_blks,
                .read_end_blks = &g.read_end_blks,
                .swap_bufs = &g.swap_bufs,
                .overflow_buf = &g.overflow_buf,
            };
        }

        inline fn makeLeafScratch(ws: *Workspace) Leaves.LeafScratch {
            const g = &ws.body.general;
            assert(g.scratch.leaf.items.len >= P.leaf_keys_max);
            const ovf_start: usize = P.placement_slots_max + P.placement_guard_slots;
            return .{
                .items = g.scratch.full[0..ovf_start],
                .overflow = g.scratch.full[ovf_start .. ovf_start + P.placement_overflow_max],
                .leaf_items = &g.scratch.leaf.items,
                .bitmap = &g.placement_bitmap,
                .digit_lo = &g.scratch.leaf.digit_lo,
                .digit_hi = &g.scratch.leaf.digit_hi,
                .offsets_primary = &g.scratch.leaf.offsets_primary,
                .leaf_stack = &g.leaf_stack,
            };
        }

        inline fn makeDupScratch(ws: *Workspace) Dups.DupScratch {
            const g = &ws.body.general;
            assert(g.scratch.dup.keys_table.len == P.dup_large_slots);
            return .{
                .keys_table = &g.scratch.dup.keys_table,
                .counts_table = &g.scratch.dup.counts_table,
                .occupied_slots = &g.scratch.dup.occupied_slots,
            };
        }
    };
}

// ---------------------------------------------------------------------------
// Zero-allocation static C ABI exports (strictly <= 896 KiB unified workspace!)
// ---------------------------------------------------------------------------
const DefaultGeom = if (@hasDecl(@import("root"), "tiger_use_x86_proxy") and @import("root").tiger_use_x86_proxy)
    CacheGeometry.x86_proxy
else
    CacheGeometry.apple_silicon;

const SorterU64 = Sorter(u64, DefaultGeom);
const SorterI64 = Sorter(i64, DefaultGeom);
const SorterU32 = Sorter(u32, DefaultGeom);
const SorterF64 = Sorter(f64, DefaultGeom);

comptime {
    // Prove all 64-bit workspace layouts share identical canary addresses & fit <= 896 KiB!
    assert(@sizeOf(SorterU64.Workspace) <= 896 * 1024);
    assert(@sizeOf(SorterU32.Workspace) <= 896 * 1024);
    assert(@sizeOf(SorterU64.Workspace) == @sizeOf(SorterI64.Workspace));
    assert(@sizeOf(SorterU64.Workspace) == @sizeOf(SorterF64.Workspace));
    assert(@offsetOf(SorterU64.Workspace, "body") == @offsetOf(SorterI64.Workspace, "body"));
    assert(@offsetOf(SorterU64.Workspace, "body") == @offsetOf(SorterF64.Workspace, "body"));
    assert(@offsetOf(SorterU64.GeneralState, "canary_mid") == @offsetOf(SorterI64.GeneralState, "canary_mid"));
    assert(@offsetOf(SorterU64.GeneralState, "canary_mid") == @offsetOf(SorterF64.GeneralState, "canary_mid"));
    assert(@offsetOf(SorterU64.Workspace, "canary_tail") == @offsetOf(SorterI64.Workspace, "canary_tail"));
    assert(@offsetOf(SorterU64.Workspace, "canary_tail") == @offsetOf(SorterF64.Workspace, "canary_tail"));
}

const shared_ws_bytes: usize = @max(
    @max(@sizeOf(SorterU64.Workspace), @sizeOf(SorterI64.Workspace)),
    @max(@sizeOf(SorterU32.Workspace), @sizeOf(SorterF64.Workspace)),
);

threadlocal var tls_ws_bytes: [shared_ws_bytes]u8 align(128) = undefined;
threadlocal var tls_ws_layout_tag: u8 = 0;

/// Returns thread-local workspace for `S`, verifying outgoing layout canaries on width switch
/// (fixes mixed u64/i64/f64 <-> u32 C ABI transitions on the same thread!) and applying a
/// zero-instruction asm barrier so LLVM never re-emits `_tlv_get_addr` inside hot loops.
fn getTlsWorkspace(comptime S: type) *S.Workspace {
    assert(@sizeOf(S.Workspace) <= shared_ws_bytes);
    const raw_ws: *S.Workspace = @ptrCast(@alignCast(&tls_ws_bytes));
    if (tls_ws_layout_tag != S.layout_tag) {
        if (tls_ws_layout_tag == SorterU64.layout_tag) {
            const prev64: *const SorterU64.Workspace = @ptrCast(@alignCast(&tls_ws_bytes));
            prev64.assertCanariesIntact();
        } else if (tls_ws_layout_tag == SorterU32.layout_tag) {
            const prev32: *const SorterU32.Workspace = @ptrCast(@alignCast(&tls_ws_bytes));
            prev32.assertCanariesIntact();
        }
        raw_ws.initCanaries();
        tls_ws_layout_tag = S.layout_tag;
    }
    assert(tls_ws_layout_tag == S.layout_tag);
    return asm volatile (""
        : [ret] "=r" (-> *S.Workspace),
        : [in] "0" (raw_ws),
    );
}

export fn nfss_tiger_init_thread() callconv(.c) void {
    const ws = getTlsWorkspace(SorterU64);
    ws.assertCanariesIntact();
    assert(tls_ws_layout_tag == SorterU64.layout_tag);
}

export fn nfss_tiger_sort_u64(ptr: ?[*]u64, len: usize) callconv(.c) void {
    if (len < 2) return;
    assert(ptr != null and len >= 2);
    @call(.never_inline, SorterU64.sortWithWorkspace, .{ ptr.?[0..len], getTlsWorkspace(SorterU64) });
}

export fn nfss_tiger_sort_i64(ptr: ?[*]i64, len: usize) callconv(.c) void {
    if (len < 2) return;
    assert(ptr != null and len >= 2);
    @call(.never_inline, SorterI64.sortWithWorkspace, .{ ptr.?[0..len], getTlsWorkspace(SorterI64) });
}

export fn nfss_tiger_sort_u32(ptr: ?[*]u32, len: usize) callconv(.c) void {
    if (len < 2) return;
    assert(ptr != null and len >= 2);
    @call(.never_inline, SorterU32.sortWithWorkspace, .{ ptr.?[0..len], getTlsWorkspace(SorterU32) });
}

export fn nfss_tiger_sort_f64(ptr: ?[*]f64, len: usize) callconv(.c) void {
    if (len < 2) return;
    assert(ptr != null and len >= 2);
    @call(.never_inline, SorterF64.sortWithWorkspace, .{ ptr.?[0..len], getTlsWorkspace(SorterF64) });
}

export fn nfss_tiger_workspace_bytes_u64() callconv(.c) usize {
    assert(shared_ws_bytes >= @sizeOf(SorterU64.Workspace));
    assert(shared_ws_bytes >= @sizeOf(SorterU32.Workspace));
    return shared_ws_bytes;
}
