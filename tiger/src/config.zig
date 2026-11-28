const std = @import("std");
const assert = std.debug.assert;

/// Compile-time cache geometry and strict sub-896 KiB memory budgets for TigerStyle NFS Sort.
/// All scratch capacities are fixed constants derived solely from cache sizes so total
/// auxiliary space is strictly O(1) (<= 896 KiB) with zero dynamic allocation during sorting.
pub const CacheGeometry = struct {
    cache_line_bytes: u32,
    l1d_bytes: u32,
    l2_bytes: u32,
    scratch_budget_bytes: u32,

    /// Compact portable geometry (<= 896 KiB total Workspace, 512 KiB L2-hot scratch union).
    /// Fits completely inside AMD Zen 5's 1 MiB private L2 and Apple Silicon's shared L2.
    pub const apple_silicon = CacheGeometry{
        .cache_line_bytes = 64,
        .l1d_bytes = 48 * 1024,
        .l2_bytes = 1024 * 1024,
        .scratch_budget_bytes = 512 * 1024,
    };

    /// Compact x86-64 geometry matching the <= 896 KiB cross-architecture cap.
    pub const x86_proxy = CacheGeometry{
        .cache_line_bytes = 64,
        .l1d_bytes = 48 * 1024,
        .l2_bytes = 1024 * 1024,
        .scratch_budget_bytes = 512 * 1024,
    };

    pub fn validate(comptime self: CacheGeometry) void {
        assert(std.math.isPowerOfTwo(self.cache_line_bytes));
        assert(self.cache_line_bytes >= 64);
        assert(self.l1d_bytes >= 32 * 1024);
        assert(self.l2_bytes >= 512 * 1024);
        assert(self.scratch_budget_bytes >= 256 * 1024);
        assert(self.scratch_budget_bytes <= 768 * 1024);
    }
};

pub fn DerivedParams(comptime T: type, comptime geom: CacheGeometry) type {
    comptime geom.validate();
    comptime assert(@sizeOf(T) == 4 or @sizeOf(T) == 8);
    comptime assert(geom.cache_line_bytes >= @sizeOf(T));

    return struct {
        pub const key_bytes: u32 = @sizeOf(T);
        pub const cache_line_bytes: u32 = geom.cache_line_bytes;

        /// Block size aligned to cache lines: 512 B (64 u64s / 128 u32s) gives 1024 buckets in 512 KiB.
        pub const block_bytes: u32 = 8 * geom.cache_line_bytes;
        pub const block_keys_count: u32 = block_bytes / key_bytes;

        /// Maximum equal-width core buckets (power of two); +2 reserves fused outlier buckets.
        pub const core_buckets_max: u32 = blk: {
            const by_budget = geom.scratch_budget_bytes / block_bytes;
            const capped = @min(by_budget, 1024);
            break :blk std.math.floorPowerOfTwo(u32, capped);
        };
        pub const total_buckets_max: u32 = core_buckets_max + 2;

        /// Shared 512 KiB placement table (65,536 u64s / 131,072 u32s) + guard + overflow spill.
        pub const placement_slots_max: u32 = std.math.floorPowerOfTwo(
            u32,
            geom.scratch_budget_bytes / key_bytes,
        );
        pub const placement_guard_slots: u32 = 64;
        pub const placement_overflow_max: u32 = placement_slots_max / 32;
        pub const placement_bitmap_words: u32 = (placement_slots_max / 64) + 2;

        /// Max leaf keys handled directly in L2: 32,768 u64s or 65,472 u32s (always fits in u16 histograms).
        pub const placement_keys_max: u32 = @min(placement_slots_max / 2, 65_472);
        pub const leaf_keys_max: u32 = placement_keys_max;
        /// Aligned low-half item buffer capacity for digit/histogram leaves (disjoint from upper tables).
        pub const leaf_items_cap: u32 = ((leaf_keys_max + 63) & ~@as(u32, 63));

        pub const scratch_keys_count: u32 = @max(
            total_buckets_max * block_keys_count,
            placement_slots_max + placement_guard_slots + placement_overflow_max,
        );

        /// Phase-exclusive run-merge buffer overlaid over general workspace (832 KiB <= 896 KiB cap):
        /// holds >= 106,496 u64s so `tail10 1M` (100K tail) merges in one pass with zero rotations!
        pub const run_merge_bytes: u32 = 832 * 1024;
        pub const run_merge_keys: u32 = run_merge_bytes / key_bytes;

        /// Counting / 2-pass LSD u16 digit tables (shared inside 528 KiB ScratchMem union):
        /// 32,768 bins covers up to 30-bit integer spans (1B values) in just 128 KiB!
        pub const count_bins_max: u32 = 8192;
        pub const digit_bins_max: u32 = 32_768;

        /// Open-addressed duplicate hash table capacities (backed by ScratchMem union, u32 counts, 448 KiB).
        pub const dup_large_slots: u32 = 32_768;
        pub const dup_large_max_distinct: u32 = 16_384;

        /// Explicit bounded work-stack and leaf-stack capacities (zero recursion, < 4 KiB call stack).
        pub const work_stack_capacity: u32 = 1280;
        pub const leaf_stack_capacity: u32 = 1024;
        pub const stagnant_passes_max: u32 = 2;

        /// Canary guard word count flanking scratch arrays in ReleaseSafe.
        pub const canary_words_count: u32 = 16;
        pub const canary_magic_u64: u64 = 0xD15E_A5ED_CAFE_BABE;

        comptime {
            assert(std.math.isPowerOfTwo(block_keys_count));
            assert(block_keys_count >= 32);
            assert(std.math.isPowerOfTwo(core_buckets_max));
            assert(core_buckets_max >= 256);
            assert(std.math.isPowerOfTwo(placement_slots_max));
            assert(placement_slots_max >= 65_536);
            assert(leaf_keys_max >= 16_384 and leaf_keys_max <= 65_472);
            assert(work_stack_capacity >= total_buckets_max);
            assert(std.math.isPowerOfTwo(digit_bins_max));
            assert(digit_bins_max >= 8192);
            assert(std.math.isPowerOfTwo(dup_large_slots));
        }
    };
}
