const std = @import("std");
const assert = std.debug.assert;
const keys = @import("keys.zig");
const KeyOps = keys.KeyOps;
const SimdQSort = @import("simd_qsort.zig").SimdQSort;

/// Workspace-backed open-addressed hash-counting sort (unified across `u32` large arrays and `u16` L1D leaves).
/// - 1-compare pre-seeded counting loop with strict 32-probe cap (O(n) worst case, `data` untouched on bailout).
/// - Sorts distinct keys contiguously in `data[0..distinct]` via `SimdQSort(U)` and expands backwards in place.
pub fn DuplicateOps(comptime T: type) type {
    const Ops = KeyOps(T);
    const U = Ops.Unsigned;

    return struct {
        inline fn hash64(u: U) u64 {
            const h: u64 = @intCast(u);
            return (h ^ (h >> 33)) *% 0x9E37_79B9_7F4A_7C15;
        }

        /// O(S) strided repeat density probe backed by caller scratch (`keys_buf` / `counts_buf`).
        pub fn probeRepeats(
            comptime C: type,
            comptime samples: u32,
            data: []const T,
            keys_buf: [*]U,
            counts_buf: [*]C,
        ) u32 {
            comptime assert(std.math.isPowerOfTwo(samples) and (C == u16 or C == u32));
            assert(data.len >= samples);
            const table_n: u32 = samples * 2;
            const shift: u6 = comptime @intCast(64 - @as(u32, std.math.log2_int(u32, table_n)));
            @memset(counts_buf[0..table_n], 0);
            const stride = data.len / samples;
            var rng: u32 = 42;
            var repeats: u32 = 0;
            for (0..samples) |i| {
                const idx = if (comptime samples <= 64) i * stride else i * stride + keys.jitteredOffset(&rng, stride);
                const u = Ops.toSortable(data[idx]);
                const slot: usize = @intCast(hash64(u) >> shift);
                repeats += @intFromBool(counts_buf[slot] != 0 and keys_buf[slot] == u);
                keys_buf[slot] = u;
                counts_buf[slot] = 1;
            }
            assert(repeats < samples);
            return repeats;
        }

        /// Adaptive large-array low-cardinality fast path (`u32` counts, up to 16K distinct keys).
        pub fn trySortLarge(data: []T, keys_buf: []U, counts_buf: []u32, occupied_buf: []u32) bool {
            assert(data.len >= 64);
            assert(keys_buf.len == counts_buf.len);
            assert(std.math.isPowerOfTwo(keys_buf.len));
            if (data.len < 1024 or data.len > std.math.maxInt(u32)) return false;
            const sample_size: u64 = if (data.len < 32_768) 64 else if (data.len < 131_072) 256 else 512;
            const repeats: u64 = if (sample_size == 64)
                probeRepeats(u32, 64, data, keys_buf.ptr, counts_buf.ptr)
            else if (sample_size == 256)
                probeRepeats(u32, 256, data, keys_buf.ptr, counts_buf.ptr)
            else
                probeRepeats(u32, 512, data, keys_buf.ptr, counts_buf.ptr);

            const max_slots: u32 = @intCast(keys_buf.len);
            const max_sorted: u32 = @intCast(occupied_buf.len);
            if (repeats < 4 or data.len < (sample_size * sample_size * 2) / repeats) return false;
            if (sample_size * sample_size > repeats * @as(u64, max_sorted) * 4) return false;

            const est_slots: u64 = (8 * sample_size * sample_size) / repeats;
            const raw_bits: u32 = if (est_slots == 0) 8 else @intCast(64 - @as(u32, @clz(est_slots)));
            const max_bits: u32 = @intCast(std.math.log2_int(u32, max_slots));
            const bits: u5 = @intCast(@min(@max(raw_bits, 8), max_bits));
            const bins: u32 = @as(u32, 1) << bits;
            const max_dist: u32 = @min(bins / 2, max_sorted);
            assert(bins >= 256);
            assert(bins <= max_slots);
            assert(max_dist <= max_sorted);
            return runPreseededCount(u32, data, bins, bits, max_dist, keys_buf.ptr, counts_buf.ptr, occupied_buf.ptr);
        }

        /// L1D-hot leaf duplicate counter (`u16` counts, `<= 4096` slots / `<= 2048` distinct keys).
        pub fn trySortLeaf(data: []T, repeats: u32, keys_buf: [*]U, counts_buf: [*]u16, occupied_buf: [*]u16) bool {
            assert(data.len >= 256);
            assert(data.len <= std.math.maxInt(u16));
            if (repeats < 6) return false;
            const est_slots: u32 = (3 * 64 * 63) / repeats;
            const raw_bits: u32 = if (est_slots == 0) 8 else @intCast(32 - @as(u32, @clz(est_slots)));
            const bits: u5 = @intCast(@min(@max(raw_bits, 8), 12));
            const bins: u32 = @as(u32, 1) << bits;
            if (bins > data.len * 2) return false;
            assert(bins >= 256);
            assert(bins <= 4096);
            return runPreseededCount(u16, data, bins, bits, bins / 2, keys_buf, counts_buf, occupied_buf);
        }

        /// Direct fixed-size table entry point for adversarial collision-cluster verification.
        pub fn tryFixedTable(
            comptime C: type,
            data: []T,
            bins: u32,
            max_distinct: u32,
            keys_buf: [*]U,
            counts_buf: [*]C,
            occupied_buf: [*]C,
        ) bool {
            comptime assert(C == u16 or C == u32);
            assert(std.math.isPowerOfTwo(bins));
            assert(bins >= 256);
            assert(max_distinct * 2 <= bins);
            const bits: u5 = @intCast(std.math.log2_int(u32, bins));
            return runPreseededCount(C, data, bins, bits, max_distinct, keys_buf, counts_buf, occupied_buf);
        }

        fn runPreseededCount(
            comptime C: type,
            data: []T,
            bins: u32,
            bits: u5,
            max_distinct: u32,
            keys_t: [*]U,
            counts_t: [*]C,
            occupied: [*]C,
        ) bool {
            assert(bins >= 256);
            assert(max_distinct >= 1);
            assert(data.len <= std.math.maxInt(C));
            const first_u = Ops.toSortable(data[0]);
            @memset(keys_t[0..bins], first_u);
            @memset(counts_t[0..bins], 0);
            const shift: u6 = @intCast(64 - @as(u32, bits));
            const mask: u32 = bins - 1;
            occupied[0] = @intCast(hash64(first_u) >> shift);
            var distinct: u32 = 1;
            if (!countPreseededLoop(C, data.ptr, data.len, keys_t, counts_t, occupied, shift, mask, max_distinct, &distinct)) {
                return false;
            }
            assert(distinct >= 1);
            assert(distinct <= max_distinct);
            emitSortedOccupied(C, data, keys_t, counts_t, occupied[0..distinct], shift, mask);
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        fn countPreseededLoop(
            comptime C: type,
            noalias src: [*]const T,
            n: usize,
            noalias keys_t: [*]U,
            noalias counts_t: [*]C,
            noalias occupied: [*]C,
            shift: u6,
            mask: u32,
            max_distinct: u32,
            distinct: *u32,
        ) bool {
            assert(n >= 1);
            assert(distinct.* == 1);
            const bail_i: usize = if (comptime C == u16) 2047 else 8191;
            const bail_min_n: usize = if (comptime C == u16) 4096 else 32_768;
            const bail_dist: u32 = if (comptime C == u16) 1792 else 7168;
            for (0..n) |i| {
                const u = Ops.toSortable(src[i]);
                var h: u32 = @intCast(hash64(u) >> shift);
                if (keys_t[h] != u) {
                    @branchHint(.unlikely);
                    h = probeOrInsert(C, keys_t, counts_t, occupied, mask, max_distinct, distinct, h, u) orelse return false;
                }
                counts_t[h] += 1;
                if (i == bail_i and n >= bail_min_n and distinct.* > bail_dist) return false;
            }
            assert(distinct.* >= 1);
            assert(distinct.* <= max_distinct);
            return true;
        }

        fn probeOrInsert(
            comptime C: type,
            keys_t: [*]U,
            counts_t: [*]C,
            occupied: [*]C,
            mask: u32,
            max_distinct: u32,
            distinct: *u32,
            start_h: u32,
            u: U,
        ) ?u32 {
            @branchHint(.cold);
            assert(distinct.* <= max_distinct);
            var h = start_h;
            var probes: u32 = 0;
            while (counts_t[h] != 0 and keys_t[h] != u) {
                probes += 1;
                if (probes == 32) return null;
                h = (h + 1) & mask;
            }
            if (counts_t[h] == 0) {
                if (distinct.* == max_distinct) return null;
                occupied[distinct.*] = @intCast(h);
                distinct.* += 1;
                keys_t[h] = u;
            }
            assert(keys_t[h] == u);
            return h;
        }

        fn emitSortedOccupied(
            comptime C: type,
            data: []T,
            keys_t: [*]const U,
            counts_t: [*]const C,
            occupied: []const C,
            shift: u6,
            mask: u32,
        ) void {
            comptime assert(@sizeOf(U) == @sizeOf(T));
            comptime assert(@alignOf(U) == @alignOf(T));
            const distinct = occupied.len;
            assert(distinct >= 1);
            assert(distinct <= data.len);
            const u_buf: []U = @as([*]U, @ptrCast(data.ptr))[0..distinct];
            for (occupied, 0..) |slot, i| u_buf[i] = keys_t[slot];
            SimdQSort(U).sortInPlace(u_buf);
            var out_end: usize = data.len;
            var i: usize = distinct;
            while (i > 0) {
                i -= 1;
                const u = u_buf[i];
                var h: u32 = @intCast(hash64(u) >> shift);
                while (keys_t[h] != u) : (h = (h + 1) & mask) {}
                const c: usize = counts_t[h];
                assert(c >= 1);
                assert(out_end >= c);
                assert(out_end - c >= i);
                out_end -= c;
                @memset(data[out_end .. out_end + c], Ops.fromSortable(u));
            }
            assert(out_end == 0);
        }
    };
}
