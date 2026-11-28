const std = @import("std");
const assert = std.debug.assert;

/// Compile-time cache geometry and strict memory budgets for TigerStyle NFS Sort.
/// All scratch capacities are fixed constants derived solely from cache sizes so
/// total auxiliary space is strictly O(1) (hence trivially O(log n)) with zero
/// dynamic allocation during sorting.
pub const CacheGeometry = struct {
    cache_line_bytes: u32,
    l1d_bytes: u32,
    l2_bytes: u32,
    scratch_budget_bytes: u32,

    /// Native Apple M4 Max P-core geometry (128B line, 128KiB L1D, 16MiB shared L2).
    /// Total Workspace (~2.15 MiB) stays strictly below Filip's 2.36 MiB workspace.
    pub const apple_silicon = CacheGeometry{
        .cache_line_bytes = 128,
        .l1d_bytes = 128 * 1024,
        .l2_bytes = 16 * 1024 * 1024,
        .scratch_budget_bytes = 2 * 1024 * 1024,
    };

    /// x86-64 cache-budget proxy matching Filip's bench/results/nfs-classic-r3.md.
    pub const x86_proxy = CacheGeometry{
        .cache_line_bytes = 64,
        .l1d_bytes = 48 * 1024,
        .l2_bytes = 1024 * 1024,
        .scratch_budget_bytes = 1024 * 1024,
    };

    pub fn validate(comptime self: CacheGeometry) void {
        assert(std.math.isPowerOfTwo(self.cache_line_bytes));
        assert(self.cache_line_bytes >= 64);
        assert(self.l1d_bytes >= 32 * 1024);
        assert(self.l2_bytes >= 512 * 1024);
        assert(self.scratch_budget_bytes >= 512 * 1024);
        assert(self.scratch_budget_bytes <= 2 * 1024 * 1024);
    }
};

pub fn DerivedParams(comptime T: type, comptime geom: CacheGeometry) type {
    comptime geom.validate();
    comptime assert(@sizeOf(T) == 4 or @sizeOf(T) == 8);
    comptime assert(geom.cache_line_bytes >= @sizeOf(T));

    return struct {
        pub const key_bytes: u32 = @sizeOf(T);
        pub const cache_line_bytes: u32 = geom.cache_line_bytes;

        /// Block size aligned to cache lines: 2048B on Apple Silicon (256 u64s, halving
        /// Pass 1 block-permutation DTLB jumps!), 512B on x86 proxy (64 u64s).
        pub const block_bytes: u32 = if (geom.cache_line_bytes >= 128)
            16 * geom.cache_line_bytes
        else
            8 * geom.cache_line_bytes;
        pub const block_keys_count: u32 = block_bytes / key_bytes;

        /// Maximum equal-width core buckets (power of two); +2 reserves fused outlier buckets.
        pub const core_buckets_max: u32 = blk: {
            const by_budget = geom.scratch_budget_bytes / block_bytes;
            const capped = @min(by_budget, 1024);
            break :blk std.math.floorPowerOfTwo(u32, capped);
        };
        pub const total_buckets_max: u32 = core_buckets_max + 2;

        /// Shared 2 MiB scratch buffer (262,144 u64s + 64 guard slots on Apple Silicon).
        pub const placement_slots_max: u32 = std.math.floorPowerOfTwo(
            u32,
            geom.scratch_budget_bytes / key_bytes,
        );
        pub const placement_guard_slots: u32 = 64;
        pub const placement_bitmap_words: u32 = (placement_slots_max / 64) + 2;

        /// Max leaf keys handled directly in L2: up to 131,072 u64s (alpha <= 0.50 in 262K slots),
        /// eliminating the 110K and 110M re-partition cliffs while staying inside 2 MiB scratch.
        pub const placement_keys_max: u32 = @min(placement_slots_max / 2, 131_072);
        pub const leaf_keys_max: u32 = placement_keys_max;
        /// Aligned low-half item buffer capacity for digit/histogram leaves (disjoint from upper tables).
        pub const leaf_items_cap: u32 = ((leaf_keys_max + 63) & ~@as(u32, 63));

        pub const scratch_keys_count: u32 = @max(
            total_buckets_max * block_keys_count,
            placement_slots_max + placement_guard_slots,
        );

        /// Counting / 2-pass LSD digit tables (shared in upper half of the 2 MiB scratch region!):
        /// 32,768 bins on Apple Silicon covers up to 30-bit integer spans (1B values).
        pub const count_bins_max: u32 = std.math.floorPowerOfTwo(
            u32,
            @min(geom.l1d_bytes / 4, 8192),
        );
        pub const digit_bins_max: u32 = std.math.floorPowerOfTwo(
            u32,
            @min(geom.l2_bytes / (16 * @sizeOf(u32)), 32_768),
        );

        /// Open-addressed duplicate hash table capacities (backed by ScratchMem union, 0 stack!).
        /// Fast L1D mode uses 4,096 slots (<=1,024 distinct); L2 mode uses 32,768 slots (<=12,288 distinct).
        pub const dup_small_slots: u32 = if (geom.l1d_bytes >= 128 * 1024) 4096 else 2048;
        pub const dup_large_slots: u32 = 32_768;
        pub const dup_large_max_distinct: u32 = 12_288;

        /// Explicit bounded work-stack and leaf-stack capacities (zero recursion, 0 large stack arrays!).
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
            assert(leaf_keys_max >= 16_384);
            assert(work_stack_capacity >= total_buckets_max);
            assert(std.math.isPowerOfTwo(digit_bins_max));
            assert(digit_bins_max >= 8192);
            assert(std.math.isPowerOfTwo(dup_small_slots));
            assert(std.math.isPowerOfTwo(dup_large_slots));
        }
    };
}
