const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const keys = @import("keys.zig");
const KeyOps = keys.KeyOps;
const Intervals = keys.Intervals;
const SmallSort = @import("networks.zig").SmallSort;
const SimdQSort = @import("simd_qsort.zig").SimdQSort;

/// L2->L1D zero-stack-array, compact sub-512 KiB leaf finishers (zero-alloc, zero-recursion, <= 70 lines).
/// 1. Direct counting sort for dense narrow integer ranges (u16 counts in L1D).
/// 2. Two-pass 4x-unrolled LSD digit scatter ping-pong up to 30-bit spans (u16 histograms = 128 KiB).
/// 3. Single-pass `noalias` open-addressed sparse placement with `overflow[n/32]` spill buffer
///    and 3-register branchless integer drain (for floats too, via sortable unsigned slots!).
/// 4. L1D-aware histogram scatter + exact-extrema rescan for crowded/skewed leaves + carry-copy sweep.
pub fn LeafFinishers(
    comptime T: type,
    comptime count_bins_max: u32,
    comptime digit_bins_max: u32,
    comptime placement_slots_max: u32,
    comptime placement_bitmap_words: u32,
    comptime leaf_stack_capacity: u32,
) type {
    const Ops = KeyOps(T);
    const Iv = Intervals(T);
    const Small = SmallSort(T);
    const Simd = SimdQSort(T);

    comptime {
        assert(std.math.isPowerOfTwo(count_bins_max));
        assert(std.math.isPowerOfTwo(digit_bins_max));
        assert(digit_bins_max >= count_bins_max);
        assert((placement_slots_max & 63) == 0 and placement_slots_max >= 65_536);
        assert(placement_bitmap_words >= (placement_slots_max / 64) + 2);
        assert(leaf_stack_capacity >= 256);
    }

    return struct {
        const Bounds = struct { lo: T, hi: T };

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
            bitmap: *[placement_bitmap_words]u64,
            digit_lo: *[digit_bins_max]u16,
            digit_hi: *[digit_bins_max]u16,
            offsets_primary: *[count_bins_max + 1]u16,
            leaf_stack: *[leaf_stack_capacity]LeafFrame,
        };

        /// Emits sorted keys via branchless 0/1/2-count expansion when `span < min(4*n, digit_bins_max)`.
        pub fn trySingletonCount(data: []T, low: T, high: T, ls: LeafScratch) bool {
            assert(data.len >= 2 and data.len <= std.math.maxInt(u16) and ls.leaf_items.len >= data.len + 2);
            if (comptime Ops.is_float) return false;
            const span = Ops.distance(high, low);
            const max_span = @min(data.len * 4, @as(usize, digit_bins_max));
            if (span >= max_span) return false;
            const bins: usize = @intCast(span + 1);
            if (bins > data.len and bins > count_bins_max) return false;

            const counts = ls.digit_lo[0..bins];
            @memset(counts, 0);
            countSingleton4xNoAlias(data.ptr, data.len, low, counts.ptr);
            expandSingletonBranchless(ls.leaf_items.ptr, data.len, low, counts);
            @memcpy(data, ls.leaf_items[0..data.len]);
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        fn expandSingletonBranchless(noalias dst: [*]T, n: usize, low: T, counts: []const u16) void {
            assert(n >= 2 and counts.len >= 1);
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
                inline for (0..4) |k| {
                    counts[@intCast(@as(Ops.Unsigned, @bitCast(src[i + k])) -% low_u)] += 1;
                }
            }
            while (i < n) : (i += 1) {
                counts[@intCast(@as(Ops.Unsigned, @bitCast(src[i])) -% low_u)] += 1;
            }
            assert(i == n);
        }

        /// Two-pass stable LSD digit scatter ping-pong (`data -> leaf_items -> data`) up to 30-bit spans.
        pub fn tryDigitLsdLeaf(data: []T, low: T, high: T, ls: LeafScratch) bool {
            assert(data.len >= 2 and data.len <= ls.leaf_items.len and data.len < std.math.maxInt(u16));
            if (comptime Ops.is_float) return false;
            const span = Ops.distance(high, low);
            if (span == 0) return true;
            const max_digit_bits: u32 = @intCast(std.math.log2_int(u32, digit_bins_max));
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
            const lo_mask: Ops.Unsigned = @as(Ops.Unsigned, @intCast(lo_bins - 1));
            countDigitHistNoAlias(data.ptr, data.len, low, lo_bits, lo_mask, lo_off.ptr, hi_off.ptr);
            const d0 = Ops.distance(data[0], low);
            if (lo_off[@intCast(d0 & lo_mask)] == data.len) {
                exclusiveScanU16(hi_off);
                scatterSingleDigitNoAlias(true, data.ptr, ls.leaf_items.ptr, data.len, low, lo_bits, lo_mask, hi_off.ptr);
                @memcpy(data, ls.leaf_items[0..data.len]);
            } else if (hi_off[@intCast(d0 >> lo_bits)] == data.len) {
                exclusiveScanU16(lo_off);
                scatterSingleDigitNoAlias(false, data.ptr, ls.leaf_items.ptr, data.len, low, lo_bits, lo_mask, lo_off.ptr);
                @memcpy(data, ls.leaf_items[0..data.len]);
            } else {
                exclusiveScanU16(lo_off);
                exclusiveScanU16(hi_off);
                scatterDigitPassesNoAlias(data.ptr, ls.leaf_items.ptr, data.len, low, lo_bits, lo_mask, lo_off.ptr, hi_off.ptr);
            }
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        fn scatterSingleDigitNoAlias(
            comptime use_hi: bool,
            noalias src: [*]const T,
            noalias dst: [*]T,
            n: usize,
            low: T,
            lo_bits: Ops.ShiftInt,
            lo_mask: Ops.Unsigned,
            noalias offs: [*]u16,
        ) void {
            assert(n >= 2);
            var i: usize = 0;
            while (i + 4 <= n) : (i += 4) {
                inline for (0..4) |k| {
                    const x = src[i + k];
                    const d = Ops.distance(x, low);
                    const b: usize = @intCast(if (comptime use_hi) d >> lo_bits else d & lo_mask);
                    const p = offs[b];
                    offs[b] = p + 1;
                    dst[p] = x;
                }
            }
            while (i < n) : (i += 1) {
                const x = src[i];
                const d = Ops.distance(x, low);
                const b: usize = @intCast(if (comptime use_hi) d >> lo_bits else d & lo_mask);
                const p = offs[b];
                offs[b] = p + 1;
                dst[p] = x;
            }
            assert(i == n);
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
            var i: usize = 0;
            while (i + 4 <= n) : (i += 4) {
                inline for (0..4) |k| {
                    const d = Ops.distance(data[i + k], low);
                    lo_off[@intCast(d & lo_mask)] += 1;
                    hi_off[@intCast(d >> lo_bits)] += 1;
                }
            }
            while (i < n) : (i += 1) {
                const d = Ops.distance(data[i], low);
                lo_off[@intCast(d & lo_mask)] += 1;
                hi_off[@intCast(d >> lo_bits)] += 1;
            }
            assert(i == n);
        }

        fn scatterDigitPassesNoAlias(
            noalias data: [*]T,
            noalias scratch: [*]T,
            n: usize,
            low: T,
            lo_bits: Ops.ShiftInt,
            lo_mask: Ops.Unsigned,
            noalias lo_off: [*]u16,
            noalias hi_off: [*]u16,
        ) void {
            assert(n >= 2);
            var i: usize = 0;
            while (i + 4 <= n) : (i += 4) {
                inline for (0..4) |k| {
                    const x = data[i + k];
                    const b: usize = @intCast(Ops.distance(x, low) & lo_mask);
                    const p = lo_off[b];
                    lo_off[b] = p + 1;
                    scratch[p] = x;
                }
            }
            while (i < n) : (i += 1) {
                const x = data[i];
                const b: usize = @intCast(Ops.distance(x, low) & lo_mask);
                const p = lo_off[b];
                lo_off[b] = p + 1;
                scratch[p] = x;
            }
            i = 0;
            while (i + 4 <= n) : (i += 4) {
                inline for (0..4) |k| {
                    const x = scratch[i + k];
                    const b: usize = @intCast(Ops.distance(x, low) >> lo_bits);
                    const p = hi_off[b];
                    hi_off[b] = p + 1;
                    data[p] = x;
                }
            }
            while (i < n) : (i += 1) {
                const x = scratch[i];
                const b: usize = @intCast(Ops.distance(x, low) >> lo_bits);
                const p = hi_off[b];
                hi_off[b] = p + 1;
                data[p] = x;
            }
            assert(i == n);
        }

        /// Portable SIMD active-bit mask scan (`OR ^ AND` over `d = x - low`, `arXiv:2509.19021`):
        /// combines borrow-free prefix subtraction (`hi - lo`) with exact dead-bit-plane detection!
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
                const raw: [VecLen]T = data[i..][0..VecLen].*;
                const d: Vec = @as(Vec, @bitCast(raw)) -% low_v;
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

        const LsdPlan = struct {
            passes: usize,
            shifts: [6]Ops.ShiftInt,
            masks: [6]Ops.Unsigned,
            bins: [6]usize,
        };

        /// Packs only non-zero bit bands of `active` into `<= 6` L1D-resident passes (`<= 11` bits each),
        /// skipping trailing zeros and interior zero-entropy gaps BEFORE histogram clearing/counting!
        fn buildActiveLsdPlan(active: Ops.Unsigned) LsdPlan {
            assert(active != 0);
            var plan = LsdPlan{
                .passes = 0,
                .shifts = @splat(0),
                .masks = @splat(0),
                .bins = @splat(0),
            };
            var rem = active;
            while (rem != 0) {
                const tz: u32 = @ctz(rem);
                const top: u32 = Ops.bit_width - @as(u32, @clz(rem));
                const rem_span: u32 = top - tz;
                const rem_passes: u32 = (rem_span + 10) / 11;
                const w_raw: u32 = @min(@as(u32, 11), (rem_span + rem_passes - 1) / rem_passes);
                const full_mask: Ops.Unsigned = (@as(Ops.Unsigned, 1) << @intCast(w_raw)) - 1;
                const band_bits: Ops.Unsigned = (rem >> @intCast(tz)) & full_mask;
                assert(band_bits != 0);
                const eff_w: u32 = Ops.bit_width - @as(u32, @clz(band_bits));
                const eff_bins: usize = @as(usize, 1) << @intCast(eff_w);
                plan.shifts[plan.passes] = @intCast(tz);
                plan.bins[plan.passes] = eff_bins;
                plan.masks[plan.passes] = @as(Ops.Unsigned, @intCast(eff_bins - 1));
                plan.passes += 1;
                rem &= ~(full_mask << @intCast(tz));
            }
            assert(plan.passes >= 1 and plan.passes <= 6);
            return plan;
        }

        /// Skew-immune fused multi-pass L1D-histogram SP-LSD radix finisher (`arXiv:2509.19021`):
        /// scans `OR ^ AND` active bits first so dead gaps and trailing zeros never pay histogram passes!
        pub fn runMultiPassLsdLeaf(data: []T, low: T, high: T, ls: LeafScratch) void {
            comptime assert(!Ops.is_float);
            assert(data.len >= 64 and data.len <= ls.leaf_items.len and data.len < std.math.maxInt(u16));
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
            var active_passes: usize = 0;
            for (0..plan.passes) |p| {
                const h = hists[p * 2048 .. p * 2048 + plan.bins[p]];
                exclusiveScanU16(h);
                scatterLsdPassNoAlias(src_ptr, dst_ptr, data.len, low, plan.shifts[p], plan.masks[p], h.ptr);
                const tmp = src_ptr;
                src_ptr = dst_ptr;
                dst_ptr = tmp;
                active_passes += 1;
            }
            if ((active_passes & 1) == 1) @memcpy(data, ls.leaf_items[0..data.len]);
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
            comptime assert(passes >= 1 and passes <= 6);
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
                inline for (0..passes) |p| {
                    hists[p * 2048 + @as(usize, @intCast((d >> sh[p]) & mk[p]))] += 1;
                }
            }
            assert(n >= 64);
        }

        fn scatterLsdPassNoAlias(
            noalias src: [*]const T,
            noalias dst: [*]T,
            n: usize,
            low: T,
            shift: Ops.ShiftInt,
            mask: Ops.Unsigned,
            noalias offs: [*]u16,
        ) void {
            assert(n >= 64);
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

        const PlacementOutcome = enum { sorted, retry_split };

        /// Single-pass L2-hot sparse placement with `overflow[n/32]` spill buffer and `noalias` drain.
        /// Targets ~4x slots for small leaves (bell-curve friendly) and up to `placement_slots_max`
        /// (86,016 u64s = 672 KiB, non-pow2 `mulh`) so 100M / 2048 = 48,828 keys finish in ONE leaf pass!
        pub fn tryPlacementLeaf(data: []T, low: T, high: T, ls: LeafScratch) PlacementOutcome {
            assert(data.len >= 64);
            const needed_slots: usize = @min(
                @as(usize, placement_slots_max),
                std.math.ceilPowerOfTwoAssert(usize, data.len * 4),
            );
            if (data.len * 2 > needed_slots) return .retry_split;
            const slot_count: u32 = @intCast(needed_slots);
            const word_count: usize = needed_slots / 64 + 1;
            assert(ls.items.len >= needed_slots + 64 and word_count <= placement_bitmap_words);

            if (comptime Ops.is_float) {
                return runPlacementFloat(data, low, high, slot_count, word_count, ls);
            }
            return runPlacementInt(data, low, high, slot_count, word_count, ls);
        }

        const IntMap = struct {
            low_u: Ops.Unsigned,
            shift: Ops.ShiftInt,
            recip: Ops.Unsigned,
            use_mulh: bool,

            inline fn mapShift(self: IntMap, x: T) usize {
                return @intCast((@as(Ops.Unsigned, @bitCast(x)) -% self.low_u) >> self.shift);
            }

            inline fn mapMulh(self: IntMap, x: T) usize {
                const d: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(x)) -% self.low_u;
                if (comptime @sizeOf(T) == 8) {
                    return @intCast((@as(u128, d) * @as(u128, self.recip)) >> 64);
                }
                return @intCast((@as(u64, d) * @as(u64, self.recip)) >> 32);
            }
        };

        fn initIntMap(low: T, high: T, slot_count: u32, n: usize) IntMap {
            assert(low < high and slot_count >= 64 and (slot_count & 63) == 0);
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
            const recip: Ops.Unsigned = if (comptime @sizeOf(T) == 8)
                @intCast((@as(u128, slot_count) << 64) / (@as(u128, span) + 1))
            else
                @intCast((@as(u64, slot_count) << 32) / (@as(u64, span) + 1));
            return .{ .low_u = @bitCast(low), .shift = 0, .recip = recip, .use_mulh = true };
        }

        fn runPlacementInt(
            data: []T,
            low: T,
            high: T,
            slot_count: u32,
            word_count: usize,
            ls: LeafScratch,
        ) PlacementOutcome {
            assert(low < high and slot_count >= 64 and (slot_count & 63) == 0);
            if (Ops.distance(high, low) < slot_count) return .retry_split;
            const im = initIntMap(low, high, slot_count, data.len);
            const bitmap = ls.bitmap[0..word_count];
            @memset(bitmap, 0);
            const max_spill = @min(ls.overflow.len, data.len / 32);
            const spilled = if (im.use_mulh)
                scatterPlacementIntNoAlias(true, data.ptr, data.len, im, ls.items.ptr, bitmap.ptr, ls.overflow.ptr, max_spill)
            else
                scatterPlacementIntNoAlias(false, data.ptr, data.len, im, ls.items.ptr, bitmap.ptr, ls.overflow.ptr, max_spill);
            const spill_count = spilled orelse return .retry_split;
            const placed = data.len - spill_count;
            assert(placed >= 3 and bitmapPopcount(bitmap) == placed);
            if (comptime builtin.cpu.arch == .x86_64) {
                if (placed * 4 <= slot_count) {
                    drainPlacementCarryNoAlias(data.ptr, placed, ls.items.ptr, bitmap.ptr, word_count);
                } else {
                    drainPlacementWin3NoAlias(data.ptr, placed, ls.items.ptr, bitmap.ptr, word_count);
                }
            } else {
                drainPlacementWin3NoAlias(data.ptr, placed, ls.items.ptr, bitmap.ptr, word_count);
            }
            if (spill_count > 0) mergeOverflowRight(data, placed, ls.overflow[0..spill_count]);
            assert(!(data[data.len - 1] < data[0]));
            return .sorted;
        }

        fn bitmapPopcount(bitmap: []const u64) usize {
            assert(bitmap.len >= 2);
            var total: usize = 0;
            for (bitmap) |w| total += @popCount(w);
            assert(total <= bitmap.len * 64);
            return total;
        }

        fn scatterPlacementIntNoAlias(
            comptime use_mulh: bool,
            noalias data: [*]const T,
            n: usize,
            im: IntMap,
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
                    const b = if (comptime use_mulh) im.mapMulh(x) else im.mapShift(x);
                    if (!placeOneSpill(T, x, b, slots, bitmap, overflow, &spilled, max_spill)) return null;
                }
            } else {
                const q: usize = n / 4;
                for (0..q) |i| {
                    const x0 = data[i];
                    const x1 = data[i + q];
                    const x2 = data[i + 2 * q];
                    const x3 = data[i + 3 * q];
                    const b0 = if (comptime use_mulh) im.mapMulh(x0) else im.mapShift(x0);
                    const b1 = if (comptime use_mulh) im.mapMulh(x1) else im.mapShift(x1);
                    const b2 = if (comptime use_mulh) im.mapMulh(x2) else im.mapShift(x2);
                    const b3 = if (comptime use_mulh) im.mapMulh(x3) else im.mapShift(x3);
                    if (!placeOneSpill(T, x0, b0, slots, bitmap, overflow, &spilled, max_spill)) return null;
                    if (!placeOneSpill(T, x1, b1, slots, bitmap, overflow, &spilled, max_spill)) return null;
                    if (!placeOneSpill(T, x2, b2, slots, bitmap, overflow, &spilled, max_spill)) return null;
                    if (!placeOneSpill(T, x3, b3, slots, bitmap, overflow, &spilled, max_spill)) return null;
                }
                var i: usize = q * 4;
                while (i < n) : (i += 1) {
                    const x = data[i];
                    const b = if (comptime use_mulh) im.mapMulh(x) else im.mapShift(x);
                    if (!placeOneSpill(T, x, b, slots, bitmap, overflow, &spilled, max_spill)) return null;
                }
            }
            assert(spilled <= max_spill);
            return spilled;
        }

        inline fn placeOneSpill(
            comptime S: type,
            x: S,
            bin: usize,
            noalias slots: [*]S,
            noalias bitmap: [*]u64,
            noalias overflow: [*]S,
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

        /// Linear value-space placement for floats, placing and draining native `f64` bit patterns
        /// directly (zero sortable-int encode/decode pass, preserves exact -0.0/+0.0 bit multiset).
        fn runPlacementFloat(
            data: []T,
            low: T,
            high: T,
            slot_count: u32,
            word_count: usize,
            ls: LeafScratch,
        ) PlacementOutcome {
            assert(low < high and std.math.isPowerOfTwo(slot_count));
            const iv = Iv.init(low, high, slot_count);
            if (!iv.use_linear_float) return .retry_split;
            const bitmap = ls.bitmap[0..word_count];
            @memset(bitmap, 0);
            const max_spill = @min(ls.overflow.len, data.len / 32);
            const spill_count = scatterPlacementFloatNoAlias(
                data.ptr,
                data.len,
                iv,
                ls.items.ptr,
                bitmap.ptr,
                ls.overflow.ptr,
                max_spill,
            ) orelse return .retry_split;
            const placed = data.len - spill_count;
            assert(placed >= 3 and bitmapPopcount(bitmap) == placed);
            drainPlacementCarryNoAlias(data.ptr, placed, ls.items.ptr, bitmap.ptr, word_count);
            if (spill_count > 0) {
                mergeOverflowRight(data, placed, ls.overflow[0..spill_count]);
            }
            assert(!(data[data.len - 1] < data[0]));
            return .sorted;
        }

        fn scatterPlacementFloatNoAlias(
            noalias data: [*]const T,
            n: usize,
            iv: Iv,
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
                    if (!placeOneSpill(T, x, iv.classify(x), slots, bitmap, overflow, &spilled, max_spill)) return null;
                }
            } else {
                const q: usize = n / 4;
                for (0..q) |i| {
                    const x0 = data[i];
                    const x1 = data[i + q];
                    const x2 = data[i + 2 * q];
                    const x3 = data[i + 3 * q];
                    const b0: usize = iv.classify(x0);
                    const b1: usize = iv.classify(x1);
                    const b2: usize = iv.classify(x2);
                    const b3: usize = iv.classify(x3);
                    if (!placeOneSpill(T, x0, b0, slots, bitmap, overflow, &spilled, max_spill)) return null;
                    if (!placeOneSpill(T, x1, b1, slots, bitmap, overflow, &spilled, max_spill)) return null;
                    if (!placeOneSpill(T, x2, b2, slots, bitmap, overflow, &spilled, max_spill)) return null;
                    if (!placeOneSpill(T, x3, b3, slots, bitmap, overflow, &spilled, max_spill)) return null;
                }
                var i: usize = q * 4;
                while (i < n) : (i += 1) {
                    const x = data[i];
                    if (!placeOneSpill(T, x, iv.classify(x), slots, bitmap, overflow, &spilled, max_spill)) return null;
                }
            }
            assert(spilled <= max_spill);
            return spilled;
        }

        fn mergeOverflowRight(data: []T, placed: usize, overflow: []T) void {
            assert(overflow.len > 0 and placed + overflow.len == data.len);
            Simd.sortInPlace(overflow);
            var a: usize = placed;
            var b: usize = overflow.len;
            var dst: usize = data.len;
            while (a > 0 and b > 0) {
                dst -= 1;
                if (overflow[b - 1] < data[a - 1]) {
                    a -= 1;
                    data[dst] = data[a];
                } else {
                    b -= 1;
                    data[dst] = overflow[b];
                }
            }
            if (b > 0) @memcpy(data[0..b], overflow[0..b]);
            assert(!(data[data.len - 1] < data[0]));
        }

        /// Seeded 1-register carry-max bitmap drain (zero `out > 0` check, 1 cmp + 2 cmov per key).
        fn drainPlacementCarryNoAlias(
            noalias data: [*]T,
            placed: usize,
            noalias slots: [*]const T,
            noalias bitmap: [*]const u64,
            word_count: usize,
        ) void {
            assert(placed >= 3 and word_count > 0);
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
                        insertDeep(T, data, out, emit);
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

        /// Hoisted 3-register branchless sliding-window bitmap drain for moderate/clustered loads
        /// (`alpha > 0.25`): absorbs distance 1..3 probing collisions in registers with 0 mispredicts!
        fn drainPlacementWin3NoAlias(
            noalias data: [*]T,
            placed: usize,
            noalias slots: [*]const T,
            noalias bitmap: [*]const u64,
            word_count: usize,
        ) void {
            assert(placed >= 3 and word_count > 0);
            var p3: T = undefined;
            var p2: T = undefined;
            var p1: T = undefined;
            var w: usize = 0;
            var bits: u64 = 0;
            var seen: u32 = 0;
            while (seen < 3) : (seen += 1) {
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
                        insertDeep(T, data, out, lo2);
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

        fn insertDeep(comptime S: type, data: [*]S, out: usize, value: S) void {
            var pos = out;
            while (pos > 0 and value < data[pos - 1]) : (pos -= 1) {
                data[pos] = data[pos - 1];
            }
            data[pos] = value;
            assert(pos <= out);
            assert(pos == 0 or !(value < data[pos - 1]));
        }

        /// Fast 64-key strided repeat probe (~40 ns) using L1D-hot `ls.digit_lo[0..128]` & `ls.leaf_items[0..128]`.
        fn probeLeafRepeats(data: []const T, ls: LeafScratch) u32 {
            assert(data.len >= 256 and ls.leaf_items.len >= 128);
            const U = Ops.Unsigned;
            const keys_t: [*]U = @ptrCast(ls.leaf_items.ptr);
            const counts_t: [*]u16 = ls.digit_lo;
            @memset(counts_t[0..128], 0);
            const stride = data.len / 64;
            var repeats: u32 = 0;
            for (0..64) |i| {
                const u = Ops.toSortable(data[i * stride]);
                const h: usize = @intCast(leafHash64(u) >> 57);
                repeats += @intFromBool(counts_t[h] != 0 and keys_t[h] == u);
                keys_t[h] = u;
                counts_t[h] = 1;
            }
            assert(repeats < 64);
            return repeats;
        }

        /// L1D-hot leaf duplicate hash counter (<= 4096 slots / 2048 distinct, <= 40 KiB in LeafScratch):
        /// triggers ONLY when repeat density is genuinely high (`repeats >= 6` in 64 probes -> average >= 4x
        /// multiplicity) and table width stays bounded by `min(2*n, 4096)` so memset never dwarfs leaf size.
        fn tryLeafDupCountFromRepeats(data: []T, repeats: u32, ls: LeafScratch) bool {
            assert(data.len >= 256 and data.len <= std.math.maxInt(u16) and ls.leaf_items.len >= 4096);
            if (repeats < 6) return false;
            const U = Ops.Unsigned;
            const keys_t: [*]U = @ptrCast(ls.leaf_items.ptr);
            const counts_t: [*]u16 = ls.digit_lo;
            const occupied: [*]u16 = ls.digit_hi;
            const est_slots: u32 = (3 * 64 * 63) / repeats;
            const raw_bits: u32 = if (est_slots == 0) 8 else @intCast(32 - @as(u32, @clz(est_slots)));
            const bits: u5 = @intCast(@min(@max(raw_bits, 8), 12));
            const bins: u32 = @as(u32, 1) << bits;
            if (bins > data.len * 2) return false;
            const max_dist: u32 = bins / 2;
            const first_u = Ops.toSortable(data[0]);
            @memset(keys_t[0..bins], first_u);
            @memset(counts_t[0..bins], 0);
            const shift: u6 = @intCast(64 - @as(u32, bits));
            const first_h: u16 = @intCast(leafHash64(first_u) >> shift);
            occupied[0] = first_h;
            var distinct: u32 = 1;
            if (!countLeafDupLoop(data.ptr, data.len, keys_t, counts_t, occupied, shift, bins - 1, max_dist, &distinct)) {
                return false;
            }
            emitLeafDupContiguous(data, keys_t, counts_t, occupied[0..distinct], shift, bins - 1);
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        inline fn leafHash64(u: Ops.Unsigned) u64 {
            const h: u64 = @intCast(u);
            return (h ^ (h >> 33)) *% 0x9E37_79B9_7F4A_7C15;
        }

        fn countLeafDupLoop(
            noalias src: [*]const T,
            n: usize,
            noalias keys_t: [*]Ops.Unsigned,
            noalias counts_t: [*]u16,
            noalias occupied: [*]u16,
            shift: u6,
            mask: u32,
            max_dist: u32,
            distinct: *u32,
        ) bool {
            assert(n >= 256 and distinct.* == 1);
            for (0..n) |i| {
                const u = Ops.toSortable(src[i]);
                var h: u32 = @intCast(leafHash64(u) >> shift);
                if (keys_t[h] != u) {
                    @branchHint(.unlikely);
                    var probes: u32 = 0;
                    while (counts_t[h] != 0 and keys_t[h] != u) {
                        probes += 1;
                        if (probes == 32) return false;
                        h = (h + 1) & mask;
                    }
                    if (counts_t[h] == 0) {
                        if (distinct.* == max_dist) return false;
                        occupied[distinct.*] = @intCast(h);
                        distinct.* += 1;
                        keys_t[h] = u;
                    }
                }
                counts_t[h] += 1;
                if (i == 2047 and n >= 4096 and distinct.* > 1792) return false;
            }
            assert(distinct.* >= 1 and distinct.* <= max_dist);
            return true;
        }

        fn emitLeafDupContiguous(
            data: []T,
            keys_t: [*]const Ops.Unsigned,
            counts_t: [*]const u16,
            occupied: []const u16,
            shift: u6,
            mask: u32,
        ) void {
            const U = Ops.Unsigned;
            comptime assert(@sizeOf(U) == @sizeOf(T) and @alignOf(U) == @alignOf(T));
            const distinct = occupied.len;
            assert(distinct >= 1 and distinct <= data.len);
            const u_buf: []U = @as([*]U, @ptrCast(data.ptr))[0..distinct];
            for (occupied, 0..) |slot, i| u_buf[i] = keys_t[slot];
            SimdQSort(U).sortInPlace(u_buf);
            var out_end: usize = data.len;
            var i: usize = distinct;
            while (i > 0) {
                i -= 1;
                const u = u_buf[i];
                var h: u32 = @intCast(leafHash64(u) >> shift);
                while (keys_t[h] != u) : (h = (h + 1) & mask) {}
                const c: usize = counts_t[h];
                assert(c >= 1 and out_end >= c and out_end - c >= i);
                out_end -= c;
                @memset(data[out_end .. out_end + c], Ops.fromSortable(u));
            }
            assert(out_end == 0);
        }

        /// Main zero-recursion, zero-stack-frame L2->L1D leaf finisher (uses `ls.leaf_stack`).
        /// On AVX-512F CPUs, finishes leaves directly via register-form `vpcompress` SimdQSort after O(1)
        /// counting/dup fast paths (immune to fractal skew, Zipfian repeats, and float spikes).
        pub fn finishLeaf(data: []T, low: T, high: T, ls: LeafScratch, allow_placement: bool) void {
            assert(data.len <= ls.leaf_items.len and data.len <= std.math.maxInt(u16));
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
                const f_len: usize = f.len;
                const sl = data[f_start .. f_start + f_len];
                if (sl.len <= 64) {
                    Small.sortSmall(sl);
                    continue;
                }
                if ((f.lo == f.hi and ((comptime !Ops.is_float) or isHomogeneous(sl))) or isHomogeneous(sl)) continue;
                if (trySingletonCount(sl, f.lo, f.hi, ls) or tryDigitLsdLeaf(sl, f.lo, f.hi, ls)) continue;
                const use_place = allow_placement or f.passes > 0;
                const leaf_rep: u32 = if (sl.len >= 256) probeLeafRepeats(sl, ls) else 0;
                if (leaf_rep >= 6) {
                    if (tryLeafDupCountFromRepeats(sl, leaf_rep, ls)) continue;
                } else if (use_place) {
                    if (tryPlacementLeaf(sl, f.lo, f.hi, ls) == .sorted) continue;
                    if (leaf_rep >= 3 and tryLeafDupCountFromRepeats(sl, 6, ls)) continue;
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

        fn finishLeafAvx512(data: []T, low: T, high: T, ls: LeafScratch, allow_placement: bool) void {
            assert(data.len <= ls.leaf_items.len and ls.items.len >= data.len + Simd.guard_lanes);
            if (data.len <= Simd.base_limit) {
                Small.sortSmallFast(data);
                return;
            }
            if ((low == high and ((comptime !Ops.is_float) or isHomogeneous(data))) or isHomogeneous(data)) return;
            if (trySingletonCount(data, low, high, ls)) return;
            if (data.len >= 4096 and tryDigitLsdLeaf(data, low, high, ls)) return;
            if (data.len >= 256) {
                const rep = probeLeafRepeats(data, ls);
                if (rep >= 6 and tryLeafDupCountFromRepeats(data, rep, ls)) return;
            }
            const place_min_len: usize = if (comptime @sizeOf(T) == 4) 32_768 else 16_384;
            if (data.len > place_min_len and allow_placement and tryPlacementLeaf(data, low, high, ls) == .sorted) return;
            Simd.sortWithScratch(data, ls.items);
            assert(!(data[data.len - 1] < data[0]));
        }

        inline fn tryFastLeafFinishers(sl: []T, lo: T, hi: T, ls: LeafScratch, allow_placement: bool) bool {
            assert(sl.len > 64 and !(hi < lo));
            if (trySingletonCount(sl, lo, hi, ls)) return true;
            if (tryDigitLsdLeaf(sl, lo, hi, ls)) return true;
            if (allow_placement and tryPlacementLeaf(sl, lo, hi, ls) == .sorted) return true;
            assert(sl.len <= ls.leaf_items.len);
            return false;
        }

        inline fn rangeShrank4x(old_lo: T, old_hi: T, new_lo: T, new_hi: T) bool {
            assert(!(old_hi < old_lo) and !(new_hi < new_lo));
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

        /// L1D-aware histogram scatter: splits crowded leaves cleanly with u16 counts/offsets.
        /// Finishes in one pass whenever crowded bins (>64 keys) account for <= 25% of the leaf
        /// (e.g. Zipfian heavy hitters in ClickBench hashes / NYC Taxi prices), handling hot bins via
        /// O(c) homogeneous skip or 3-way Dutch-flag introsort instead of aborting the whole leaf!
        fn splitAndFinishLeaf(
            base: usize,
            sl: []T,
            lo: T,
            hi: T,
            stagnant: u8,
            passes: u8,
            ls: LeafScratch,
            stack: *[leaf_stack_capacity]LeafFrame,
            sp: *usize,
        ) void {
            assert(sl.len > 64 and sl.len <= ls.leaf_items.len and sl.len < std.math.maxInt(u16));
            const raw_bins: u32 = @intCast(@min(@max(sl.len / 4, 16), @as(usize, count_bins_max)));
            const target_pow2: u32 = std.math.floorPowerOfTwo(u32, raw_bins);
            const iv = Iv.init(lo, hi, target_pow2);
            const bins: usize = iv.bins_count;
            const c = ls.digit_lo[0..bins];
            const o = ls.offsets_primary[0 .. bins + 1];
            @memset(c, 0);
            count4x(sl, iv, c);
            const meta = prefixSumAndTrackLarge(c, o, ls.digit_hi[0..bins]);
            const tmp = ls.leaf_items[0..sl.len];
            scatterToScratch(sl, tmp, iv, o[0..bins], c);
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

        fn prefixSumAndTrackLarge(
            counts: []const u16,
            offs: []u16,
            large_bins: []u16,
        ) struct { large_count: usize, crowded_keys: usize } {
            assert(offs.len == counts.len + 1 and large_bins.len == counts.len);
            var sum: u16 = 0;
            var large_n: usize = 0;
            var crowded_k: usize = 0;
            for (0..counts.len) |i| {
                const cnt = counts[i];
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
            assert(src.len == dst.len and src.len >= 2);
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
            stack: *[leaf_stack_capacity]LeafFrame,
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
                    const ex: Bounds = if ((comptime Ops.is_float) and !(cb.lo < cb.hi))
                        scanMinMax(sl[s..e])
                    else
                        .{ .lo = cb.lo, .hi = cb.hi };
                    stack[sp.*] = .{ .start = @intCast(base + s), .len = @intCast(len), .lo = ex.lo, .hi = ex.hi, .stagnant = 0, .passes = passes + 1 };
                    sp.* += 1;
                }
            }
            assert(sp.* <= stack.len);
        }

        fn count4x(data: []const T, iv: Iv, counts: []u16) void {
            assert(data.len > 0 and counts.len == iv.bins_count);
            if (comptime !Ops.is_float) {
                if (iv.use_mulh) {
                    count4xIntNoAlias(true, data.ptr, data.len, iv, counts.ptr);
                } else {
                    count4xIntNoAlias(false, data.ptr, data.len, iv, counts.ptr);
                }
                return;
            }
            var i: usize = 0;
            while (i + 4 <= data.len) : (i += 4) {
                counts[iv.classify(data[i])] += 1;
                counts[iv.classify(data[i + 1])] += 1;
                counts[iv.classify(data[i + 2])] += 1;
                counts[iv.classify(data[i + 3])] += 1;
            }
            while (i < data.len) : (i += 1) counts[iv.classify(data[i])] += 1;
            assert(i == data.len);
        }

        fn count4xIntNoAlias(comptime use_mulh: bool, noalias data: [*]const T, n: usize, iv: Iv, noalias counts: [*]u16) void {
            assert(n > 0);
            const low_u = iv.sortable_low;
            const shift = iv.shift_bits;
            const recip = iv.recip;
            var i: usize = 0;
            while (i + 4 <= n) : (i += 4) {
                inline for (0..4) |k| {
                    const d: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(data[i + k])) -% low_u;
                    const b: usize = if (comptime use_mulh)
                        (if (comptime @sizeOf(T) == 8) @intCast((@as(u128, d) * @as(u128, recip)) >> 64) else @intCast((@as(u64, d) * @as(u64, recip)) >> 32))
                    else
                        @intCast(d >> shift);
                    counts[b] += 1;
                }
            }
            while (i < n) : (i += 1) {
                const d: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(data[i])) -% low_u;
                const b: usize = if (comptime use_mulh)
                    (if (comptime @sizeOf(T) == 8) @intCast((@as(u128, d) * @as(u128, recip)) >> 64) else @intCast((@as(u64, d) * @as(u64, recip)) >> 32))
                else
                    @intCast(d >> shift);
                counts[b] += 1;
            }
            assert(i == n);
        }

        fn scatterToScratch(data: []const T, scratch: []T, iv: Iv, starts: []const u16, w: []u16) void {
            assert(data.len == scratch.len and starts.len == w.len);
            @memcpy(w, starts);
            if (comptime !Ops.is_float) {
                if (iv.use_mulh) {
                    scatterToScratchIntNoAlias(true, data.ptr, scratch.ptr, data.len, iv, w.ptr);
                } else {
                    scatterToScratchIntNoAlias(false, data.ptr, scratch.ptr, data.len, iv, w.ptr);
                }
                return;
            }
            var i: usize = 0;
            while (i + 4 <= data.len) : (i += 4) {
                inline for (0..4) |k| {
                    const x = data[i + k];
                    const b = iv.classify(x);
                    const p = w[b];
                    w[b] = p + 1;
                    scratch[p] = x;
                }
            }
            while (i < data.len) : (i += 1) {
                const x = data[i];
                const b = iv.classify(x);
                const p = w[b];
                w[b] = p + 1;
                scratch[p] = x;
            }
            assert(i == data.len);
        }

        fn scatterToScratchIntNoAlias(comptime use_mulh: bool, noalias data: [*]const T, noalias scratch: [*]T, n: usize, iv: Iv, noalias w: [*]u16) void {
            assert(n > 0);
            const low_u = iv.sortable_low;
            const shift = iv.shift_bits;
            const recip = iv.recip;
            var i: usize = 0;
            while (i + 4 <= n) : (i += 4) {
                inline for (0..4) |k| {
                    const x = data[i + k];
                    const d: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(x)) -% low_u;
                    const b: usize = if (comptime use_mulh)
                        (if (comptime @sizeOf(T) == 8) @intCast((@as(u128, d) * @as(u128, recip)) >> 64) else @intCast((@as(u64, d) * @as(u64, recip)) >> 32))
                    else
                        @intCast(d >> shift);
                    const p = w[b];
                    w[b] = p + 1;
                    scratch[p] = x;
                }
            }
            while (i < n) : (i += 1) {
                const x = data[i];
                const d: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(x)) -% low_u;
                const b: usize = if (comptime use_mulh)
                    (if (comptime @sizeOf(T) == 8) @intCast((@as(u128, d) * @as(u128, recip)) >> 64) else @intCast((@as(u64, d) * @as(u64, recip)) >> 32))
                else
                    @intCast(d >> shift);
                const p = w[b];
                w[b] = p + 1;
                scratch[p] = x;
            }
            assert(i == n);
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

        pub fn isHomogeneous(data: []const T) bool {
            assert(data.len > 0);
            if (data.len <= 1) return true;
            const ref = data[0];
            if (data[data.len - 1] != ref) return false;
            if (data[data.len / 2] != ref) return false;
            for (data[1..]) |x| {
                if (x != ref) return false;
            }
            assert(data[0] == data[data.len - 1]);
            return true;
        }
    };
}
