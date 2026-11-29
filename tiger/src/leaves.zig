const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const keys = @import("keys.zig");
const KeyOps = keys.KeyOps;
const Intervals = keys.Intervals;
const SmallSort = @import("networks.zig").SmallSort;
const SimdQSort = @import("simd_qsort.zig").SimdQSort;
const DuplicateOps = @import("duplicates.zig").DuplicateOps;

/// Zero-recursion, zero-allocation L2->L1D leaf finishers parameterized by `DerivedParams` `P`.
/// Combines dense counting, active-bit SP-LSD radix (`arXiv:2509.19021`), sparse bitmap placement,
/// L1D duplicate hash counting (`DuplicateOps`), and bounded histogram splitting.
pub fn LeafFinishers(comptime T: type, comptime P: type) type {
    const Ops = KeyOps(T);
    const Iv = Intervals(T);
    const Small = SmallSort(T);
    const Simd = SimdQSort(T);
    const Dups = DuplicateOps(T);

    comptime {
        assert(std.math.isPowerOfTwo(P.count_bins_max));
        assert(std.math.isPowerOfTwo(P.digit_bins_max));
        assert(P.digit_bins_max >= P.count_bins_max);
        assert(P.leaf_stack_capacity >= 256);
    }

    return struct {
        const Bounds = struct { lo: T, hi: T };
        const PlacementOutcome = enum { sorted, retry_split };
        const PlaceMode = enum { int_shift, int_mulh, float_linear };

        pub const LeafFrame = extern struct {
            lo: T,
            hi: T,
            start: u16,
            len: u16,
            stagnant: u8,
            passes: u8,
        };

        pub const LeafScratch = struct {
            items: []T,
            overflow: []T,
            leaf_items: []T,
            bitmap: *[P.placement_bitmap_words]u64,
            digit_lo: *[P.digit_bins_max]u16,
            digit_hi: *[P.digit_bins_max]u16,
            offsets_primary: *[P.count_bins_max + 1]u16,
            leaf_stack: *[P.leaf_stack_capacity]LeafFrame,
        };

        /// Main zero-recursion L2->L1D leaf finisher backed by `ls.leaf_stack`.
        pub fn finishLeaf(data: []T, low: T, high: T, ls: LeafScratch, allow_placement: bool) void {
            assert(data.len <= ls.leaf_items.len);
            assert(data.len <= std.math.maxInt(u16));
            if (comptime Simd.avx512_enabled) {
                finishLeafAvx512(data, low, high, ls, allow_placement);
                return;
            }
            const stack = ls.leaf_stack;
            var sp: usize = 1;
            stack[0] = .{ .start = 0, .len = @intCast(data.len), .lo = low, .hi = high, .stagnant = 0, .passes = 0 };

            while (sp > 0) {
                sp -= 1;
                const f = stack[sp];
                const f_start: usize = f.start;
                const sl = data[f_start .. f_start + f.len];
                if (sl.len <= 64) {
                    Small.sortSmall(sl);
                    continue;
                }
                if ((f.lo == f.hi and ((comptime !Ops.is_float) or isHomogeneous(sl))) or isHomogeneous(sl)) continue;
                if (trySingletonCount(sl, f.lo, f.hi, ls) or tryDigitLsdLeaf(sl, f.lo, f.hi, ls)) continue;
                const use_place = allow_placement or f.passes > 0;
                const leaf_rep: u32 = if (sl.len >= 256)
                    Dups.probeRepeats(u16, 64, sl, @ptrCast(ls.leaf_items.ptr), ls.digit_lo)
                else
                    0;
                if (leaf_rep >= 6) {
                    if (Dups.trySortLeaf(sl, leaf_rep, @ptrCast(ls.leaf_items.ptr), ls.digit_lo, ls.digit_hi)) continue;
                } else if (use_place) {
                    if (tryPlacementLeaf(sl, f.lo, f.hi, ls) == .sorted) continue;
                    if (leaf_rep >= 3 and Dups.trySortLeaf(sl, 6, @ptrCast(ls.leaf_items.ptr), ls.digit_lo, ls.digit_hi)) continue;
                }
                var cur_lo = f.lo;
                var cur_hi = f.hi;
                if (sl.len >= 256 and allow_placement) {
                    const ex = scanMinMax(sl);
                    if (ex.lo == ex.hi) continue;
                    const shrank = rangeShrank4x(f.lo, f.hi, ex.lo, ex.hi);
                    cur_lo = ex.lo;
                    cur_hi = ex.hi;
                    if (shrank and tryFastLeafFinishers(sl, cur_lo, cur_hi, ls, leaf_rep < 6)) continue;
                }
                if ((comptime !Ops.is_float) and sl.len >= 512 and (!allow_placement or f.passes > 0)) {
                    if (cur_lo < cur_hi) runMultiPassLsdLeaf(sl, cur_lo, cur_hi, ls);
                    continue;
                }
                if (f.stagnant >= 2 or f.passes >= 12) {
                    Simd.sortInPlace(sl);
                    continue;
                }
                splitAndFinishLeaf(f_start, sl, cur_lo, cur_hi, f.stagnant, f.passes, ls, stack, &sp);
            }
            assert(sp == 0);
        }

        pub fn isHomogeneous(data: []const T) bool {
            assert(data.len > 0);
            if (data.len <= 1) return true;
            const ref = data[0];
            if (data[data.len - 1] != ref or data[data.len / 2] != ref) return false;
            for (data[1..]) |x| {
                if (x != ref) return false;
            }
            assert(data[0] == data[data.len - 1]);
            return true;
        }

        fn finishLeafAvx512(data: []T, low: T, high: T, ls: LeafScratch, allow_placement: bool) void {
            assert(data.len <= ls.leaf_items.len);
            assert(ls.items.len >= data.len + Simd.guard_lanes);
            if (data.len <= Simd.base_limit) {
                Small.sortSmall(data);
                return;
            }
            if ((low == high and ((comptime !Ops.is_float) or isHomogeneous(data))) or isHomogeneous(data)) return;
            if (trySingletonCount(data, low, high, ls)) return;
            if (data.len >= 4096 and tryDigitLsdLeaf(data, low, high, ls)) return;
            if (data.len >= 256) {
                const rep = Dups.probeRepeats(u16, 64, data, @ptrCast(ls.leaf_items.ptr), ls.digit_lo);
                if (rep >= 6 and Dups.trySortLeaf(data, rep, @ptrCast(ls.leaf_items.ptr), ls.digit_lo, ls.digit_hi)) return;
            }
            const place_min_len: usize = if (comptime @sizeOf(T) == 4) 32_768 else 16_384;
            if (data.len > place_min_len and allow_placement and tryPlacementLeaf(data, low, high, ls) == .sorted) return;
            Simd.sortWithScratch(data, ls.items);
            assert(!(data[data.len - 1] < data[0]));
        }

        inline fn tryFastLeafFinishers(sl: []T, lo: T, hi: T, ls: LeafScratch, allow_placement: bool) bool {
            assert(sl.len > 64);
            assert(!(hi < lo));
            if (trySingletonCount(sl, lo, hi, ls)) return true;
            if (tryDigitLsdLeaf(sl, lo, hi, ls)) return true;
            if (allow_placement and tryPlacementLeaf(sl, lo, hi, ls) == .sorted) return true;
            assert(sl.len <= ls.leaf_items.len);
            return false;
        }

        // --- 1. Direct Dense Counting Sort ---

        fn trySingletonCount(data: []T, low: T, high: T, ls: LeafScratch) bool {
            assert(data.len >= 2);
            assert(data.len <= std.math.maxInt(u16));
            assert(ls.leaf_items.len >= data.len + 2);
            if (comptime Ops.is_float) return false;
            const span = Ops.distance(high, low);
            if (span >= @min(data.len * 4, @as(usize, P.digit_bins_max))) return false;
            const bins: usize = @intCast(span + 1);
            if (bins > data.len and bins > P.count_bins_max) return false;
            const counts = ls.digit_lo[0..bins];
            @memset(counts, 0);
            countSingleton4xNoAlias(data.ptr, data.len, low, counts.ptr);
            expandSingletonBranchless(ls.leaf_items.ptr, data.len, low, counts);
            @memcpy(data, ls.leaf_items[0..data.len]);
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        fn expandSingletonBranchless(noalias dst: [*]T, n: usize, low: T, counts: []const u16) void {
            assert(n >= 2);
            assert(counts.len >= 1);
            var out: usize = 0;
            for (counts, 0..) |c_u16, b| {
                const c: usize = c_u16;
                const val = Ops.addOffset(low, @intCast(b));
                dst[out] = val;
                dst[out + 1] = val;
                if (c > 2) {
                    @branchHint(.unlikely);
                    @memset(dst[out + 2 .. out + c], val);
                }
                out += c;
            }
            assert(out == n);
        }

        fn countSingleton4xNoAlias(noalias src: [*]const T, n: usize, low: T, noalias counts: [*]u16) void {
            assert(n >= 2);
            const low_u: Ops.Unsigned = @bitCast(low);
            var i: usize = 0;
            while (i + 4 <= n) : (i += 4) {
                inline for (0..4) |k| counts[@intCast(@as(Ops.Unsigned, @bitCast(src[i + k])) -% low_u)] += 1;
            }
            while (i < n) : (i += 1) counts[@intCast(@as(Ops.Unsigned, @bitCast(src[i])) -% low_u)] += 1;
            assert(i == n);
        }

        // --- 2. Unified 2-Pass & Active-Bit Multi-Pass SP-LSD Radix ---

        fn tryDigitLsdLeaf(data: []T, low: T, high: T, ls: LeafScratch) bool {
            assert(data.len >= 2);
            assert(data.len <= ls.leaf_items.len);
            assert(data.len < std.math.maxInt(u16));
            if (comptime Ops.is_float) return false;
            const span = Ops.distance(high, low);
            if (span == 0) return true;
            const max_digit_bits: u32 = comptime @intCast(std.math.log2_int(u32, P.digit_bins_max));
            const width_bits: u32 = Ops.bit_width - @as(u32, @clz(span));
            if (width_bits > 2 * max_digit_bits) return false;

            const lo_bits: Ops.ShiftInt = @intCast(width_bits / 2);
            const lo_bins: usize = @as(usize, 1) << lo_bits;
            const hi_bins: usize = @intCast((span >> lo_bits) + 1);
            if (@max(lo_bins, hi_bins) > data.len * 4) return false;

            const lo_off = ls.digit_lo[0..lo_bins];
            const hi_off = ls.digit_hi[0..hi_bins];
            @memset(lo_off, 0);
            @memset(hi_off, 0);
            const lo_mask: Ops.Unsigned = @intCast(lo_bins - 1);
            const hi_mask: Ops.Unsigned = std.math.maxInt(Ops.Unsigned);
            countDigitHistNoAlias(data.ptr, data.len, low, lo_bits, lo_mask, lo_off.ptr, hi_off.ptr);
            const d0 = Ops.distance(data[0], low);
            if (lo_off[@intCast(d0 & lo_mask)] == data.len) {
                exclusiveScanU16(hi_off);
                scatterDigitNoAlias(data.ptr, ls.leaf_items.ptr, data.len, low, lo_bits, hi_mask, hi_off.ptr);
                @memcpy(data, ls.leaf_items[0..data.len]);
            } else if (hi_off[@intCast(d0 >> lo_bits)] == data.len) {
                exclusiveScanU16(lo_off);
                scatterDigitNoAlias(data.ptr, ls.leaf_items.ptr, data.len, low, 0, lo_mask, lo_off.ptr);
                @memcpy(data, ls.leaf_items[0..data.len]);
            } else {
                exclusiveScanU16(lo_off);
                exclusiveScanU16(hi_off);
                scatterDigitNoAlias(data.ptr, ls.leaf_items.ptr, data.len, low, 0, lo_mask, lo_off.ptr);
                scatterDigitNoAlias(ls.leaf_items.ptr, data.ptr, data.len, low, lo_bits, hi_mask, hi_off.ptr);
            }
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        fn countDigitHistNoAlias(
            noalias data: [*]const T,
            n: usize,
            low: T,
            lo_bits: Ops.ShiftInt,
            lo_mask: Ops.Unsigned,
            noalias lo_off: [*]u16,
            noalias hi_off: [*]u16,
        ) void {
            assert(n >= 2);
            const low_u: Ops.Unsigned = @bitCast(low);
            var i: usize = 0;
            while (i + 4 <= n) : (i += 4) {
                inline for (0..4) |k| {
                    const d = @as(Ops.Unsigned, @bitCast(data[i + k])) -% low_u;
                    lo_off[@intCast(d & lo_mask)] += 1;
                    hi_off[@intCast(d >> lo_bits)] += 1;
                }
            }
            while (i < n) : (i += 1) {
                const d = @as(Ops.Unsigned, @bitCast(data[i])) -% low_u;
                lo_off[@intCast(d & lo_mask)] += 1;
                hi_off[@intCast(d >> lo_bits)] += 1;
            }
            assert(i == n);
        }

        /// Unified 4x-unrolled LSD digit scatter shared by both 2-pass and multi-pass SP-LSD.
        fn scatterDigitNoAlias(
            noalias src: [*]const T,
            noalias dst: [*]T,
            n: usize,
            low: T,
            shift: Ops.ShiftInt,
            mask: Ops.Unsigned,
            noalias offs: [*]u16,
        ) void {
            assert(n >= 2);
            const low_u: Ops.Unsigned = @bitCast(low);
            var i: usize = 0;
            while (i + 4 <= n) : (i += 4) {
                inline for (0..4) |k| {
                    const x = src[i + k];
                    const b: usize = @intCast(((@as(Ops.Unsigned, @bitCast(x)) -% low_u) >> shift) & mask);
                    const p = offs[b];
                    offs[b] = p + 1;
                    dst[p] = x;
                }
            }
            while (i < n) : (i += 1) {
                const x = src[i];
                const b: usize = @intCast(((@as(Ops.Unsigned, @bitCast(x)) -% low_u) >> shift) & mask);
                const p = offs[b];
                offs[b] = p + 1;
                dst[p] = x;
            }
            assert(i == n);
        }

        const LsdPlan = struct { passes: usize, shifts: [6]Ops.ShiftInt, masks: [6]Ops.Unsigned, bins: [6]usize };

        fn scanActiveMask(data: []const T, low: T) Ops.Unsigned {
            comptime assert(!Ops.is_float);
            assert(data.len >= 2);
            const U = Ops.Unsigned;
            const VecLen: comptime_int = if (@sizeOf(U) == 8) 4 else 8;
            const Vec = @Vector(VecLen, U);
            const low_u: U = @bitCast(low);
            const low_v: Vec = @splat(low_u);
            var v_or: Vec = @splat(0);
            var v_and: Vec = @splat(std.math.maxInt(U));
            var i: usize = 0;
            while (i + VecLen <= data.len) : (i += VecLen) {
                const d: Vec = @as(Vec, @bitCast(data[i..][0..VecLen].*)) -% low_v;
                v_or |= d;
                v_and &= d;
            }
            var or_all: U = @reduce(.Or, v_or);
            var and_all: U = @reduce(.And, v_and);
            while (i < data.len) : (i += 1) {
                const d: U = @as(U, @bitCast(data[i])) -% low_u;
                or_all |= d;
                and_all &= d;
            }
            const active = or_all ^ and_all;
            assert((active & ~or_all) == 0);
            return active;
        }

        fn buildActiveLsdPlan(active: Ops.Unsigned) LsdPlan {
            assert(active != 0);
            var plan = LsdPlan{ .passes = 0, .shifts = @splat(0), .masks = @splat(0), .bins = @splat(0) };
            var rem = active;
            while (rem != 0) {
                const tz: u32 = @ctz(rem);
                const rem_span: u32 = (Ops.bit_width - @as(u32, @clz(rem))) - tz;
                const rem_passes: u32 = (rem_span + 10) / 11;
                const w_raw: u32 = @min(@as(u32, 11), (rem_span + rem_passes - 1) / rem_passes);
                const full_mask: Ops.Unsigned = (@as(Ops.Unsigned, 1) << @intCast(w_raw)) - 1;
                const band_bits: Ops.Unsigned = (rem >> @intCast(tz)) & full_mask;
                assert(band_bits != 0);
                const eff_w: u32 = Ops.bit_width - @as(u32, @clz(band_bits));
                const eff_bins: usize = @as(usize, 1) << @intCast(eff_w);
                plan.shifts[plan.passes] = @intCast(tz);
                plan.bins[plan.passes] = eff_bins;
                plan.masks[plan.passes] = @intCast(eff_bins - 1);
                plan.passes += 1;
                rem &= ~(full_mask << @intCast(tz));
            }
            assert(plan.passes >= 1);
            assert(plan.passes <= 6);
            return plan;
        }

        fn runMultiPassLsdLeaf(data: []T, low: T, high: T, ls: LeafScratch) void {
            comptime assert(!Ops.is_float);
            assert(data.len >= 64);
            assert(data.len <= ls.leaf_items.len);
            assert(data.len < std.math.maxInt(u16));
            if (low == high) return;
            const active = scanActiveMask(data, low);
            if (active == 0) return;
            const plan = buildActiveLsdPlan(active);
            const hists = ls.digit_lo[0 .. plan.passes * 2048];
            @memset(hists, 0);
            switch (plan.passes) {
                1 => countMultiLsdNoAlias(1, data.ptr, data.len, low, &plan.shifts, &plan.masks, hists.ptr),
                2 => countMultiLsdNoAlias(2, data.ptr, data.len, low, &plan.shifts, &plan.masks, hists.ptr),
                3 => countMultiLsdNoAlias(3, data.ptr, data.len, low, &plan.shifts, &plan.masks, hists.ptr),
                4 => countMultiLsdNoAlias(4, data.ptr, data.len, low, &plan.shifts, &plan.masks, hists.ptr),
                5 => countMultiLsdNoAlias(5, data.ptr, data.len, low, &plan.shifts, &plan.masks, hists.ptr),
                else => countMultiLsdNoAlias(6, data.ptr, data.len, low, &plan.shifts, &plan.masks, hists.ptr),
            }
            var src_ptr: [*]T = data.ptr;
            var dst_ptr: [*]T = ls.leaf_items.ptr;
            for (0..plan.passes) |p| {
                const h = hists[p * 2048 .. p * 2048 + plan.bins[p]];
                exclusiveScanU16(h);
                scatterDigitNoAlias(src_ptr, dst_ptr, data.len, low, plan.shifts[p], plan.masks[p], h.ptr);
                const tmp = src_ptr;
                src_ptr = dst_ptr;
                dst_ptr = tmp;
            }
            if ((plan.passes & 1) == 1) @memcpy(data, ls.leaf_items[0..data.len]);
            assert(!(data[data.len - 1] < data[0]));
        }

        fn countMultiLsdNoAlias(
            comptime passes: usize,
            noalias data: [*]const T,
            n: usize,
            low: T,
            shifts: *const [6]Ops.ShiftInt,
            masks: *const [6]Ops.Unsigned,
            noalias hists: [*]u16,
        ) void {
            comptime assert(passes >= 1);
            comptime assert(passes <= 6);
            assert(n >= 64);
            const low_u: Ops.Unsigned = @bitCast(low);
            var sh: [passes]Ops.ShiftInt = undefined;
            var mk: [passes]Ops.Unsigned = undefined;
            inline for (0..passes) |p| {
                sh[p] = shifts[p];
                mk[p] = masks[p];
            }
            for (0..n) |i| {
                const d: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(data[i])) -% low_u;
                inline for (0..passes) |p| hists[p * 2048 + @as(usize, @intCast((d >> sh[p]) & mk[p]))] += 1;
            }
            assert(n >= 64);
        }

        // --- 3. Single-Pass Open-Addressed Sparse Bitmap Placement ---

        const IntMap = struct {
            low_u: Ops.Unsigned,
            shift: Ops.ShiftInt,
            recip: Ops.Unsigned,
            use_mulh: bool,

            inline fn map(self: IntMap, comptime use_mulh: bool, x: T) usize {
                const d: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(x)) -% self.low_u;
                return if (comptime use_mulh) Ops.mulHigh(d, self.recip) else @intCast(d >> self.shift);
            }
        };

        fn tryPlacementLeaf(data: []T, low: T, high: T, ls: LeafScratch) PlacementOutcome {
            assert(data.len >= 64);
            const needed_slots: usize = @min(@as(usize, P.placement_slots_max), std.math.ceilPowerOfTwoAssert(usize, data.len * 4));
            if (data.len * 2 > needed_slots) return .retry_split;
            const slot_count: u32 = @intCast(needed_slots);
            const word_count: usize = needed_slots / 64 + 1;
            assert(ls.items.len >= needed_slots + 64);
            assert(word_count <= P.placement_bitmap_words);
            const bitmap = ls.bitmap[0..word_count];
            const max_spill = @min(ls.overflow.len, data.len / 32);

            const spill_count: usize = if (comptime Ops.is_float) blk: {
                const iv = Iv.init(low, high, slot_count);
                if (!iv.use_linear_float) return .retry_split;
                @memset(bitmap, 0);
                break :blk scatterPlacementNoAlias(.float_linear, data.ptr, data.len, iv, ls.items.ptr, bitmap.ptr, ls.overflow.ptr, max_spill) orelse return .retry_split;
            } else blk: {
                if (Ops.distance(high, low) < slot_count) return .retry_split;
                const im = initIntMap(low, high, slot_count, data.len);
                @memset(bitmap, 0);
                break :blk (if (im.use_mulh)
                    scatterPlacementNoAlias(.int_mulh, data.ptr, data.len, im, ls.items.ptr, bitmap.ptr, ls.overflow.ptr, max_spill)
                else
                    scatterPlacementNoAlias(.int_shift, data.ptr, data.len, im, ls.items.ptr, bitmap.ptr, ls.overflow.ptr, max_spill)) orelse return .retry_split;
            };

            const placed = data.len - spill_count;
            assert(placed >= 3);
            assert(bitmapPopcount(bitmap) == placed);
            if ((comptime Ops.is_float) or ((comptime builtin.cpu.arch == .x86_64) and placed * 4 <= slot_count)) {
                drainPlacementCarryNoAlias(data.ptr, placed, ls.items.ptr, bitmap.ptr, word_count);
            } else {
                drainPlacementWin3NoAlias(data.ptr, placed, ls.items.ptr, bitmap.ptr, word_count);
            }
            if (spill_count > 0) mergeOverflowRight(data, placed, ls.overflow[0..spill_count]);
            assert(!(data[data.len - 1] < data[0]));
            return .sorted;
        }

        fn initIntMap(low: T, high: T, slot_count: u32, n: usize) IntMap {
            assert(low < high);
            assert(slot_count >= 64);
            assert((slot_count & 63) == 0);
            const span = Ops.distance(high, low);
            assert(span >= slot_count);
            if (std.math.isPowerOfTwo(slot_count)) {
                const span_bits: u32 = Ops.bit_width - @as(u32, @clz(span));
                const slot_bits: u32 = @intCast(std.math.log2_int(u32, slot_count));
                const shift: Ops.ShiftInt = @intCast(span_bits - slot_bits);
                const shift_bins = span >> shift;
                if (shift_bins >= (slot_count * 5) / 8 and n * 3 <= shift_bins) {
                    return .{ .low_u = @bitCast(low), .shift = shift, .recip = 0, .use_mulh = false };
                }
            }
            return .{ .low_u = @bitCast(low), .shift = 0, .recip = Ops.computeRecip(slot_count, span), .use_mulh = true };
        }

        inline fn mapPlaceBin(comptime mode: PlaceMode, mapper: anytype, x: T) usize {
            return switch (mode) {
                .int_shift => mapper.map(false, x),
                .int_mulh => mapper.map(true, x),
                .float_linear => mapper.classify(x),
            };
        }

        fn scatterPlacementNoAlias(
            comptime mode: PlaceMode,
            noalias data: [*]const T,
            n: usize,
            mapper: anytype,
            noalias slots: [*]T,
            noalias bitmap: [*]u64,
            noalias overflow: [*]T,
            max_spill: usize,
        ) ?usize {
            assert(n >= 4);
            var spilled: usize = 0;
            if (comptime builtin.cpu.arch == .x86_64) {
                for (0..n) |i| {
                    const x = data[i];
                    if (!placeOneSpill(x, mapPlaceBin(mode, mapper, x), slots, bitmap, overflow, &spilled, max_spill)) return null;
                }
            } else {
                const q: usize = n / 4;
                for (0..q) |i| {
                    const x0 = data[i];
                    const x1 = data[i + q];
                    const x2 = data[i + 2 * q];
                    const x3 = data[i + 3 * q];
                    const b0 = mapPlaceBin(mode, mapper, x0);
                    const b1 = mapPlaceBin(mode, mapper, x1);
                    const b2 = mapPlaceBin(mode, mapper, x2);
                    const b3 = mapPlaceBin(mode, mapper, x3);
                    if (!placeOneSpill(x0, b0, slots, bitmap, overflow, &spilled, max_spill)) return null;
                    if (!placeOneSpill(x1, b1, slots, bitmap, overflow, &spilled, max_spill)) return null;
                    if (!placeOneSpill(x2, b2, slots, bitmap, overflow, &spilled, max_spill)) return null;
                    if (!placeOneSpill(x3, b3, slots, bitmap, overflow, &spilled, max_spill)) return null;
                }
                for (q * 4..n) |i| {
                    const x = data[i];
                    if (!placeOneSpill(x, mapPlaceBin(mode, mapper, x), slots, bitmap, overflow, &spilled, max_spill)) return null;
                }
            }
            assert(spilled <= max_spill);
            return spilled;
        }

        inline fn placeOneSpill(
            x: T,
            bin: usize,
            noalias slots: [*]T,
            noalias bitmap: [*]u64,
            noalias overflow: [*]T,
            spilled: *usize,
            max_spill: usize,
        ) bool {
            var w = bin >> 6;
            var free_mask = ~bitmap[w] & (~@as(u64, 0) << @as(u6, @intCast(bin & 63)));
            if (free_mask == 0) {
                @branchHint(.unlikely);
                w += 1;
                free_mask = ~bitmap[w];
                if (free_mask == 0) {
                    if (spilled.* >= max_spill) return false;
                    overflow[spilled.*] = x;
                    spilled.* += 1;
                    return true;
                }
            }
            const bit = @ctz(free_mask);
            bitmap[w] |= @as(u64, 1) << @as(u6, @intCast(bit));
            slots[(w << 6) + bit] = x;
            return true;
        }

        fn bitmapPopcount(bitmap: []const u64) usize {
            assert(bitmap.len >= 2);
            var total: usize = 0;
            for (bitmap) |w| total += @popCount(w);
            assert(total <= bitmap.len * 64);
            return total;
        }

        fn mergeOverflowRight(data: []T, placed: usize, overflow: []T) void {
            assert(overflow.len > 0);
            assert(placed + overflow.len == data.len);
            Simd.sortInPlace(overflow);
            var a: usize = placed;
            var b: usize = overflow.len;
            var dst: usize = data.len;
            while (a > 0 and b > 0) {
                dst -= 1;
                const take_a = overflow[b - 1] < data[a - 1];
                data[dst] = if (take_a) data[a - 1] else overflow[b - 1];
                a -= @intFromBool(take_a);
                b -= @intFromBool(!take_a);
            }
            if (b > 0) @memcpy(data[0..b], overflow[0..b]);
            assert(!(data[data.len - 1] < data[0]));
        }

        fn drainPlacementCarryNoAlias(
            noalias data: [*]T,
            placed: usize,
            noalias slots: [*]const T,
            noalias bitmap: [*]const u64,
            word_count: usize,
        ) void {
            assert(placed >= 3);
            assert(word_count > 0);
            var w: usize = 0;
            var bits: u64 = 0;
            while (bits == 0) {
                assert(w < word_count);
                bits = bitmap[w];
                w += 1;
            }
            const first = slots[((w - 1) << 6) + @ctz(bits)];
            bits &= bits - 1;
            while (bits == 0) {
                assert(w < word_count);
                bits = bitmap[w];
                w += 1;
            }
            const second = slots[((w - 1) << 6) + @ctz(bits)];
            bits &= bits - 1;
            data[0] = if (second < first) second else first;
            var carry = if (second < first) first else second;
            var out: usize = 1;
            var cur_base: usize = (w - 1) << 6;
            while (true) {
                while (bits != 0) : (bits &= bits - 1) {
                    const x = slots[cur_base + @ctz(bits)];
                    const below = x < carry;
                    const emit = if (below) x else carry;
                    carry = if (below) carry else x;
                    if (emit < data[out - 1]) {
                        @branchHint(.unlikely);
                        insertDeep(data, out, emit);
                    } else {
                        data[out] = emit;
                    }
                    out += 1;
                }
                if (w >= word_count) break;
                bits = bitmap[w];
                cur_base = w << 6;
                w += 1;
            }
            data[out] = carry;
            assert(out + 1 == placed);
        }

        fn drainPlacementWin3NoAlias(
            noalias data: [*]T,
            placed: usize,
            noalias slots: [*]const T,
            noalias bitmap: [*]const u64,
            word_count: usize,
        ) void {
            assert(placed >= 3);
            assert(word_count > 0);
            var p3: T = undefined;
            var p2: T = undefined;
            var p1: T = undefined;
            var w: usize = 0;
            var bits: u64 = 0;
            for (0..3) |seen| {
                while (bits == 0) {
                    assert(w < word_count);
                    bits = bitmap[w];
                    w += 1;
                }
                const x = slots[((w - 1) << 6) + @ctz(bits)];
                bits &= bits - 1;
                if (seen == 0) {
                    p1 = x;
                } else if (seen == 1) {
                    p2 = if (p1 < x) p1 else x;
                    p1 = if (p1 < x) x else p1;
                } else {
                    const l1 = if (p1 < x) p1 else x;
                    const h1 = if (p1 < x) x else p1;
                    p3 = if (p2 < l1) p2 else l1;
                    p2 = if (p2 < l1) l1 else p2;
                    p1 = h1;
                }
            }
            var out: usize = 0;
            var cur_base: usize = (w - 1) << 6;
            while (true) {
                while (bits != 0) : (bits &= bits - 1) {
                    const x = slots[cur_base + @ctz(bits)];
                    const lo1 = if (p1 < x) p1 else x;
                    const hi1 = if (p1 < x) x else p1;
                    const lo2 = if (p2 < lo1) p2 else lo1;
                    const hi2 = if (p2 < lo1) lo1 else p2;
                    if (!(lo2 < p3)) {
                        @branchHint(.likely);
                        data[out] = p3;
                        p3 = lo2;
                    } else {
                        @branchHint(.unlikely);
                        insertDeep(data, out, lo2);
                    }
                    out += 1;
                    p2 = hi2;
                    p1 = hi1;
                }
                if (w >= word_count) break;
                bits = bitmap[w];
                cur_base = w << 6;
                w += 1;
            }
            data[out] = p3;
            data[out + 1] = p2;
            data[out + 2] = p1;
            assert(out + 3 == placed);
        }

        fn insertDeep(data: [*]T, out: usize, value: T) void {
            var pos = out;
            while (pos > 0 and value < data[pos - 1]) : (pos -= 1) data[pos] = data[pos - 1];
            data[pos] = value;
            assert(pos <= out and (pos == 0 or !(value < data[pos - 1])));
        }

        // --- 4. L1D Histogram Split & Carry-Copy Finish ---

        inline fn rangeShrank4x(old_lo: T, old_hi: T, new_lo: T, new_hi: T) bool {
            assert(!(old_hi < old_lo));
            assert(!(new_hi < new_lo));
            if (comptime Ops.is_float) {
                const old_sp = @as(f64, @floatCast(old_hi)) - @as(f64, @floatCast(old_lo));
                const new_sp = @as(f64, @floatCast(new_hi)) - @as(f64, @floatCast(new_lo));
                return std.math.isFinite(old_sp) and new_sp > 0.0 and new_sp * 4.0 < old_sp;
            }
            const old_sp = Ops.distance(old_hi, old_lo);
            const new_sp = Ops.distance(new_hi, new_lo);
            assert(new_sp <= old_sp);
            return new_sp < (old_sp >> 2);
        }

        fn splitAndFinishLeaf(
            base: usize,
            sl: []T,
            lo: T,
            hi: T,
            stagnant: u8,
            passes: u8,
            ls: LeafScratch,
            stack: *[P.leaf_stack_capacity]LeafFrame,
            sp: *usize,
        ) void {
            assert(sl.len > 64);
            assert(sl.len <= ls.leaf_items.len);
            assert(sl.len < std.math.maxInt(u16));
            const raw_bins: u32 = @intCast(@min(@max(sl.len / 4, 16), @as(usize, P.count_bins_max)));
            const iv = Iv.init(lo, hi, std.math.floorPowerOfTwo(u32, raw_bins));
            const bins: usize = iv.bins_count;
            const c = ls.digit_lo[0..bins];
            const o = ls.offsets_primary[0 .. bins + 1];
            @memset(c, 0);
            if ((comptime !Ops.is_float) and iv.use_mulh) {
                count4xNoAlias(true, sl.ptr, sl.len, iv, c.ptr);
            } else {
                count4xNoAlias(false, sl.ptr, sl.len, iv, c.ptr);
            }
            const meta = prefixSumAndTrackLarge(c, o, ls.digit_hi[0..bins]);
            const tmp = ls.leaf_items[0..sl.len];
            @memcpy(c, o[0..bins]);
            if ((comptime !Ops.is_float) and iv.use_mulh) {
                scatter4xNoAlias(true, sl.ptr, tmp.ptr, sl.len, iv, c.ptr);
            } else {
                scatter4xNoAlias(false, sl.ptr, tmp.ptr, sl.len, iv, c.ptr);
            }
            if (meta.crowded_keys * 4 <= sl.len) {
                for (ls.digit_hi[0..meta.large_count]) |b| {
                    const sub = tmp[o[b]..o[b + 1]];
                    if (sub.len <= 64) {
                        Small.sortSmall(sub);
                    } else if (!isHomogeneous(sub)) {
                        Simd.sortInPlace(sub);
                    }
                }
                carryCopyBack(tmp, sl);
                return;
            }
            @memcpy(sl, tmp);
            dispatchLeafBins(base, sl, iv, o[0 .. bins + 1], stagnant, passes, stack, sp);
            assert(sp.* <= stack.len);
        }

        fn count4xNoAlias(comptime use_mulh: bool, noalias data: [*]const T, n: usize, iv: Iv, noalias counts: [*]u16) void {
            assert(n > 0);
            var i: usize = 0;
            while (i + 4 <= n) : (i += 4) {
                inline for (0..4) |k| {
                    const b = if (comptime Ops.is_float) iv.classify(data[i + k]) else iv.classifyInt(use_mulh, data[i + k]);
                    counts[b] += 1;
                }
            }
            while (i < n) : (i += 1) {
                const b = if (comptime Ops.is_float) iv.classify(data[i]) else iv.classifyInt(use_mulh, data[i]);
                counts[b] += 1;
            }
            assert(i == n);
        }

        fn scatter4xNoAlias(comptime use_mulh: bool, noalias data: [*]const T, noalias dst: [*]T, n: usize, iv: Iv, noalias w: [*]u16) void {
            assert(n > 0);
            var i: usize = 0;
            while (i + 4 <= n) : (i += 4) {
                inline for (0..4) |k| {
                    const x = data[i + k];
                    const b = if (comptime Ops.is_float) iv.classify(x) else iv.classifyInt(use_mulh, x);
                    const p = w[b];
                    w[b] = p + 1;
                    dst[p] = x;
                }
            }
            while (i < n) : (i += 1) {
                const x = data[i];
                const b = if (comptime Ops.is_float) iv.classify(x) else iv.classifyInt(use_mulh, x);
                const p = w[b];
                w[b] = p + 1;
                dst[p] = x;
            }
            assert(i == n);
        }

        fn prefixSumAndTrackLarge(counts: []const u16, offs: []u16, large_bins: []u16) struct { large_count: usize, crowded_keys: usize } {
            assert(offs.len == counts.len + 1);
            assert(large_bins.len == counts.len);
            var sum: u16 = 0;
            var large_n: usize = 0;
            var crowded_k: usize = 0;
            for (counts, 0..) |cnt, i| {
                offs[i] = sum;
                sum += cnt;
                if (cnt >= 3) {
                    large_bins[large_n] = @intCast(i);
                    large_n += 1;
                    if (cnt > 64) crowded_k += cnt;
                }
            }
            offs[counts.len] = sum;
            assert(large_n <= counts.len);
            return .{ .large_count = large_n, .crowded_keys = crowded_k };
        }

        fn carryCopyBack(src: []const T, dst: []T) void {
            assert(src.len == dst.len);
            assert(src.len >= 2);
            var carry = src[0];
            for (1..src.len) |i| {
                const next = src[i];
                const ordered = !(next < carry);
                dst[i - 1] = if (ordered) carry else next;
                carry = if (ordered) next else carry;
            }
            dst[src.len - 1] = carry;
            assert(!(dst[dst.len - 1] < dst[0]));
        }

        fn dispatchLeafBins(
            base: usize,
            sl: []T,
            iv: Iv,
            o: []const u16,
            stagnant: u8,
            passes: u8,
            stack: *[P.leaf_stack_capacity]LeafFrame,
            sp: *usize,
        ) void {
            assert(o.len >= 2);
            const stall_limit = sl.len - sl.len / 20;
            for (0..o.len - 1) |b| {
                const s: usize = o[b];
                const e: usize = o[b + 1];
                const len = e - s;
                if (len <= 1) continue;
                if (len <= 64) {
                    Small.sortSmall(sl[s..e]);
                } else if (len > stall_limit or sp.* >= stack.len) {
                    const ex = scanMinMax(sl[s..e]);
                    if (ex.lo == ex.hi) continue;
                    if (stagnant >= 1 or sp.* >= stack.len) {
                        Simd.sortInPlace(sl[s..e]);
                    } else {
                        stack[sp.*] = .{ .start = @intCast(base + s), .len = @intCast(len), .lo = ex.lo, .hi = ex.hi, .stagnant = stagnant + 1, .passes = passes + 1 };
                        sp.* += 1;
                    }
                } else {
                    const cb = iv.childBounds(@intCast(b));
                    const ex: Bounds = if ((comptime Ops.is_float) and !(cb.lo < cb.hi)) scanMinMax(sl[s..e]) else .{ .lo = cb.lo, .hi = cb.hi };
                    stack[sp.*] = .{ .start = @intCast(base + s), .len = @intCast(len), .lo = ex.lo, .hi = ex.hi, .stagnant = 0, .passes = passes + 1 };
                    sp.* += 1;
                }
            }
            assert(sp.* <= stack.len);
        }

        fn scanMinMax(data: []const T) Bounds {
            assert(data.len > 0);
            var lo = data[0];
            var hi = data[0];
            for (data[1..]) |x| {
                if (x < lo) lo = x;
                if (hi < x) hi = x;
            }
            assert(!(hi < lo));
            return .{ .lo = lo, .hi = hi };
        }

        fn exclusiveScanU16(buf: []u16) void {
            assert(buf.len > 0);
            var sum: u16 = 0;
            for (buf) |*v| {
                const c = v.*;
                v.* = sum;
                sum += c;
            }
            assert(sum >= buf[buf.len - 1]);
        }
    };
}
