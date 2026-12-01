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

/// Internal module re-exports for `tests/` and `verify/` (keeps `src/` free of test files).
pub const internals = struct {
    pub const key_ops = keys;
    pub const networks = @import("networks.zig");
    pub const simd_qsort = @import("simd_qsort.zig");
    pub const runs = @import("runs.zig");
    pub const duplicates = @import("duplicates.zig");
    pub const scatter = @import("scatter.zig");
    pub const leaves = @import("leaves.zig");
};

/// Single-threaded, zero-recursion, zero-allocation numeric sort engine (`664.8 KiB` workspace).
pub fn Sorter(comptime T: type, comptime geom: CacheGeometry) type {
    const P = config.DerivedParams(T, geom);
    const Ops = KeyOps(T);
    const Iv = Intervals(T);
    const Small = SmallSort(T);
    const Simd = SimdQSort(T);
    const Runs = RunOps(T);
    const Dups = DuplicateOps(T);
    const Scatter = BlockScatter(T, P.block_keys_count, P.total_buckets_max);
    const Leaves = LeafFinishers(T, P);

    return struct {
        const Self = @This();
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
            assert(@sizeOf(LeafScratchMem) <= @sizeOf([P.scratch_keys_count]T));
            assert(@sizeOf(DupScratchMem) <= @sizeOf([P.scratch_keys_count]T));
            assert(@sizeOf([65_536]u64) <= @sizeOf([P.scratch_keys_count]T));
            assert(@sizeOf([262_144]u16) <= @sizeOf([P.scratch_keys_count]T));
            assert(P.leaf_items_cap >= P.leaf_keys_max);
            assert(inline_disp_base * @sizeOf(T) >= @sizeOf(LeafScratchMem));
            assert(inline_disp_cap >= 8192);
            assert(inline_disp_cap <= P.leaf_keys_max);
            assert((P.placement_slots_max / 2) + P.placement_guard_slots <= inline_disp_base);
            assert(inline_place_cap * 8 == P.placement_slots_max);
        }

        pub const State = extern struct {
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

        /// Fixed-size compact workspace (`664.8 KiB`) with hot metadata first and ReleaseSafe canaries.
        pub const Workspace = extern struct {
            canary_head: [P.canary_words_count]u64 align(P.cache_line_bytes) = @splat(P.canary_magic_u64),
            state: State align(P.cache_line_bytes) = .{},
            canary_tail: [P.canary_words_count]u64 align(P.cache_line_bytes) = @splat(P.canary_magic_u64),

            pub fn initCanaries(self: *Workspace) void {
                @memset(&self.canary_head, P.canary_magic_u64);
                @memset(&self.state.canary_mid, P.canary_magic_u64);
                @memset(&self.canary_tail, P.canary_magic_u64);
                assert(self.canary_head[0] == P.canary_magic_u64);
                assert(self.canary_tail[0] == P.canary_magic_u64);
            }

            pub fn assertCanariesIntact(self: *const Workspace) void {
                for (self.canary_head) |w| assert(w == P.canary_magic_u64);
                for (self.state.canary_mid) |w| assert(w == P.canary_magic_u64);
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

        const AdaptiveHooks = struct {
            pub const inline_base: usize = Self.inline_disp_base;
            pub const inline_cap: usize = Self.inline_disp_cap;

            pub fn sortRemainder(ws: *Workspace, slice: []T) void {
                if (slice.len <= 64) {
                    Small.sortSmall(slice);
                    return;
                }
                assert(slice.len > 64);
                Self.sortGeneral(slice, ws);
                assert(!(slice[slice.len - 1] < slice[0]));
            }

            pub fn sortInline(ws: *Workspace, disp: []T) void {
                assert(disp.len <= inline_cap);
                if (disp.len <= 64) {
                    Small.sortSmall(disp);
                    return;
                }
                const ex = scanExtrema(disp);
                if (ex.lo != ex.hi) Leaves.finishLeaf(disp, ex.lo, ex.hi, makeLeafScratch(ws), disp.len <= inline_place_cap);
                assert(!(disp[disp.len - 1] < disp[0]));
            }
        };

        /// Main entry point: sorts `data` ascending (NaNs last for floats) using only `ws`.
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
            if (Runs.tryAdaptiveSort(active, &ws.state.scratch.full, ws, AdaptiveHooks)) {
                ws.assertCanariesIntact();
                return;
            }
            sortGeneral(active, ws);
            ws.assertCanariesIntact();
        }

        fn sortGeneral(data: []T, ws: *Workspace) void {
            assert(data.len > 64);
            const dup = &ws.state.scratch.dup;
            if (data.len >= 1024 and Dups.trySortLarge(data, &dup.keys_table, &dup.counts_table, &dup.occupied_slots)) return;
            const full_scratch = &ws.state.scratch.full;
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
            startLargeSort(data, analyzeSample(data), ws);
            assert(!(data[data.len - 1] < data[0]));
        }

        // --- Leaf Outlier Peeling & Non-Leaf Dense Counting ---

        fn tryPeelAndFinishLeaf(data: []T, ex_lo: T, ex_hi: T, ws: *Workspace) bool {
            assert(data.len >= 1024);
            assert(data.len <= P.leaf_keys_max);
            assert(ex_lo < ex_hi);
            var sample: [96]T align(64) = undefined;
            const stride = data.len / sample.len;
            var rng: u32 = 73;
            for (0..sample.len) |i| sample[i] = data[i * stride + keys.jitteredOffset(&rng, stride)];
            Simd.sortInPlace(&sample);
            const a = sample[4];
            const b = sample[sample.len - 5];
            const width = Ops.distance(b, a);
            if (width >= Ops.distance(ex_hi, ex_lo) / 64) return false;

            const pad = width / 8;
            const lo_cut = Ops.fromSortable(Ops.toSortable(a) - @min(pad, Ops.distance(a, ex_lo)));
            const hi_cut = Ops.fromSortable(Ops.toSortable(b) + @min(pad, Ops.distance(ex_hi, b)));
            assert(ex_lo <= lo_cut);
            assert(lo_cut <= hi_cut);
            assert(hi_cut <= ex_hi);

            const left: usize = if (lo_cut > ex_lo) Simd.partition(false, data, lo_cut) else 0;
            const right: usize = if (hi_cut < ex_hi and left < data.len) left + Simd.partition(true, data[left..], hi_cut) else data.len;
            if (left == 0 and right == data.len) return false;

            const ls = makeLeafScratch(ws);
            finishPeeledSlice(data[0..left], null, ls);
            if (right - left > 1 and lo_cut < hi_cut) finishPeeledSlice(data[left..right], .{ .lo = lo_cut, .hi = hi_cut }, ls);
            finishPeeledSlice(data[right..], null, ls);
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        fn finishPeeledSlice(slice: []T, known_bounds: ?Bounds, ls: Leaves.LeafScratch) void {
            assert(slice.len <= P.leaf_keys_max);
            if (slice.len <= 1) return;
            if (slice.len <= 64) { Small.sortSmall(slice); return; }
            const b = known_bounds orelse scanExtrema(slice);
            if (b.lo < b.hi) Leaves.finishLeaf(slice, b.lo, b.hi, ls, true);
            assert(!(slice[slice.len - 1] < slice[0]));
        }

        fn tryNonLeafDenseCount(slice: []T, lo: T, hi: T, ws: *Workspace) bool {
            assert(slice.len > P.leaf_keys_max);
            if (comptime Ops.is_float) return false;
            const span = Ops.distance(hi, lo);
            if (span < 65_536 and span < slice.len) {
                const counts = ws.state.scratch.wide_counts[0..@intCast(span + 1)];
                @memset(counts, 0);
                countWide4xNoAlias(slice.ptr, slice.len, lo, counts.ptr);
                emitDenseCounts(u64, slice, lo, counts);
                return true;
            }
            if (span < 262_144 and span < slice.len * 3) {
                const counts = ws.state.scratch.dense_u16_counts[0..@intCast(span + 1)];
                @memset(counts, 0);
                if (!countDenseU16NoAlias(slice.ptr, slice.len, lo, counts.ptr)) return false;
                emitDenseCounts(u16, slice, lo, counts);
                return true;
            }
            return false;
        }

        fn emitDenseCounts(comptime C: type, slice: []T, lo: T, counts: []const C) void {
            assert(counts.len >= 1);
            assert(slice.len > 0);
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
                    @memset(slice[out .. out + c], @bitCast(lo_u +% @as(Ops.Unsigned, @intCast(b))));
                    out += c;
                }
            }
            assert(out == slice.len);
            assert(!(slice[slice.len - 1] < slice[0]));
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
                inline for (0..4) |k| counts[@intCast(@as(Ops.Unsigned, @bitCast(src[i + k])) -% lo_u)] += 1;
            }
            while (i < n) : (i += 1) counts[@intCast(@as(Ops.Unsigned, @bitCast(src[i])) -% lo_u)] += 1;
            assert(i == n);
        }

        // --- Bounded WorkStack Orchestration ---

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
                pushWork(ws, &sp, .{ .start = 0, .len = data.len, .lo = sample.core_lo, .hi = sample.core_hi, .stagnant_passes = 0, .sampled = true, .skewed = sample.is_skewed });
            } else {
                const ex = scanExtrema(data);
                if (ex.lo == ex.hi) return;
                pushWork(ws, &sp, .{ .start = 0, .len = data.len, .lo = ex.lo, .hi = ex.hi, .stagnant_passes = 0, .sampled = false, .skewed = false });
            }
            drainWorkStack(data, ws, &sp);
            assert(sp == 0);
        }

        /// IPS4o dominant-mode equality bucket extraction (`arXiv:2009.13569`).
        fn peelEqualityBucket(data: []T, mode_val: T, ws: *Workspace, sp: *u32) void {
            assert(data.len > P.leaf_keys_max);
            assert(sp.* == 0);
            const lt_end = Simd.partition(false, data, mode_val);
            const eq_end = if (lt_end < data.len) lt_end + Simd.partition(true, data[lt_end..], mode_val) else data.len;
            assert(lt_end <= eq_end);
            assert(eq_end <= data.len);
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
            assert(sp.* >= 1);
            assert(sp.* <= P.work_stack_capacity);
            while (sp.* > 0) {
                sp.* -= 1;
                const item = ws.state.work_stack[sp.*];
                assert(item.start + item.len <= data.len);
                const slice = data[item.start .. item.start + item.len];
                if (slice.len <= 64) { Small.sortSmall(slice); continue; }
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
            const dup = &ws.state.scratch.dup;
            if (!item.sampled and slice.len <= 131_072 and Dups.trySortLarge(slice, &dup.keys_table, &dup.counts_table, &dup.occupied_slots)) return;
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

        fn tryPartitionCdfAndDispatch(data: []T, parent: WorkItem, fanout: u32, ws: *Workspace, sp: *u32) bool {
            const slice = data[parent.start .. parent.start + parent.len];
            assert(slice.len > P.leaf_keys_max);
            assert(fanout >= 2);
            assert(fanout <= P.core_buckets_max);
            const sample_n: usize = @min(@as(usize, 4096), @max(@as(usize, 1024), slice.len / 64));
            const sample = ws.state.scratch.full[0..sample_n];
            const stride = slice.len / sample_n;
            var rng: u32 = 0x517C_C1B7;
            for (0..sample_n) |i| sample[i] = slice[i * stride + keys.jitteredOffset(&rng, stride)];
            const seg_counts: *[Scatter.cdf_segments]u32 = @ptrCast(ws.state.scratch.full[4096 .. 4096 + Scatter.cdf_segments].ptr);
            const model = Scatter.buildCdfModel(sample, parent.lo, parent.hi, fanout, &ws.state.cdf_lut, seg_counts) orelse return false;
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
            assert(total_buckets >= 2);
            assert(total_buckets <= P.total_buckets_max);
            const stall_limit = parent.len - parent.len / 20;
            const leaf_sc = makeLeafScratch(ws);
            const base_sp = sp.*;
            for (0..total_buckets) |b| {
                const c_start = parent.start + ws.state.bucket_starts[b];
                const c_len = ws.state.bucket_starts[b + 1] - ws.state.bucket_starts[b];
                if (c_len <= 1) continue;
                const child_slice = data[c_start .. c_start + c_len];
                if (c_len <= 64) { Small.sortSmall(child_slice); continue; }
                const ex = scanExtrema(child_slice);
                if (ex.lo == ex.hi and ((comptime !Ops.is_float) or Leaves.isHomogeneous(child_slice))) continue;
                if (c_len <= P.leaf_keys_max) {
                    const is_outlier = parent.sampled and (b == 0 or b + 1 == total_buckets);
                    if ((comptime Ops.is_float) or c_len < 1024) {
                        Leaves.finishLeaf(child_slice, ex.lo, ex.hi, leaf_sc, true);
                    } else if (is_outlier and tryPeelAndFinishLeaf(child_slice, ex.lo, ex.hi, ws)) {
                        continue;
                    } else {
                        Leaves.finishLeaf(child_slice, ex.lo, ex.hi, leaf_sc, !probeSliceSkew(child_slice, ex.lo, ex.hi));
                    }
                } else {
                    enqueueLargeChild(child_slice, c_start, parent, ex.lo, ex.hi, stall_limit, probeSliceSkew(child_slice, ex.lo, ex.hi), ws, sp);
                }
            }
            prioritizeLargestWave(ws, base_sp, sp.*);
            assert(sp.* <= P.work_stack_capacity);
        }

        fn dispatchChildren(data: []T, parent: WorkItem, iv: Iv, res: Scatter.Result, ws: *Workspace, sp: *u32) void {
            assert(res.total_buckets >= 2);
            assert(res.total_buckets <= P.total_buckets_max);
            const stall_limit = parent.len - parent.len / 20;
            const leaf_sc = makeLeafScratch(ws);
            const base_sp = sp.*;
            const use_step = (comptime !Ops.is_float) and iv.use_mulh;
            var stepper: Iv.MulhStepper = if (use_step) Iv.MulhStepper.init(iv.recip) else undefined;
            var prev_off: Ops.Unsigned = 0;
            for (0..res.total_buckets) |b| {
                const is_core = !parent.sampled or (b > 0 and b + 1 < res.total_buckets);
                const next_off: Ops.Unsigned = if (use_step and is_core) stepper.nextCeil() else prev_off;
                const c_start = parent.start + ws.state.bucket_starts[b];
                const c_len = ws.state.bucket_starts[b + 1] - ws.state.bucket_starts[b];
                if (c_len > 1) {
                    const child_slice = data[c_start .. c_start + c_len];
                    if (c_len <= 64) {
                        Small.sortSmall(child_slice);
                    } else {
                        const bounds = if (use_step and is_core) blk: {
                            const cb = iv.childBoundsFast(if (parent.sampled) @intCast(b - 1) else @intCast(b), prev_off, next_off);
                            break :blk Bounds{ .lo = cb.lo, .hi = cb.hi };
                        } else computeChildRange(parent, iv, res, @intCast(b), child_slice);
                        if (bounds.lo != bounds.hi or ((comptime Ops.is_float) and !Leaves.isHomogeneous(child_slice))) {
                            if (c_len <= P.leaf_keys_max) {
                                Leaves.finishLeaf(child_slice, bounds.lo, bounds.hi, leaf_sc, true);
                            } else {
                                const child_skew = (c_len * res.total_buckets > parent.len * 4) and probeSliceSkew(child_slice, bounds.lo, bounds.hi);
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

        fn enqueueLargeChild(child_slice: []T, c_start: usize, parent: WorkItem, lo: T, hi: T, stall_limit: usize, skewed: bool, ws: *Workspace, sp: *u32) void {
            assert(child_slice.len > P.leaf_keys_max);
            if (child_slice.len > stall_limit) {
                if (Leaves.isHomogeneous(child_slice)) return;
                if (parent.stagnant_passes >= P.stagnant_passes_max or sp.* >= P.work_stack_capacity) {
                    Simd.sortInPlace(child_slice);
                    return;
                }
                const ex = scanExtrema(child_slice);
                if (ex.lo == ex.hi) return;
                pushWork(ws, sp, .{ .start = c_start, .len = child_slice.len, .lo = ex.lo, .hi = ex.hi, .stagnant_passes = parent.stagnant_passes + 1, .sampled = false, .skewed = true });
                return;
            }
            if (sp.* >= P.work_stack_capacity) { Simd.sortInPlace(child_slice); return; }
            pushWork(ws, sp, .{ .start = c_start, .len = child_slice.len, .lo = lo, .hi = hi, .stagnant_passes = 0, .sampled = false, .skewed = skewed });
            assert(sp.* <= P.work_stack_capacity);
        }

        fn prioritizeLargestWave(ws: *Workspace, base_sp: u32, end_sp: u32) void {
            assert(base_sp <= end_sp);
            assert(end_sp <= P.work_stack_capacity);
            if (end_sp <= base_sp + 1) return;
            var max_idx: u32 = base_sp;
            for (base_sp + 1..end_sp) |idx| {
                if (ws.state.work_stack[idx].len > ws.state.work_stack[max_idx].len) max_idx = @intCast(idx);
            }
            const tmp = ws.state.work_stack[base_sp];
            ws.state.work_stack[base_sp] = ws.state.work_stack[max_idx];
            ws.state.work_stack[max_idx] = tmp;
            assert(ws.state.work_stack[base_sp].len >= ws.state.work_stack[max_idx].len);
        }

        fn computeChildRange(parent: WorkItem, iv: Iv, res: Scatter.Result, b: u32, child_slice: []const T) Bounds {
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
            if (comptime Ops.is_float) return if (raw.lo < raw.hi) raw else scanExtrema(child_slice);
            assert(raw.lo <= raw.hi);
            return raw;
        }

        // --- Sampling, Skew Probing, SIMD Extrema & Workspace Views ---

        fn analyzeSample(data: []const T) SampleSummary {
            assert(data.len >= 512);
            var sample: [512]T align(64) = undefined;
            const stride = data.len / sample.len;
            assert(stride >= 1);
            var rng: u32 = 0x243F_6A88;
            for (0..sample.len) |i| sample[i] = data[i * stride + keys.jitteredOffset(&rng, stride)];
            Simd.sortInPlace(&sample);

            var s_lo = sample[0];
            var s_hi = sample[sample.len - 1];
            if (data.len >= 1_000_000) {
                const ex_stride = data.len / 4096;
                for (0..4096) |i| {
                    const v = data[i * ex_stride + keys.jitteredOffset(&rng, ex_stride)];
                    if (v < s_lo) s_lo = v;
                    if (s_hi < v) s_hi = v;
                }
            }
            var distinct: u32 = 1;
            var mode_val: T = sample[0];
            var mode_count: u16 = 1;
            var cur_run: u16 = 1;
            for (1..sample.len) |i| {
                if (Ops.toSortable(sample[i]) != Ops.toSortable(sample[i - 1])) {
                    distinct += 1;
                    cur_run = 1;
                } else {
                    cur_run += 1;
                    if (cur_run > mode_count) { mode_count = cur_run; mode_val = sample[i]; }
                }
            }
            return pickCoreBounds(&sample, s_lo, s_hi, distinct, mode_val, mode_count);
        }

        fn pickCoreBounds(sample: *const [512]T, s_lo: T, s_hi: T, distinct: u32, mode_val: T, mode_count: u16) SampleSummary {
            assert(distinct >= 1);
            assert(distinct <= 512);
            assert(!(s_hi < s_lo));
            const inner_lo = sample[64];
            const inner_hi = sample[447];
            var c_lo = s_lo;
            var c_hi = s_hi;
            var has_tail = false;
            if (comptime Ops.is_float) {
                const spread = @as(f64, @floatCast(inner_hi)) - @as(f64, @floatCast(inner_lo));
                const lo_gap = @as(f64, @floatCast(inner_lo)) - @as(f64, @floatCast(s_lo));
                const hi_gap = @as(f64, @floatCast(s_hi)) - @as(f64, @floatCast(inner_hi));
                const ok_sp = spread > 0.0 and std.math.isFinite(spread);
                const has_lo = ok_sp and s_lo < inner_lo and (!std.math.isFinite(lo_gap) or lo_gap > spread * 4.0);
                const has_hi = ok_sp and inner_hi < s_hi and (!std.math.isFinite(hi_gap) or hi_gap > spread * 4.0);
                const pad = spread * 2.0;
                if (has_lo and std.math.isFinite(@as(f64, @floatCast(inner_lo)) - pad)) c_lo = @max(s_lo, @as(T, @floatCast(@as(f64, @floatCast(inner_lo)) - pad)));
                if (has_hi and std.math.isFinite(@as(f64, @floatCast(inner_hi)) + pad)) c_hi = @min(s_hi, @as(T, @floatCast(@as(f64, @floatCast(inner_hi)) + pad)));
                has_tail = has_lo or has_hi;
            } else {
                const spread = Ops.distance(inner_hi, inner_lo);
                const has_lo = spread > 0 and s_lo < inner_lo and Ops.distance(inner_lo, s_lo) / 4 > spread;
                const has_hi = spread > 0 and inner_hi < s_hi and Ops.distance(s_hi, inner_hi) / 4 > spread;
                const pad = spread *| 2;
                if (has_lo) c_lo = @max(s_lo, Ops.fromSortable(Ops.toSortable(inner_lo) -| pad));
                if (has_hi) c_hi = @min(s_hi, Ops.fromSortable(Ops.toSortable(inner_hi) +| pad));
                has_tail = has_lo or has_hi;
            }
            return .{ .core_lo = c_lo, .core_hi = c_hi, .mode_val = mode_val, .mode_count = mode_count, .distinct_count = distinct, .has_extreme_tail = has_tail, .is_skewed = isSampleSkewed(sample, c_lo, c_hi, distinct) };
        }

        fn isSampleSkewed(sample: *const [512]T, core_lo: T, core_hi: T, distinct: u32) bool {
            assert(distinct >= 1);
            assert(distinct <= 512);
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
                lo = @reduce(.Min, @min(vlo0, vlo1));
                hi = @reduce(.Max, @max(vhi0, vhi1));
            }
            while (i < data.len) : (i += 1) {
                if (data[i] < lo) lo = data[i];
                if (hi < data[i]) hi = data[i];
            }
            assert(!(hi < lo));
            return .{ .lo = lo, .hi = hi };
        }

        inline fn chooseFanout(n: usize, lo: T, hi: T, sampled: bool) u32 {
            assert(n > P.leaf_keys_max);
            if ((comptime !Ops.is_float) and !sampled) {
                const span = Ops.distance(hi, lo);
                if (span / 2 < n) {
                    const dense_need: u32 = @intCast(@min(@max(1 + span / 65_535, 2), P.core_buckets_max));
                    return std.math.ceilPowerOfTwoAssert(u32, dense_need);
                }
            }
            const target_child: usize = @min(P.leaf_keys_max / 2, @max(@as(usize, 256), geom.l1d_bytes / (2 * P.key_bytes)));
            const clamped: u32 = @intCast(@min(@max((n + target_child - 1) / target_child, 8), P.core_buckets_max));
            const result = std.math.ceilPowerOfTwoAssert(u32, clamped);
            assert(result <= P.core_buckets_max);
            return result;
        }

        inline fn pushWork(ws: *Workspace, sp: *u32, item: WorkItem) void {
            assert(sp.* < P.work_stack_capacity);
            assert(item.len > 0);
            ws.state.work_stack[sp.*] = item;
            sp.* += 1;
            assert(sp.* <= P.work_stack_capacity);
        }

        inline fn makeScatterScratch(ws: *Workspace) Scatter.Scratch {
            const st = &ws.state;
            assert(st.scratch.full.len >= P.scratch_keys_count);
            return .{
                .staging = &st.scratch.full,
                .bucket_counts = &st.bucket_counts,
                .bucket_starts = &st.bucket_starts,
                .frag_lens = &st.frag_lens,
                .write_blks = &st.write_blks,
                .read_end_blks = &st.read_end_blks,
                .swap_bufs = &st.swap_bufs,
                .overflow_buf = &st.overflow_buf,
            };
        }

        inline fn makeLeafScratch(ws: *Workspace) Leaves.LeafScratch {
            const st = &ws.state;
            assert(st.scratch.leaf.items.len >= P.leaf_keys_max);
            const ovf_start: usize = P.placement_slots_max + P.placement_guard_slots;
            return .{
                .items = st.scratch.full[0..ovf_start],
                .overflow = st.scratch.full[ovf_start .. ovf_start + P.placement_overflow_max],
                .leaf_items = &st.scratch.leaf.items,
                .bitmap = &st.placement_bitmap,
                .digit_lo = &st.scratch.leaf.digit_lo,
                .digit_hi = &st.scratch.leaf.digit_hi,
                .offsets_primary = &st.scratch.leaf.offsets_primary,
                .leaf_stack = &st.leaf_stack,
            };
        }
    };
}

// ---------------------------------------------------------------------------
// Zero-allocation static C ABI exports (664.8 KiB unified TLS workspace)
// ---------------------------------------------------------------------------
const SorterU64 = Sorter(u64, CacheGeometry.portable);
const SorterI64 = Sorter(i64, CacheGeometry.portable);
const SorterU32 = Sorter(u32, CacheGeometry.portable);
const SorterF64 = Sorter(f64, CacheGeometry.portable);

comptime {
    assert(@sizeOf(SorterU64.Workspace) <= 896 * 1024);
    assert(@sizeOf(SorterU32.Workspace) <= 896 * 1024);
    assert(@sizeOf(SorterU64.Workspace) == @sizeOf(SorterI64.Workspace));
    assert(@sizeOf(SorterU64.Workspace) == @sizeOf(SorterF64.Workspace));
    assert(@offsetOf(SorterU64.Workspace, "state") == @offsetOf(SorterI64.Workspace, "state"));
    assert(@offsetOf(SorterU64.Workspace, "state") == @offsetOf(SorterF64.Workspace, "state"));
    assert(@offsetOf(SorterU64.State, "canary_mid") == @offsetOf(SorterI64.State, "canary_mid"));
    assert(@offsetOf(SorterU64.State, "canary_mid") == @offsetOf(SorterF64.State, "canary_mid"));
    assert(@offsetOf(SorterU64.Workspace, "canary_tail") == @offsetOf(SorterI64.Workspace, "canary_tail"));
    assert(@offsetOf(SorterU64.Workspace, "canary_tail") == @offsetOf(SorterF64.Workspace, "canary_tail"));
}

const shared_ws_bytes: usize = @max(
    @max(@sizeOf(SorterU64.Workspace), @sizeOf(SorterI64.Workspace)),
    @max(@sizeOf(SorterU32.Workspace), @sizeOf(SorterF64.Workspace)),
);

threadlocal var tls_ws_bytes: [shared_ws_bytes]u8 align(128) = undefined;
threadlocal var tls_ws_layout_tag: u8 = 0;

fn getTlsWorkspace(comptime S: type) *S.Workspace {
    assert(@sizeOf(S.Workspace) <= shared_ws_bytes);
    const raw_ws: *S.Workspace = @ptrCast(@alignCast(&tls_ws_bytes));
    if (tls_ws_layout_tag != S.layout_tag) {
        if (tls_ws_layout_tag == SorterU64.layout_tag) {
            @as(*const SorterU64.Workspace, @ptrCast(@alignCast(&tls_ws_bytes))).assertCanariesIntact();
        } else if (tls_ws_layout_tag == SorterU32.layout_tag) {
            @as(*const SorterU32.Workspace, @ptrCast(@alignCast(&tls_ws_bytes))).assertCanariesIntact();
        }
        raw_ws.initCanaries();
        tls_ws_layout_tag = S.layout_tag;
    }
    assert(tls_ws_layout_tag == S.layout_tag);
    return asm volatile ("" : [ret] "=r" (-> *S.Workspace) : [in] "0" (raw_ws));
}

export fn nfss_tiger_init_thread() callconv(.c) void {
    const ws = getTlsWorkspace(SorterU64);
    ws.assertCanariesIntact();
    assert(tls_ws_layout_tag == SorterU64.layout_tag);
}

export fn nfss_tiger_sort_u64(ptr: ?[*]u64, len: usize) callconv(.c) void {
    if (len < 2) return;
    assert(ptr != null);
    assert(len >= 2);
    @call(.never_inline, SorterU64.sortWithWorkspace, .{ ptr.?[0..len], getTlsWorkspace(SorterU64) });
}

export fn nfss_tiger_sort_i64(ptr: ?[*]i64, len: usize) callconv(.c) void {
    if (len < 2) return;
    assert(ptr != null);
    assert(len >= 2);
    @call(.never_inline, SorterI64.sortWithWorkspace, .{ ptr.?[0..len], getTlsWorkspace(SorterI64) });
}

export fn nfss_tiger_sort_u32(ptr: ?[*]u32, len: usize) callconv(.c) void {
    if (len < 2) return;
    assert(ptr != null);
    assert(len >= 2);
    @call(.never_inline, SorterU32.sortWithWorkspace, .{ ptr.?[0..len], getTlsWorkspace(SorterU32) });
}

export fn nfss_tiger_sort_f64(ptr: ?[*]f64, len: usize) callconv(.c) void {
    if (len < 2) return;
    assert(ptr != null);
    assert(len >= 2);
    @call(.never_inline, SorterF64.sortWithWorkspace, .{ ptr.?[0..len], getTlsWorkspace(SorterF64) });
}

export fn nfss_tiger_workspace_bytes_u64() callconv(.c) usize {
    assert(shared_ws_bytes >= @sizeOf(SorterU64.Workspace));
    assert(shared_ws_bytes >= @sizeOf(SorterU32.Workspace));
    return shared_ws_bytes;
}
