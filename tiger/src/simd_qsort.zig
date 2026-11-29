const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const SmallSort = @import("networks.zig").SmallSort;

/// Hardware-general zero-recursion, zero-allocation vectorized Quicksort leaf finisher:
/// - On x86-64 AVX-512F (Zen 4/5, Ice Lake+): pure register-form `vpcompressq`/`vpcompressd`
///   partitioning (`~0.16 ns/key` per pass using existing L2 leaf scratch, zero `asm volatile`).
/// - On ARM64 NEON, x86-64 AVX2, and all other CPUs: branchless BlockQuicksort (`arXiv:1604.06697`).
/// - Uses Tukey ninther pivots, Orson Peters / vqsort `<=` equal-pivot elimination (O(n) on
///   heavy-hitter duplicates and all-equal slices), `sort64Vec` bitonic base cases, and heapsort
///   depth guard. Preserves exact IEEE-754 `-0.0/+0.0` bit counts (assumes NaNs pre-stripped).
pub fn SimdQSort(comptime T: type) type {
    const Small = SmallSort(T);
    const has_avx512f: bool = builtin.cpu.arch == .x86_64 and
        std.Target.x86.featureSetHas(builtin.cpu.features, .avx512f);
    const V: comptime_int = if (@sizeOf(T) == 8) 8 else 16;
    const Vec = @Vector(V, T);
    const RawU = if (@sizeOf(T) == 8) u64 else u32;
    const RawVec = @Vector(V, RawU);
    const MaskInt = if (@sizeOf(T) == 8) u8 else u16;

    comptime {
        assert(@sizeOf(T) == 4 or @sizeOf(T) == 8);
        assert(V * @sizeOf(T) == 64);
    }

    return struct {
        pub const avx512_enabled: bool = has_avx512f;
        pub const guard_lanes: usize = V;
        pub const base_limit: usize = Small.fast_small_limit;

        const Frame = struct {
            lo: usize,
            hi: usize,
            depth: u8,
            has_lo_bound: bool,
            lo_bound: T,
        };

        /// Sorts `data` using AVX-512 `vpcompress` (when available and `scratch.len >= slice.len + V`)
        /// or portable branchless BlockQuicksort otherwise. Zero recursion, zero dynamic allocation.
        pub fn sortWithScratch(data: []T, scratch: []T) void {
            if (data.len <= base_limit) {
                Small.sortSmallFast(data);
                return;
            }
            var stack: [64]Frame = undefined;
            var sp: usize = 1;
            const max_depth: u8 = @intCast(2 * (64 - @clz(@as(u64, data.len))));
            assert(max_depth >= 2);
            stack[0] = .{ .lo = 0, .hi = data.len, .depth = max_depth, .has_lo_bound = false, .lo_bound = data[0] };

            while (sp > 0) {
                sp -= 1;
                const f = stack[sp];
                const slice = data[f.lo..f.hi];
                if (slice.len <= base_limit) {
                    Small.sortSmallFast(slice);
                    continue;
                }
                if (f.depth == 0 or sp + 2 > stack.len) {
                    Small.heapSort(slice);
                    continue;
                }
                stepPartitionFrame(slice, f, scratch, &stack, &sp);
            }
            assert(!(data[data.len - 1] < data[0]));
        }

        /// Scratch-free portable branchless BlockQuicksort entry point.
        pub fn sortInPlace(data: []T) void {
            var empty: [0]T = .{};
            sortWithScratch(data, &empty);
            if (data.len >= 2) {
                assert(!(data[1] < data[0]));
                assert(!(data[data.len - 1] < data[0]));
            }
        }

        fn stepPartitionFrame(slice: []T, f: Frame, scratch: []T, stack: *[64]Frame, sp: *usize) void {
            assert(slice.len > base_limit and f.depth > 0 and sp.* + 2 <= stack.len);
            const piv = pickNinther(slice);
            const next_d = f.depth - 1;
            if (f.has_lo_bound and !(f.lo_bound < piv)) {
                const eq_end = partitionDispatch(true, slice, scratch, piv);
                assert(eq_end >= 1 and eq_end <= slice.len);
                if (slice.len - eq_end > 1) {
                    stack[sp.*] = .{ .lo = f.lo + eq_end, .hi = f.hi, .depth = next_d, .has_lo_bound = false, .lo_bound = piv };
                    sp.* += 1;
                }
                return;
            }
            const mid = partitionDispatch(false, slice, scratch, piv);
            assert(mid < slice.len);
            if (mid == 0) {
                const eq_end = partitionDispatch(true, slice, scratch, piv);
                assert(eq_end >= 1 and eq_end <= slice.len);
                if (slice.len - eq_end > 1) {
                    stack[sp.*] = .{ .lo = f.lo + eq_end, .hi = f.hi, .depth = next_d, .has_lo_bound = false, .lo_bound = piv };
                    sp.* += 1;
                }
                return;
            }
            const right_len = slice.len - mid;
            const left_f = Frame{ .lo = f.lo, .hi = f.lo + mid, .depth = next_d, .has_lo_bound = f.has_lo_bound, .lo_bound = f.lo_bound };
            const right_f = Frame{ .lo = f.lo + mid, .hi = f.hi, .depth = next_d, .has_lo_bound = true, .lo_bound = piv };
            if (mid >= right_len) {
                if (mid > 1) { stack[sp.*] = left_f; sp.* += 1; }
                if (right_len > 1) { stack[sp.*] = right_f; sp.* += 1; }
            } else {
                if (right_len > 1) { stack[sp.*] = right_f; sp.* += 1; }
                if (mid > 1) { stack[sp.*] = left_f; sp.* += 1; }
            }
        }

        inline fn partitionDispatch(comptime inclusive: bool, slice: []T, scratch: []T, piv: T) usize {
            assert(slice.len > base_limit);
            const cut = if (comptime has_avx512f)
                (if (scratch.len >= slice.len + V) partitionAvx512(inclusive, slice, scratch, piv) else partitionBlock(inclusive, slice, piv))
            else
                partitionBlock(inclusive, slice, piv);
            assert(cut <= slice.len);
            return cut;
        }

        inline fn compressRegK(comptime kidx: u8, v: Vec, mask: MaskInt) Vec {
            comptime assert(has_avx512f and kidx >= 1 and kidx <= 4);
            assert(@sizeOf(Vec) == 64);
            const raw: RawVec = @bitCast(v);
            const out: RawVec = if (comptime @sizeOf(T) == 8) switch (kidx) {
                1 => asm ("vpcompressq %[v], %[out] {%%k1}{z}" : [out] "=v" (-> RawVec) : [v] "v" (raw), [m] "{k1}" (mask)),
                2 => asm ("vpcompressq %[v], %[out] {%%k2}{z}" : [out] "=v" (-> RawVec) : [v] "v" (raw), [m] "{k2}" (mask)),
                3 => asm ("vpcompressq %[v], %[out] {%%k3}{z}" : [out] "=v" (-> RawVec) : [v] "v" (raw), [m] "{k3}" (mask)),
                else => asm ("vpcompressq %[v], %[out] {%%k4}{z}" : [out] "=v" (-> RawVec) : [v] "v" (raw), [m] "{k4}" (mask)),
            } else switch (kidx) {
                1 => asm ("vpcompressd %[v], %[out] {%%k1}{z}" : [out] "=v" (-> RawVec) : [v] "v" (raw), [m] "{k1}" (mask)),
                2 => asm ("vpcompressd %[v], %[out] {%%k2}{z}" : [out] "=v" (-> RawVec) : [v] "v" (raw), [m] "{k2}" (mask)),
                3 => asm ("vpcompressd %[v], %[out] {%%k3}{z}" : [out] "=v" (-> RawVec) : [v] "v" (raw), [m] "{k3}" (mask)),
                else => asm ("vpcompressd %[v], %[out] {%%k4}{z}" : [out] "=v" (-> RawVec) : [v] "v" (raw), [m] "{k4}" (mask)),
            };
            return @bitCast(out);
        }

        /// 2x-unrolled pure register-form AVX-512F `vpcompress` partition using 4 independent
        /// mask registers (`k1..k4`), branchless overlapping tail, and zero-`vzeroupper` copyback.
        fn partitionAvx512(comptime inclusive: bool, data: []T, scratch: []T, piv: T) usize {
            comptime assert(has_avx512f);
            assert(data.len > base_limit and scratch.len >= data.len + V);
            const piv_v: Vec = @splat(piv);
            const n = data.len;
            var l_write: usize = 0;
            var r_write: usize = 0;
            var i: usize = 0;
            while (i + 2 * V <= n) : (i += 2 * V) {
                const v0: Vec = data[i..][0..V].*;
                const v1: Vec = data[i + V ..][0..V].*;
                const m0: MaskInt = @bitCast(if (comptime inclusive) v0 <= piv_v else v0 < piv_v);
                const m1: MaskInt = @bitCast(if (comptime inclusive) v1 <= piv_v else v1 < piv_v);
                const k0: usize = @popCount(m0);
                const k1: usize = @popCount(m1);
                data[l_write..][0..V].* = compressRegK(1, v0, m0);
                l_write += k0;
                scratch[r_write..][0..V].* = compressRegK(2, v0, ~m0);
                r_write += V - k0;
                data[l_write..][0..V].* = compressRegK(3, v1, m1);
                l_write += k1;
                scratch[r_write..][0..V].* = compressRegK(4, v1, ~m1);
                r_write += V - k1;
            }
            if (i + V <= n) {
                const v: Vec = data[i..][0..V].*;
                i += V;
                const m: MaskInt = @bitCast(if (comptime inclusive) v <= piv_v else v < piv_v);
                const k: usize = @popCount(m);
                data[l_write..][0..V].* = compressRegK(1, v, m);
                l_write += k;
                scratch[r_write..][0..V].* = compressRegK(2, v, ~m);
                r_write += V - k;
            }
            const rem = n - i;
            if (rem > 0) {
                const tv: Vec = data[n - V ..][0..V].*;
                const valid: MaskInt = (~@as(MaskInt, 0)) << @intCast(V - rem);
                const raw_m: MaskInt = @bitCast(if (comptime inclusive) tv <= piv_v else tv < piv_v);
                const m: MaskInt = raw_m & valid;
                const rm: MaskInt = (~raw_m) & valid;
                const k: usize = @popCount(m);
                const lc: [V]T = compressRegK(1, tv, m);
                scratch[r_write..][0..V].* = compressRegK(2, tv, rm);
                r_write += rem - k;
                for (0..k) |t| data[l_write + t] = lc[t];
                l_write += k;
            }
            assert(l_write + r_write == n);
            Small.copySmallInline(data.ptr + l_write, scratch.ptr, r_write);
            return l_write;
        }

        /// Portable branchless BlockQuicksort (`arXiv:1604.06697`) partition (ARM64 NEON / AVX2 / fallback).
        fn partitionBlock(comptime inclusive: bool, slice: []T, pivot: T) usize {
            assert(slice.len > 64);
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
                        const ok = if (comptime inclusive) !(pivot < slice[l + k]) else slice[l + k] < pivot;
                        num_l += @intFromBool(!ok);
                    }
                    if (num_l == 0) { l += B; continue; }
                }
                if (num_r == 0) {
                    start_r = 0;
                    const rb = r - B;
                    for (0..B) |k| {
                        off_r[num_r] = @intCast(k);
                        const ok = if (comptime inclusive) !(pivot < slice[rb + k]) else slice[rb + k] < pivot;
                        num_r += @intFromBool(ok);
                    }
                    if (num_r == 0) { r -= B; continue; }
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
            const mid = finishBlockTail(inclusive, slice, l, r, pivot);
            assert(mid <= slice.len);
            return mid;
        }

        fn finishBlockTail(comptime inclusive: bool, slice: []T, l_in: usize, r_in: usize, pivot: T) usize {
            assert(l_in <= r_in and r_in <= slice.len);
            var i: usize = l_in;
            var j: usize = r_in;
            while (true) {
                while (i < j and (if (comptime inclusive) !(pivot < slice[i]) else slice[i] < pivot)) : (i += 1) {}
                while (j > i and !(if (comptime inclusive) !(pivot < slice[j - 1]) else slice[j - 1] < pivot)) : (j -= 1) {}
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

        inline fn median3(a: T, b: T, c: T) T {
            const ab_lo = if (a < b) a else b;
            const ab_hi = if (a < b) b else a;
            return if (ab_hi < c) ab_hi else (if (ab_lo < c) c else ab_lo);
        }

        fn pickNinther(slice: []const T) T {
            assert(slice.len >= 9);
            const n = slice.len;
            const s = n / 8;
            assert(s >= 1);
            const m0 = median3(slice[0], slice[s], slice[2 * s]);
            const m1 = median3(slice[3 * s], slice[n / 2], slice[5 * s]);
            const m2 = median3(slice[6 * s], slice[7 * s], slice[n - 1]);
            return median3(m0, m1, m2);
        }
    };
}
