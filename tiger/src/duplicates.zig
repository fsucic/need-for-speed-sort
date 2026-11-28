const std = @import("std");
const assert = std.debug.assert;
const KeyOps = @import("keys.zig").KeyOps;
const SmallSort = @import("networks.zig").SmallSort;

/// Zero-stack, workspace-backed open-addressed hash-counting sort with probe-work budget.
/// Supports two comptime-parameterized tiers inside the shared `ScratchMem` union:
/// - L1D tier (4,096 slots, <= 1,024 distinct): catches fewunique/dup300/dup1000 at ~0.9-1.6 ns/key.
/// - L2 tier (32,768 slots, <= 12,288 distinct): catches dup10000 in 1 pass at ~1.8 ns/key.
/// XOR-shift mixing + strict total probe budget guarantee O(n) worst-case even against
/// adversarial hash-collision clusters, leaving `data` untouched on bailout.
pub fn DuplicateOps(comptime T: type, comptime max_slots: u32, comptime max_sorted_keys: u32) type {
    const Ops = KeyOps(T);
    const U = Ops.Unsigned;
    const SmallU = SmallSort(U);

    comptime {
        assert(std.math.isPowerOfTwo(max_slots));
        assert(max_slots >= 2048);
        assert(max_sorted_keys * 2 < max_slots);
    }

    return struct {
        pub const DupScratch = struct {
            keys_table: *[max_slots]U,
            counts_table: *[max_slots]u64,
            sorted_keys: *[max_sorted_keys]U,
        };

        inline fn hashSlot(comptime slots_count: u32, u: U) u32 {
            const slot_bits: u32 = comptime @intCast(std.math.log2_int(u32, slots_count));
            if (comptime @sizeOf(U) == 8) {
                const shift: u6 = comptime @intCast(64 - slot_bits);
                const mixed = u ^ (u >> 33);
                return @intCast((mixed *% 0x9E37_79B9_7F4A_7C15) >> shift);
            } else {
                const shift: u5 = comptime @intCast(32 - slot_bits);
                const mixed = u ^ (u >> 16);
                return @intCast((mixed *% 0x9E37_79B1) >> shift);
            }
        }

        /// Single-pass 4x-unrolled hash-counting sort backed by `ds` (0 stack arrays!).
        /// Never mutates `data` unless all keys fit within `max_distinct` and within probe budget.
        pub fn tryLowCardinalitySort(
            comptime slots_count: u32,
            comptime max_distinct: u32,
            data: []T,
            ds: DupScratch,
        ) bool {
            comptime {
                assert(std.math.isPowerOfTwo(slots_count));
                assert(slots_count <= max_slots);
                assert(max_distinct <= max_sorted_keys);
                assert(max_distinct * 2 < slots_count);
            }
            assert(data.len >= 64);
            const keys_t = ds.keys_table[0..slots_count];
            const counts_t = ds.counts_table[0..slots_count];
            @memset(counts_t, 0);

            var distinct_count: u32 = 0;
            var total_probes: usize = 0;
            const probe_budget: usize = data.len * 8 + 4096;

            var i: usize = 0;
            while (i + 4 <= data.len) : (i += 4) {
                const k0 = Ops.toSortable(data[i]);
                const k1 = Ops.toSortable(data[i + 1]);
                const k2 = Ops.toSortable(data[i + 2]);
                const k3 = Ops.toSortable(data[i + 3]);
                if (!insertOne(slots_count, max_distinct, keys_t, counts_t, &distinct_count, &total_probes, probe_budget, k0)) return false;
                if (!insertOne(slots_count, max_distinct, keys_t, counts_t, &distinct_count, &total_probes, probe_budget, k1)) return false;
                if (!insertOne(slots_count, max_distinct, keys_t, counts_t, &distinct_count, &total_probes, probe_budget, k2)) return false;
                if (!insertOne(slots_count, max_distinct, keys_t, counts_t, &distinct_count, &total_probes, probe_budget, k3)) return false;
            }
            while (i < data.len) : (i += 1) {
                const k = Ops.toSortable(data[i]);
                if (!insertOne(slots_count, max_distinct, keys_t, counts_t, &distinct_count, &total_probes, probe_budget, k)) return false;
            }
            assert(distinct_count >= 1 and distinct_count <= max_distinct);
            emitSortedCounts(slots_count, data, keys_t, counts_t, ds.sorted_keys[0..distinct_count]);
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        inline fn insertOne(
            comptime slots_count: u32,
            comptime max_distinct: u32,
            keys_t: []U,
            counts_t: []u64,
            distinct_count: *u32,
            total_probes: *usize,
            probe_budget: usize,
            u: U,
        ) bool {
            assert(distinct_count.* <= max_distinct);
            const mask: u32 = slots_count - 1;
            var slot = hashSlot(slots_count, u);
            var probes: u32 = 0;
            // Bounded by `slots_count`; since load <= max_distinct < slots_count / 2, an empty slot always exists.
            while (probes < slots_count) : (probes += 1) {
                const c = counts_t[slot];
                if (c == 0) {
                    if (distinct_count.* == max_distinct) return false;
                    keys_t[slot] = u;
                    counts_t[slot] = 1;
                    distinct_count.* += 1;
                    total_probes.* += probes + 1;
                    return total_probes.* <= probe_budget;
                }
                if (keys_t[slot] == u) {
                    counts_t[slot] = c + 1;
                    total_probes.* += probes + 1;
                    return total_probes.* <= probe_budget;
                }
                slot = (slot + 1) & mask;
            }
            return false;
        }

        fn emitSortedCounts(
            comptime slots_count: u32,
            data: []T,
            keys_t: []const U,
            counts_t: []const u64,
            sorted_keys: []U,
        ) void {
            assert(sorted_keys.len >= 1 and sorted_keys.len < slots_count);
            var filled: usize = 0;
            for (0..slots_count) |slot| {
                if (counts_t[slot] > 0) {
                    sorted_keys[filled] = keys_t[slot];
                    filled += 1;
                }
            }
            assert(filled == sorted_keys.len);
            SmallU.iterativeIntroSort(sorted_keys);

            var out_idx: usize = 0;
            for (sorted_keys) |u| {
                const cnt = lookupCount(slots_count, keys_t, counts_t, u);
                const val = Ops.fromSortable(u);
                const count_usize: usize = @intCast(cnt);
                assert(out_idx + count_usize <= data.len);
                @memset(data[out_idx .. out_idx + count_usize], val);
                out_idx += count_usize;
            }
            assert(out_idx == data.len);
        }

        fn lookupCount(
            comptime slots_count: u32,
            keys_t: []const U,
            counts_t: []const u64,
            u: U,
        ) u64 {
            assert(keys_t.len == slots_count and counts_t.len == slots_count);
            const mask: u32 = slots_count - 1;
            var slot = hashSlot(slots_count, u);
            var probes: u32 = 0;
            while (probes < slots_count) : (probes += 1) {
                assert(counts_t[slot] > 0);
                if (keys_t[slot] == u) return counts_t[slot];
                slot = (slot + 1) & mask;
            }
            unreachable; // Proven unreachable: `u` was collected from a non-zero slot in `keys_t`.
        }
    };
}
