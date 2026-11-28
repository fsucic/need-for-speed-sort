const std = @import("std");
const assert = std.debug.assert;
const keys = @import("keys.zig");
const KeyOps = keys.KeyOps;
const Intervals = keys.Intervals;
const SmallSort = @import("networks.zig").SmallSort;

/// L2->L1D zero-stack-array, zero-final-copy leaf finishers (all zero-alloc, zero-recursion, <= 70 lines).
/// 1. High-density singleton counting sort (>= 8 keys/bin; sparser narrow ranges use LSD digit leaf!).
/// 2. Two-pass 4x-unrolled LSD digit scatter ping-pong up to 30-bit spans (1B values).
/// 3. Single-pass 4x-quarter-strided open-addressed sparse placement with adaptive umulh/shift mapping,
///    hoisted 3-register branchless integer drain (for floats too, via sortable u64 slots!).
/// 4. L1D-aware histogram scatter + exact-extrema rescan for clustered/skewed leaves + carry-copy sweep.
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

    comptime {
        assert(std.math.isPowerOfTwo(count_bins_max));
        assert(std.math.isPowerOfTwo(digit_bins_max));
        assert(digit_bins_max >= count_bins_max);
        assert(std.math.isPowerOfTwo(placement_slots_max));
        assert(placement_bitmap_words >= (placement_slots_max / 64) + 2);
        assert(leaf_stack_capacity >= 256);
    }

    return struct {
        const Bounds = struct { lo: T, hi: T };

        pub const LeafFrame = extern struct {
            start: usize,
            len: usize,
            lo: T,
            hi: T,
            stagnant: u8,
            passes: u8,
        };

        pub const LeafScratch = struct {
            items: []T,
            leaf_items: []T,
            bitmap: *[placement_bitmap_words]u64,
            digit_lo: *[digit_bins_max]u32,
            digit_hi: *[digit_bins_max]u32,
            offsets_primary: *[count_bins_max + 1]u32,
            leaf_stack: *[leaf_stack_capacity]LeafFrame,
        };

        /// Emits sorted keys directly from exact singleton counts when density >= 8 keys/bin
        /// (sparser narrow ranges run 5x faster in `tryDigitLsdLeaf`).
        pub fn trySingletonCount(data: []T, low: T, high: T, ls: LeafScratch) bool {
            assert(data.len >= 2);
            if (comptime Ops.is_float) return false;
            const span = Ops.distance(high, low);
            if (span >= count_bins_max) return false;
            const bins: usize = @intCast(span + 1);
            if (bins * 8 > data.len) return false;

            const counts = ls.digit_lo[0..bins];
            @memset(counts, 0);
            for (data) |x| counts[@intCast(Ops.distance(x, low))] += 1;

            var out: usize = 0;
            for (0..bins) |b| {
                const c = counts[b];
                if (c > 0) {
                    const val = Ops.addOffset(low, @intCast(b));
                    @memset(data[out .. out + c], val);
                    out += c;
                }
            }
            assert(out == data.len);
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        /// Two-pass stable LSD digit scatter ping-pong (`data -> leaf_items -> data`) up to 30-bit spans.
        pub fn tryDigitLsdLeaf(data: []T, low: T, high: T, ls: LeafScratch) bool {
            assert(data.len >= 2 and data.len <= ls.leaf_items.len);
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
            var i: usize = 0;
            while (i + 4 <= data.len) : (i += 4) {
                inline for (0..4) |k| {
                    const d = Ops.distance(data[i + k], low);
                    lo_off[@intCast(d & lo_mask)] += 1;
                    hi_off[@intCast(d >> lo_bits)] += 1;
                }
            }
            while (i < data.len) : (i += 1) {
                const d = Ops.distance(data[i], low);
                lo_off[@intCast(d & lo_mask)] += 1;
                hi_off[@intCast(d >> lo_bits)] += 1;
            }
            exclusiveScanInPlace(lo_off);
            exclusiveScanInPlace(hi_off);
            scatterDigitPasses(data, ls.leaf_items[0..data.len], low, lo_bits, lo_mask, lo_off, hi_off);
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        fn scatterDigitPasses(
            data: []T,
            scratch: []T,
            low: T,
            lo_bits: Ops.ShiftInt,
            lo_mask: Ops.Unsigned,
            lo_off: []u32,
            hi_off: []u32,
        ) void {
            assert(data.len == scratch.len and data.len > 0);
            var i: usize = 0;
            while (i + 4 <= data.len) : (i += 4) {
                inline for (0..4) |k| {
                    const x = data[i + k];
                    const b: usize = @intCast(Ops.distance(x, low) & lo_mask);
                    const p = lo_off[b];
                    lo_off[b] = p + 1;
                    scratch[p] = x;
                }
            }
            while (i < data.len) : (i += 1) {
                const x = data[i];
                const b: usize = @intCast(Ops.distance(x, low) & lo_mask);
                const p = lo_off[b];
                lo_off[b] = p + 1;
                scratch[p] = x;
            }
            i = 0;
            while (i + 4 <= scratch.len) : (i += 4) {
                inline for (0..4) |k| {
                    const x = scratch[i + k];
                    const b: usize = @intCast(Ops.distance(x, low) >> lo_bits);
                    const p = hi_off[b];
                    hi_off[b] = p + 1;
                    data[p] = x;
                }
            }
            while (i < scratch.len) : (i += 1) {
                const x = scratch[i];
                const b: usize = @intCast(Ops.distance(x, low) >> lo_bits);
                const p = hi_off[b];
                hi_off[b] = p + 1;
                data[p] = x;
            }
            assert(i == scratch.len);
        }

        const PlacementOutcome = enum { sorted, retry_split };

        /// Single-pass 4x-quarter-strided sparse placement with hoisted 3-register branchless drain.
        /// Targets load factor 0.25..0.50 (halving 10M drain stream while absorbing 110K/110M leaves).
        pub fn tryPlacementLeaf(data: []T, low: T, high: T, ls: LeafScratch) PlacementOutcome {
            assert(data.len >= 4096);
            const min_slots: usize = (data.len * 5 + 1) / 2; // alpha <= 0.40 when pow2 allows; <= 0.50 at L2 cap
            const needed_slots: usize = @min(
                @as(usize, placement_slots_max),
                std.math.ceilPowerOfTwoAssert(usize, min_slots),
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

        fn initIntMap(low: T, high: T, slot_count: u32) IntMap {
            assert(low < high and std.math.isPowerOfTwo(slot_count));
            const span = Ops.distance(high, low);
            assert(span >= slot_count);
            const span_bits: u32 = Ops.bit_width - @as(u32, @clz(span));
            const slot_bits: u32 = @intCast(std.math.log2_int(u32, slot_count));
            const shift: Ops.ShiftInt = @intCast(span_bits - slot_bits);
            const use_mulh = (span >> shift) < (slot_count * 7) / 8;
            const recip: Ops.Unsigned = if (use_mulh) blk: {
                if (comptime @sizeOf(T) == 8) {
                    break :blk @intCast((@as(u128, slot_count) << 64) / (@as(u128, span) + 1));
                }
                break :blk @intCast((@as(u64, slot_count) << 32) / (@as(u64, span) + 1));
            } else 0;
            return .{ .low_u = @bitCast(low), .shift = shift, .recip = recip, .use_mulh = use_mulh };
        }

        fn runPlacementInt(
            data: []T,
            low: T,
            high: T,
            slot_count: u32,
            word_count: usize,
            ls: LeafScratch,
        ) PlacementOutcome {
            assert(low < high and std.math.isPowerOfTwo(slot_count));
            if (Ops.distance(high, low) < slot_count) return .retry_split;
            const im = initIntMap(low, high, slot_count);
            const slot_bits: u32 = @intCast(std.math.log2_int(u32, slot_count));
            const probe = probeDispersedInt(data, im, slot_bits, slot_count);
            if (probe == .already_sorted) return .sorted;
            if (probe == .retry_split) return .retry_split;

            const bitmap = ls.bitmap[0..word_count];
            const slots = ls.items;
            @memset(bitmap, 0);
            const ok = if (im.use_mulh)
                scatterPlacementInt4x(true, data, im, slots, bitmap)
            else
                scatterPlacementInt4x(false, data, im, slots, bitmap);
            if (!ok) return .retry_split;
            assert(bitmapPopcount(bitmap) == data.len);
            drainPlacementWin3(data, slots, bitmap);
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

        fn scatterPlacementInt4x(
            comptime use_mulh: bool,
            data: []const T,
            im: IntMap,
            slots: []T,
            bitmap: []u64,
        ) bool {
            assert(data.len >= 4 and bitmap.len >= 2);
            const q: usize = data.len / 4;
            for (0..q) |i| {
                const x0 = data[i];
                const x1 = data[i + q];
                const x2 = data[i + 2 * q];
                const x3 = data[i + 3 * q];
                const b0 = if (comptime use_mulh) im.mapMulh(x0) else im.mapShift(x0);
                const b1 = if (comptime use_mulh) im.mapMulh(x1) else im.mapShift(x1);
                const b2 = if (comptime use_mulh) im.mapMulh(x2) else im.mapShift(x2);
                const b3 = if (comptime use_mulh) im.mapMulh(x3) else im.mapShift(x3);
                if (!placeOne(T, x0, b0, slots, bitmap)) return false;
                if (!placeOne(T, x1, b1, slots, bitmap)) return false;
                if (!placeOne(T, x2, b2, slots, bitmap)) return false;
                if (!placeOne(T, x3, b3, slots, bitmap)) return false;
            }
            var i: usize = q * 4;
            while (i < data.len) : (i += 1) {
                const x = data[i];
                const b = if (comptime use_mulh) im.mapMulh(x) else im.mapShift(x);
                if (!placeOne(T, x, b, slots, bitmap)) return false;
            }
            assert(i == data.len);
            return true;
        }

        inline fn placeOne(comptime S: type, x: S, bin: usize, slots: []S, bitmap: []u64) bool {
            var w = bin >> 6;
            var free_mask = ~bitmap[w] & (~@as(u64, 0) << @as(u6, @intCast(bin & 63)));
            if (free_mask == 0) {
                @branchHint(.unlikely);
                w += 1;
                free_mask = ~bitmap[w];
                if (free_mask == 0) return false;
            }
            const bit = @ctz(free_mask);
            bitmap[w] |= @as(u64, 1) << @as(u6, @intCast(bit));
            slots[(w << 6) + bit] = x;
            return true;
        }

        /// Linear value-space placement for floats, storing order-preserving unsigned bits in `slots`
        /// so the 3-register drain runs at 2-cycle integer `cmp/csel` speed instead of 6-cycle `fcmp/fcsel`!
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
            const slot_bits: u32 = @intCast(std.math.log2_int(u32, slot_count));
            const probe = probeDispersedFloat(data, iv, slot_bits, slot_count);
            if (probe == .already_sorted) return .sorted;
            if (probe == .retry_split) return .retry_split;

            const bitmap = ls.bitmap[0..word_count];
            const u_slots: []Ops.Unsigned = @as([*]Ops.Unsigned, @ptrCast(ls.items.ptr))[0..ls.items.len];
            @memset(bitmap, 0);
            if (!scatterPlacementFloat4x(data, iv, u_slots, bitmap)) return .retry_split;
            assert(bitmapPopcount(bitmap) == data.len);
            drainPlacementWin3Float(data, u_slots, bitmap);
            assert(!(data[data.len - 1] < data[0]));
            return .sorted;
        }

        fn scatterPlacementFloat4x(data: []const T, iv: Iv, u_slots: []Ops.Unsigned, bitmap: []u64) bool {
            assert(data.len >= 4 and bitmap.len >= 2);
            const q: usize = data.len / 4;
            for (0..q) |i| {
                const x0 = data[i];
                const x1 = data[i + q];
                const x2 = data[i + 2 * q];
                const x3 = data[i + 3 * q];
                const b0: usize = iv.classify(x0);
                const b1: usize = iv.classify(x1);
                const b2: usize = iv.classify(x2);
                const b3: usize = iv.classify(x3);
                if (!placeOne(Ops.Unsigned, Ops.toSortable(x0), b0, u_slots, bitmap)) return false;
                if (!placeOne(Ops.Unsigned, Ops.toSortable(x1), b1, u_slots, bitmap)) return false;
                if (!placeOne(Ops.Unsigned, Ops.toSortable(x2), b2, u_slots, bitmap)) return false;
                if (!placeOne(Ops.Unsigned, Ops.toSortable(x3), b3, u_slots, bitmap)) return false;
            }
            var i: usize = q * 4;
            while (i < data.len) : (i += 1) {
                if (!placeOne(Ops.Unsigned, Ops.toSortable(data[i]), iv.classify(data[i]), u_slots, bitmap)) return false;
            }
            assert(i == data.len);
            return true;
        }

        const ProbeResult = enum { proceed, already_sorted, retry_split };

        /// Jittered 32-stratum dispersion & sliding-quartile peak-density probe.
        /// Rejects guaranteed-collision bell/exponential/lognormal curves (<0.07% false reject on uniform)
        /// and high-duplicate leaves before touching placement slots.
        fn probeDispersedInt(data: []const T, im: IntMap, slot_bits: u32, slot_count: u32) ProbeResult {
            assert(data.len >= 64 and slot_bits >= 5);
            const step = (data.len - 1) / 32;
            const q_shift: u5 = @intCast(slot_bits - 5);
            var rng: u32 = 0x517C_C1B7;
            var local_desc: u32 = 0;
            var macro_desc: u32 = 0;
            var q_mask: u32 = 0;
            var oct: [8]u8 = @splat(0);
            var prev = data[0];
            for (0..32) |j| {
                const idx = j * step + keys.jitteredOffset(&rng, step);
                const cur = data[idx];
                local_desc += @intFromBool(data[idx + 1] < cur);
                if (j > 0) macro_desc += @intFromBool(cur < prev);
                prev = cur;
                const bin: u32 = @intCast(if (im.use_mulh) im.mapMulh(cur) else im.mapShift(cur));
                const q5: u5 = @intCast(bin >> q_shift);
                q_mask |= @as(u32, 1) << q5;
                oct[q5 >> 2] += 1;
            }
            if (local_desc == 0 and macro_desc == 0 and isSorted(data)) return .already_sorted;
            return judgeSpread(q_mask, &oct, data.len, slot_count);
        }

        fn probeDispersedFloat(data: []const T, iv: Iv, slot_bits: u32, slot_count: u32) ProbeResult {
            assert(data.len >= 64 and slot_bits >= 5);
            const step = (data.len - 1) / 32;
            const q_shift: u5 = @intCast(slot_bits - 5);
            var rng: u32 = 0x517C_C1B7;
            var local_desc: u32 = 0;
            var macro_desc: u32 = 0;
            var q_mask: u32 = 0;
            var oct: [8]u8 = @splat(0);
            var prev = data[0];
            for (0..32) |j| {
                const idx = j * step + keys.jitteredOffset(&rng, step);
                const cur = data[idx];
                local_desc += @intFromBool(data[idx + 1] < cur);
                if (j > 0) macro_desc += @intFromBool(cur < prev);
                prev = cur;
                const bin: u32 = iv.classify(cur);
                const q5: u5 = @intCast(bin >> q_shift);
                q_mask |= @as(u32, 1) << q5;
                oct[q5 >> 2] += 1;
            }
            if (local_desc == 0 and macro_desc == 0 and isSorted(data)) return .already_sorted;
            return judgeSpread(q_mask, &oct, data.len, slot_count);
        }

        fn judgeSpread(q_mask: u32, oct: *const [8]u8, n: usize, slot_count: u32) ProbeResult {
            assert(n >= 64 and slot_count >= 64);
            const min_quantiles: u32 = if (n * 4 > slot_count) 15 else 10;
            if (@popCount(q_mask) < min_quantiles) return .retry_split;
            var max_pair: u32 = 0;
            for (0..7) |k| {
                const pair = @as(u32, oct[k]) + @as(u32, oct[k + 1]);
                if (pair > max_pair) max_pair = pair;
            }
            assert(max_pair <= 32);
            if (n * 4 > slot_count and max_pair >= 18) return .retry_split;
            return .proceed;
        }

        fn isSorted(data: []const T) bool {
            assert(data.len >= 2);
            var i: usize = 1;
            while (i < data.len) : (i += 1) {
                if (data[i] < data[i - 1]) return false;
            }
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        /// Hoisted 3-register branchless sliding-window bitmap drain (integer keys).
        fn drainPlacementWin3(data: []T, slots: []const T, bitmap: []const u64) void {
            assert(data.len >= 3 and bitmap.len > 0);
            var p3: T = undefined;
            var p2: T = undefined;
            var p1: T = undefined;
            var w: usize = 0;
            var bits: u64 = 0;
            var seen: u32 = 0;
            while (seen < 3) : (seen += 1) {
                while (bits == 0) {
                    assert(w < bitmap.len);
                    bits = bitmap[w];
                    w += 1;
                }
                const x = slots[((w - 1) << 6) + @ctz(bits)];
                bits &= bits - 1;
                seedWindow3(T, &p3, &p2, &p1, seen, x);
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
                        out += 1;
                        p3 = lo2;
                        p2 = hi2;
                        p1 = hi1;
                    } else {
                        @branchHint(.unlikely);
                        insertDeep(T, data, out, lo2);
                        out += 1;
                        p2 = hi2;
                        p1 = hi1;
                    }
                }
                if (w >= bitmap.len) break;
                bits = bitmap[w];
                cur_base = w << 6;
                w += 1;
            }
            data[out] = p3;
            data[out + 1] = p2;
            data[out + 2] = p1;
            assert(out + 3 == data.len);
        }

        /// Hoisted 3-register integer drain for floats stored as sortable unsigned words.
        fn drainPlacementWin3Float(data: []T, u_slots: []const Ops.Unsigned, bitmap: []const u64) void {
            const U = Ops.Unsigned;
            assert(data.len >= 3 and bitmap.len > 0);
            const u_data: []U = @as([*]U, @ptrCast(data.ptr))[0..data.len];
            var p3: U = undefined;
            var p2: U = undefined;
            var p1: U = undefined;
            var w: usize = 0;
            var bits: u64 = 0;
            var seen: u32 = 0;
            while (seen < 3) : (seen += 1) {
                while (bits == 0) {
                    assert(w < bitmap.len);
                    bits = bitmap[w];
                    w += 1;
                }
                const u = u_slots[((w - 1) << 6) + @ctz(bits)];
                bits &= bits - 1;
                seedWindow3(U, &p3, &p2, &p1, seen, u);
            }
            var out: usize = 0;
            var cur_base: usize = (w - 1) << 6;
            while (true) {
                while (bits != 0) : (bits &= bits - 1) {
                    const u = u_slots[cur_base + @ctz(bits)];
                    const lo1 = if (p1 < u) p1 else u;
                    const hi1 = if (p1 < u) u else p1;
                    const lo2 = if (p2 < lo1) p2 else lo1;
                    const hi2 = if (p2 < lo1) lo1 else p2;
                    if (!(lo2 < p3)) {
                        @branchHint(.likely);
                        u_data[out] = p3;
                        out += 1;
                        p3 = lo2;
                        p2 = hi2;
                        p1 = hi1;
                    } else {
                        @branchHint(.unlikely);
                        insertDeep(U, u_data, out, lo2);
                        out += 1;
                        p2 = hi2;
                        p1 = hi1;
                    }
                }
                if (w >= bitmap.len) break;
                bits = bitmap[w];
                cur_base = w << 6;
                w += 1;
            }
            u_data[out] = p3;
            u_data[out + 1] = p2;
            u_data[out + 2] = p1;
            assert(out + 3 == data.len);
            for (u_data, 0..) |u, idx| data[idx] = Ops.fromSortable(u);
        }

        inline fn seedWindow3(comptime S: type, p3: *S, p2: *S, p1: *S, seen: u32, x: S) void {
            assert(seen < 3);
            if (seen == 0) {
                p1.* = x;
            } else if (seen == 1) {
                p2.* = if (p1.* < x) p1.* else x;
                p1.* = if (p1.* < x) x else p1.*;
            } else {
                const l1 = if (p1.* < x) p1.* else x;
                const h1 = if (p1.* < x) x else p1.*;
                p3.* = if (p2.* < l1) p2.* else l1;
                p2.* = if (p2.* < l1) l1 else p2.*;
                p1.* = h1;
            }
        }

        fn insertDeep(comptime S: type, data: []S, out: usize, value: S) void {
            assert(out < data.len);
            var pos = out;
            while (pos > 0 and value < data[pos - 1]) : (pos -= 1) {
                data[pos] = data[pos - 1];
            }
            data[pos] = value;
            assert(pos <= out);
        }

        /// Main zero-recursion, zero-stack-frame L2->L1D leaf finisher (uses `ls.leaf_stack`).
        /// Rescans exact extrema before falling back to histogram split so tight clusters finish in 1 pass!
        pub fn finishLeaf(data: []T, low: T, high: T, ls: LeafScratch, allow_placement: bool) void {
            assert(data.len <= ls.leaf_items.len);
            const stack = ls.leaf_stack;
            var sp: usize = 1;
            stack[0] = .{ .start = 0, .len = data.len, .lo = low, .hi = high, .stagnant = 0, .passes = 0 };

            while (sp > 0) {
                sp -= 1;
                const f = stack[sp];
                const sl = data[f.start .. f.start + f.len];
                if (sl.len <= 64) {
                    Small.sortSmall(sl);
                    continue;
                }
                if ((f.lo == f.hi and ((comptime !Ops.is_float) or isHomogeneous(sl))) or isHomogeneous(sl)) continue;
                const use_place = allow_placement or f.passes > 0;
                if (tryFastLeafFinishers(sl, f.lo, f.hi, ls, use_place)) continue;
                if (f.stagnant >= 2 or f.passes >= 12) {
                    Small.iterativeIntroSort(sl);
                    continue;
                }
                var cur_lo = f.lo;
                var cur_hi = f.hi;
                if (sl.len >= 512 and (f.passes > 0 or sl.len < 65_536)) {
                    const ex = scanMinMax(sl);
                    if (ex.lo == ex.hi) continue;
                    const shrank = rangeShrank4x(f.lo, f.hi, ex.lo, ex.hi);
                    cur_lo = ex.lo;
                    cur_hi = ex.hi;
                    if (shrank and tryFastLeafFinishers(sl, cur_lo, cur_hi, ls, use_place)) continue;
                }
                splitAndFinishLeaf(f.start, sl, cur_lo, cur_hi, f.stagnant, f.passes, ls, stack, &sp);
            }
            assert(sp == 0);
        }

        inline fn tryFastLeafFinishers(sl: []T, lo: T, hi: T, ls: LeafScratch, allow_placement: bool) bool {
            assert(sl.len > 64 and !(hi < lo));
            if (trySingletonCount(sl, lo, hi, ls)) return true;
            if (tryDigitLsdLeaf(sl, lo, hi, ls)) return true;
            if (allow_placement and sl.len >= 4096 and tryPlacementLeaf(sl, lo, hi, ls) == .sorted) return true;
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

        /// L1D-aware histogram scatter: uses 256 bins when `sl` exceeds L1D (>16K keys) so active
        /// write streams stay L1D-resident (32 KiB), and full fanout (up to `count_bins_max`) once
        /// children fit inside L1D.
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
            assert(sl.len > 64 and sl.len <= ls.leaf_items.len);
            const max_b: usize = if (sl.len <= 16_384) @as(usize, count_bins_max) else 256;
            const raw_bins: u32 = @intCast(@min(@max(sl.len, 16), max_b));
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
            if (meta.crowded_count == 0) {
                for (ls.digit_hi[0..meta.large_count]) |b| {
                    Small.sortSmall(tmp[o[b]..o[b + 1]]);
                }
                carryCopyBack(tmp, sl);
                return;
            }
            @memcpy(sl, tmp);
            dispatchLeafBins(base, sl, iv, o[0 .. bins + 1], stagnant, passes, stack, sp);
            assert(sp.* <= stack.len);
        }

        fn prefixSumAndTrackLarge(
            counts: []const u32,
            offs: []u32,
            large_bins: []u32,
        ) struct { large_count: usize, crowded_count: usize } {
            assert(offs.len == counts.len + 1 and large_bins.len == counts.len);
            var sum: u32 = 0;
            var large_n: usize = 0;
            var crowded_n: usize = 0;
            for (0..counts.len) |i| {
                const cnt = counts[i];
                offs[i] = sum;
                sum += cnt;
                if (cnt >= 3) {
                    large_bins[large_n] = @intCast(i);
                    large_n += 1;
                    if (cnt > 64) crowded_n += 1;
                }
            }
            offs[counts.len] = sum;
            assert(large_n <= counts.len);
            return .{ .large_count = large_n, .crowded_count = crowded_n };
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
            o: []const u32,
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
                        Small.iterativeIntroSort(sl[s..e]);
                    } else {
                        stack[sp.*] = .{ .start = base + s, .len = len, .lo = ex.lo, .hi = ex.hi, .stagnant = stagnant + 1, .passes = passes + 1 };
                        sp.* += 1;
                    }
                } else {
                    const cb = iv.childBounds(@intCast(b));
                    const ex: Bounds = if ((comptime Ops.is_float) and !(cb.lo < cb.hi))
                        scanMinMax(sl[s..e])
                    else
                        .{ .lo = cb.lo, .hi = cb.hi };
                    stack[sp.*] = .{ .start = base + s, .len = len, .lo = ex.lo, .hi = ex.hi, .stagnant = 0, .passes = passes + 1 };
                    sp.* += 1;
                }
            }
            assert(sp.* <= stack.len);
        }

        fn count4x(data: []const T, iv: Iv, counts: []u32) void {
            assert(data.len > 0 and counts.len == iv.bins_count);
            if (comptime !Ops.is_float) {
                if (iv.use_mulh) {
                    count4xInt(true, data, iv, counts);
                } else {
                    count4xInt(false, data, iv, counts);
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

        fn count4xInt(comptime use_mulh: bool, data: []const T, iv: Iv, counts: []u32) void {
            assert(data.len > 0 and counts.len == iv.bins_count);
            const low_u = iv.sortable_low;
            const shift = iv.shift_bits;
            const recip = iv.recip;
            var i: usize = 0;
            while (i + 4 <= data.len) : (i += 4) {
                inline for (0..4) |k| {
                    const d: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(data[i + k])) -% low_u;
                    const b: usize = if (comptime use_mulh)
                        (if (comptime @sizeOf(T) == 8) @intCast((@as(u128, d) * @as(u128, recip)) >> 64) else @intCast((@as(u64, d) * @as(u64, recip)) >> 32))
                    else
                        @intCast(d >> shift);
                    counts[b] += 1;
                }
            }
            while (i < data.len) : (i += 1) {
                const d: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(data[i])) -% low_u;
                const b: usize = if (comptime use_mulh)
                    (if (comptime @sizeOf(T) == 8) @intCast((@as(u128, d) * @as(u128, recip)) >> 64) else @intCast((@as(u64, d) * @as(u64, recip)) >> 32))
                else
                    @intCast(d >> shift);
                counts[b] += 1;
            }
            assert(i == data.len);
        }

        fn scatterToScratch(data: []const T, scratch: []T, iv: Iv, starts: []const u32, w: []u32) void {
            assert(data.len == scratch.len and starts.len == w.len);
            @memcpy(w, starts);
            if (comptime !Ops.is_float) {
                if (iv.use_mulh) {
                    scatterToScratchInt(true, data, scratch, iv, w);
                } else {
                    scatterToScratchInt(false, data, scratch, iv, w);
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

        fn scatterToScratchInt(comptime use_mulh: bool, data: []const T, scratch: []T, iv: Iv, w: []u32) void {
            assert(data.len == scratch.len and data.len > 0);
            const low_u = iv.sortable_low;
            const shift = iv.shift_bits;
            const recip = iv.recip;
            var i: usize = 0;
            while (i + 4 <= data.len) : (i += 4) {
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
            while (i < data.len) : (i += 1) {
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
            assert(i == data.len);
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

        fn exclusiveScanInPlace(buf: []u32) void {
            assert(buf.len > 0);
            var sum: u32 = 0;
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
