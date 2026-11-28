const std = @import("std");
const assert = std.debug.assert;
const keys = @import("keys.zig");
const KeyOps = keys.KeyOps;
const SmallSort = @import("networks.zig").SmallSort;

/// Zero-stack, workspace-backed open-addressed hash-counting sort with 1-check pre-seeded hot path.
/// - Dynamic power-of-two table sizing (`256 .. 32,768` slots) based on O(S) collision sampling.
/// - Compact `u32` counts (handles arrays up to 4.29B keys in <= 448 KiB scratch).
/// - Strict 32-probe cap per key guarantees O(n) worst-case with `data` untouched on bailout.
pub fn DuplicateOps(comptime T: type, comptime max_slots: u32, comptime max_sorted_keys: u32) type {
    const Ops = KeyOps(T);
    const U = Ops.Unsigned;

    comptime {
        assert(std.math.isPowerOfTwo(max_slots));
        assert(max_slots >= 2048);
        assert(max_sorted_keys * 2 <= max_slots);
    }

    return struct {
        pub const DupScratch = struct {
            keys_table: *[max_slots]U,
            counts_table: *[max_slots]u32,
            occupied_slots: *[max_sorted_keys]u32,
        };

        inline fn hash64(u: U) u64 {
            const h: u64 = @intCast(u);
            return (h ^ (h >> 33)) *% 0x9E37_79B9_7F4A_7C15;
        }

        /// Fast O(S) strided collision sampler backed by workspace scratch (0 stack arrays!).
        fn sampleRepeats(comptime samples: u32, data: []const T, ds: DupScratch) u32 {
            comptime assert(std.math.isPowerOfTwo(samples) and samples * 2 <= max_slots);
            assert(data.len >= samples);
            const table_n: u32 = samples * 2;
            const shift: u6 = comptime @intCast(64 - @as(u32, std.math.log2_int(u32, table_n)));
            const s_keys = ds.keys_table[0..table_n];
            const s_occ = ds.counts_table[0..table_n];
            @memset(s_occ, 0);

            const stride = data.len / samples;
            var rng: u32 = 42;
            var repeats: u32 = 0;
            for (0..samples) |i| {
                const idx = if (comptime samples <= 64) i * stride else i * stride + keys.jitteredOffset(&rng, stride);
                const u = Ops.toSortable(data[idx]);
                const slot: usize = @intCast(hash64(u) >> shift);
                repeats += @intFromBool(s_occ[slot] != 0 and s_keys[slot] == u);
                s_keys[slot] = u;
                s_occ[slot] = 1;
            }
            assert(repeats < samples);
            return repeats;
        }

        /// Adaptive low-cardinality fast path: samples repeat density, picks tight L1/L2 table width,
        /// counts with a 1-compare pre-seeded loop, sorts occupied indices, and expands counts in place.
        pub fn tryCountRepeated(data: []T, ds: DupScratch) bool {
            assert(data.len >= 64);
            if (data.len < 1024 or data.len > std.math.maxInt(u32)) return false;
            const sample_size: u64 = if (data.len < 32_768) 64 else if (data.len < 131_072) 256 else 512;
            const repeats: u64 = if (sample_size == 64)
                sampleRepeats(64, data, ds)
            else if (sample_size == 256)
                sampleRepeats(256, data, ds)
            else
                sampleRepeats(512, data, ds);

            if (repeats < 4 or data.len < (sample_size * sample_size * 2) / repeats) return false;
            const est_slots: u64 = (8 * sample_size * sample_size) / repeats;
            const raw_bits: u32 = if (est_slots == 0) 8 else @intCast(64 - @as(u32, @clz(est_slots)));
            const max_bits: u32 = comptime @intCast(std.math.log2_int(u32, max_slots));
            const bits: u5 = @intCast(@min(@max(raw_bits, 8), max_bits));
            const bins: u32 = @as(u32, 1) << bits;
            const max_dist: u32 = @min(bins / 2, max_sorted_keys);
            assert(bins >= 256 and bins <= max_slots);
            assert(max_dist >= 128 and max_dist <= max_sorted_keys);
            return runPreseededCount(data, bins, bits, max_dist, ds);
        }

        /// Fixed-size entry point preserved for adversarial collision-cluster unit tests.
        pub fn tryLowCardinalitySort(
            comptime slots_count: u32,
            comptime max_distinct: u32,
            data: []T,
            ds: DupScratch,
        ) bool {
            comptime {
                assert(std.math.isPowerOfTwo(slots_count) and slots_count <= max_slots);
                assert(max_distinct <= max_sorted_keys and max_distinct * 2 <= slots_count);
            }
            assert(data.len >= 64 and data.len <= std.math.maxInt(u32));
            const bits: u5 = comptime @intCast(std.math.log2_int(u32, slots_count));
            return runPreseededCount(data, slots_count, bits, max_distinct, ds);
        }

        fn runPreseededCount(
            data: []T,
            bins: u32,
            bits: u5,
            max_distinct: u32,
            ds: DupScratch,
        ) bool {
            assert(bins >= 256 and bins <= max_slots and max_distinct <= max_sorted_keys);
            const keys_t: [*]U = ds.keys_table;
            const counts_t: [*]u32 = ds.counts_table;
            const occupied: [*]u32 = ds.occupied_slots;
            const first_u = Ops.toSortable(data[0]);
            @memset(keys_t[0..bins], first_u);
            @memset(counts_t[0..bins], 0);

            const shift: u6 = @intCast(64 - @as(u32, bits));
            const mask: u32 = bins - 1;
            const first_h: u32 = @intCast(hash64(first_u) >> shift);
            occupied[0] = first_h;
            var distinct: u32 = 1;

            const ok = countPreseededLoop(data.ptr, data.len, keys_t, counts_t, occupied, shift, mask, max_distinct, &distinct);
            if (!ok) return false;
            assert(distinct >= 1 and distinct <= max_distinct);
            emitSortedOccupied(data, keys_t, counts_t, occupied[0..distinct]);
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        fn countPreseededLoop(
            noalias src: [*]const T,
            n: usize,
            noalias keys_t: [*]U,
            noalias counts_t: [*]u32,
            noalias occupied: [*]u32,
            shift: u6,
            mask: u32,
            max_distinct: u32,
            distinct: *u32,
        ) bool {
            assert(n >= 1 and distinct.* == 1);
            for (0..n) |i| {
                const u = Ops.toSortable(src[i]);
                var h: u32 = @intCast(hash64(u) >> shift);
                if (keys_t[h] != u) {
                    @branchHint(.unlikely);
                    h = probeOrInsert(keys_t, counts_t, occupied, mask, max_distinct, distinct, h, u) orelse return false;
                }
                counts_t[h] += 1;
            }
            assert(distinct.* >= 1 and distinct.* <= max_distinct);
            return true;
        }

        fn probeOrInsert(
            keys_t: [*]U,
            counts_t: [*]u32,
            occupied: [*]u32,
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
                occupied[distinct.*] = h;
                distinct.* += 1;
                keys_t[h] = u;
            }
            assert(keys_t[h] == u);
            return h;
        }

        fn emitSortedOccupied(
            data: []T,
            keys_t: [*]const U,
            counts_t: [*]const u32,
            occupied: []u32,
        ) void {
            assert(occupied.len >= 1 and occupied.len <= max_sorted_keys);
            sortOccupiedByKey(occupied, keys_t);
            var out_idx: usize = 0;
            for (occupied) |slot| {
                const c: usize = counts_t[slot];
                assert(c >= 1 and out_idx + c <= data.len);
                const val = Ops.fromSortable(keys_t[slot]);
                @memset(data[out_idx .. out_idx + c], val);
                out_idx += c;
            }
            assert(out_idx == data.len);
        }

        /// Zero-recursion iterative introsort (median-of-3 Hoare + insertion leaves + heapsort guard)
        /// on occupied slot indices (`<= 16K` elements). Eliminates heapsort's random indirect-load misses.
        fn sortOccupiedByKey(occupied: []u32, keys_t: [*]const U) void {
            assert(occupied.len >= 1);
            if (occupied.len <= 1) return;
            const Frame = struct { lo: usize, hi: usize, depth: u8 };
            var stack: [48]Frame = undefined;
            var sp: usize = 1;
            const max_depth: u8 = @intCast(2 * (64 - @clz(occupied.len)));
            stack[0] = .{ .lo = 0, .hi = occupied.len, .depth = max_depth };
            while (sp > 0) {
                sp -= 1;
                const f = stack[sp];
                const len = f.hi - f.lo;
                if (len <= 24) {
                    insertionSortIdx(occupied[f.lo..f.hi], keys_t);
                    continue;
                }
                if (f.depth == 0 or sp + 2 > stack.len) {
                    heapSortIdx(occupied[f.lo..f.hi], keys_t);
                    continue;
                }
                const mid = partitionIdxMedian3(occupied[f.lo..f.hi], keys_t);
                const left_len = mid;
                const right_len = len - mid;
                const next_d = f.depth - 1;
                if (left_len >= right_len) {
                    stack[sp] = .{ .lo = f.lo, .hi = f.lo + mid, .depth = next_d };
                    stack[sp + 1] = .{ .lo = f.lo + mid, .hi = f.hi, .depth = next_d };
                } else {
                    stack[sp] = .{ .lo = f.lo + mid, .hi = f.hi, .depth = next_d };
                    stack[sp + 1] = .{ .lo = f.lo, .hi = f.lo + mid, .depth = next_d };
                }
                sp += 2;
            }
            assert(keys_t[occupied[0]] <= keys_t[occupied[occupied.len - 1]]);
        }

        fn insertionSortIdx(slice: []u32, keys_t: [*]const U) void {
            assert(slice.len >= 1);
            for (1..slice.len) |i| {
                const slot = slice[i];
                const key = keys_t[slot];
                var j = i;
                while (j > 0 and key < keys_t[slice[j - 1]]) : (j -= 1) {
                    slice[j] = slice[j - 1];
                }
                slice[j] = slot;
            }
            assert(keys_t[slice[0]] <= keys_t[slice[slice.len - 1]]);
        }

        /// Branchless BlockQuicksort indirect partition (`arXiv:1604.06697`, B=32):
        /// overlaps indirect `keys_t[slice[k]]` loads in OOO pipeline with zero branch mispredictions.
        fn partitionIdxMedian3(slice: []u32, keys_t: [*]const U) usize {
            assert(slice.len >= 3);
            const a = keys_t[slice[0]];
            const b = keys_t[slice[slice.len / 2]];
            const c = keys_t[slice[slice.len - 1]];
            const pivot = if (a < b) (if (b < c) b else if (a < c) c else a) else (if (a < c) a else if (b < c) c else b);
            const B: usize = 32;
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
                        num_l += @intFromBool(!(keys_t[slice[l + k]] < pivot));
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
                        num_r += @intFromBool(keys_t[slice[rb + k]] < pivot);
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
                while (i < j and keys_t[slice[i]] < pivot) : (i += 1) {}
                while (j > i and !(keys_t[slice[j - 1]] < pivot)) : (j -= 1) {}
                if (i >= j) break;
                j -= 1;
                const tmp = slice[i];
                slice[i] = slice[j];
                slice[j] = tmp;
                i += 1;
            }
            assert(i >= 1 and i < slice.len);
            return i;
        }

        fn heapSortIdx(occupied: []u32, keys_t: [*]const U) void {
            assert(occupied.len >= 2);
            const n = occupied.len;
            var i: usize = n / 2;
            while (i > 0) {
                i -= 1;
                siftDownIdx(occupied, i, n, keys_t);
            }
            var end: usize = n;
            while (end > 1) {
                end -= 1;
                const tmp = occupied[0];
                occupied[0] = occupied[end];
                occupied[end] = tmp;
                siftDownIdx(occupied, 0, end, keys_t);
            }
            assert(keys_t[occupied[0]] <= keys_t[occupied[n - 1]]);
        }

        inline fn siftDownIdx(occupied: []u32, root_in: usize, limit: usize, keys_t: [*]const U) void {
            assert(limit <= occupied.len);
            assert(root_in < limit);
            var root = root_in;
            while (true) {
                const left = root * 2 + 1;
                if (left >= limit) break;
                var best = root;
                if (keys_t[occupied[best]] < keys_t[occupied[left]]) best = left;
                const right = left + 1;
                if (right < limit and keys_t[occupied[best]] < keys_t[occupied[right]]) best = right;
                if (best == root) break;
                const tmp = occupied[root];
                occupied[root] = occupied[best];
                occupied[best] = tmp;
                root = best;
            }
        }
    };
}
