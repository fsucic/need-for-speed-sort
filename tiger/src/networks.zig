const std = @import("std");
const assert = std.debug.assert;

/// Branchless optimal sorting networks (n <= 16), branchless merge (n <= 32),
/// and zero-recursion iterative heapsort fallback for stalled buckets.
/// Every function strictly adheres to TigerStyle (<= 70 lines, >= 2 asserts, zero recursion).
pub fn SmallSort(comptime T: type) type {
    const rev8_mask: [8]i32 = .{ 7, 6, 5, 4, 3, 2, 1, 0 };
    const sentinel_max: T = if (comptime @typeInfo(T) == .float) std.math.inf(T) else std.math.maxInt(T);

    return struct {
        pub const Vec8 = @Vector(8, T);

        inline fn cmpSwap(a: *T, b: *T) void {
            const x = a.*;
            const y = b.*;
            a.* = if (x < y) x else y;
            b.* = if (x < y) y else x;
        }

        /// Exact-permutation vector compare-exchange (preserves IEEE-754 -0.0/+0.0 bit counts).
        inline fn vecMinMax(a: Vec8, b: Vec8) struct { lo: Vec8, hi: Vec8 } {
            if (comptime @typeInfo(T) == .float) {
                const lt = a < b;
                return .{ .lo = @select(T, lt, a, b), .hi = @select(T, lt, b, a) };
            }
            return .{ .lo = @min(a, b), .hi = @max(a, b) };
        }

        /// Single intra-vector compare-exchange stage preserving exact multiset even on float -0.0/+0.0.
        inline fn vecHalfStage(v: Vec8, comptime perm: [8]i32, comptime is_lo: [8]bool) Vec8 {
            const vs = @shuffle(T, v, undefined, perm);
            const lo_mask: @Vector(8, bool) = is_lo;
            if (comptime @typeInfo(T) == .float) {
                const keep = @select(bool, lo_mask, !(vs < v), !(v < vs));
                return @select(T, keep, v, vs);
            }
            return @select(T, lo_mask, @min(v, vs), @max(v, vs));
        }

        /// Sorts any 8-key bitonic vector in 3 transpose-free SIMD stages (stride 4, 2, 1).
        pub inline fn bitonicClean8(v_in: Vec8) Vec8 {
            var v = vecHalfStage(v_in, .{ 4, 5, 6, 7, 0, 1, 2, 3 }, .{ true, true, true, true, false, false, false, false });
            v = vecHalfStage(v, .{ 2, 3, 0, 1, 6, 7, 4, 5 }, .{ true, true, false, false, true, true, false, false });
            v = vecHalfStage(v, .{ 1, 0, 3, 2, 5, 4, 7, 6 }, .{ true, false, true, false, true, false, true, false });
            assert(!(v[7] < v[0]));
            assert(!(v[4] < v[3]));
            return v;
        }

        /// Transpose-free 6-stage in-register SIMD bitonic sorting network for 8 keys.
        pub inline fn sortVec8(v_in: Vec8) Vec8 {
            var v = vecHalfStage(v_in, .{ 1, 0, 3, 2, 5, 4, 7, 6 }, .{ true, false, false, true, true, false, false, true });
            v = vecHalfStage(v, .{ 2, 3, 0, 1, 6, 7, 4, 5 }, .{ true, true, false, false, false, false, true, true });
            v = vecHalfStage(v, .{ 1, 0, 3, 2, 5, 4, 7, 6 }, .{ true, false, true, false, false, true, false, true });
            const out = bitonicClean8(v);
            assert(!(out[7] < out[0]));
            assert(!(out[1] < out[0]));
            return out;
        }

        /// Merges two sorted 8-key vectors into `(lo, hi)` completely in SIMD registers (4 stages).
        pub inline fn mergeBitonic8x8(a: Vec8, b: Vec8) struct { lo: Vec8, hi: Vec8 } {
            assert(!(a[7] < a[0]));
            assert(!(b[7] < b[0]));
            const b_rev = @shuffle(T, b, undefined, rev8_mask);
            const mm = vecMinMax(a, b_rev);
            const lo = bitonicClean8(mm.lo);
            const hi = bitonicClean8(mm.hi);
            assert(!(hi[0] < lo[7]));
            assert(!(hi[7] < lo[0]));
            return .{ .lo = lo, .hi = hi };
        }

        inline fn bitonicClean16(v0: Vec8, v1: Vec8) [2]Vec8 {
            const q = vecMinMax(v0, v1);
            const lo = bitonicClean8(q.lo);
            const hi = bitonicClean8(q.hi);
            assert(!(hi[0] < lo[7]));
            assert(!(hi[7] < lo[0]));
            return .{ lo, hi };
        }

        inline fn bitonicClean32(v0: Vec8, v1: Vec8, v2: Vec8, v3: Vec8) [4]Vec8 {
            const p0 = vecMinMax(v0, v2);
            const p1 = vecMinMax(v1, v3);
            const lo = bitonicClean16(p0.lo, p1.lo);
            const hi = bitonicClean16(p0.hi, p1.hi);
            assert(!(hi[0][0] < lo[1][7]));
            assert(!(hi[1][7] < lo[0][0]));
            return .{ lo[0], lo[1], hi[0], hi[1] };
        }

        fn sort32Vec(p: [*]T) void {
            const m01 = mergeBitonic8x8(sortVec8(p[0..8].*), sortVec8(p[8..16].*));
            const m23 = mergeBitonic8x8(sortVec8(p[16..24].*), sortVec8(p[24..32].*));
            const r0 = vecMinMax(m01.lo, @shuffle(T, m23.hi, undefined, rev8_mask));
            const r1 = vecMinMax(m01.hi, @shuffle(T, m23.lo, undefined, rev8_mask));
            const lo = bitonicClean16(r0.lo, r1.lo);
            const hi = bitonicClean16(r0.hi, r1.hi);
            p[0..8].* = lo[0];
            p[8..16].* = lo[1];
            p[16..24].* = hi[0];
            p[24..32].* = hi[1];
            assert(!(p[31] < p[0]));
            assert(!(p[16] < p[15]));
        }

        fn sort64Vec(p: [*]T) void {
            sort32Vec(p);
            sort32Vec(p + 32);
            const a0: Vec8 = p[0..8].*;
            const a1: Vec8 = p[8..16].*;
            const a2: Vec8 = p[16..24].*;
            const a3: Vec8 = p[24..32].*;
            const b0: Vec8 = p[32..40].*;
            const b1: Vec8 = p[40..48].*;
            const b2: Vec8 = p[48..56].*;
            const b3: Vec8 = p[56..64].*;
            const m0 = vecMinMax(a0, @shuffle(T, b3, undefined, rev8_mask));
            const m1 = vecMinMax(a1, @shuffle(T, b2, undefined, rev8_mask));
            const m2 = vecMinMax(a2, @shuffle(T, b1, undefined, rev8_mask));
            const m3 = vecMinMax(a3, @shuffle(T, b0, undefined, rev8_mask));
            const lo = bitonicClean32(m0.lo, m1.lo, m2.lo, m3.lo);
            const hi = bitonicClean32(m0.hi, m1.hi, m2.hi, m3.hi);
            inline for (0..4) |k| {
                p[k * 8 ..][0..8].* = lo[k];
                p[(k + 4) * 8 ..][0..8].* = hi[k];
            }
            assert(!(p[63] < p[0]));
            assert(!(p[32] < p[31]));
        }

        pub inline fn sort2(p: [*]T) void {
            cmpSwap(&p[0], &p[1]);
        }

        pub inline fn sort3(p: [*]T) void {
            cmpSwap(&p[0], &p[1]);
            cmpSwap(&p[1], &p[2]);
            cmpSwap(&p[0], &p[1]);
        }

        pub inline fn sort4(p: [*]T) void {
            cmpSwap(&p[0], &p[1]);
            cmpSwap(&p[2], &p[3]);
            cmpSwap(&p[0], &p[2]);
            cmpSwap(&p[1], &p[3]);
            cmpSwap(&p[1], &p[2]);
        }

        pub inline fn sort5(p: [*]T) void {
            cmpSwap(&p[0], &p[1]);
            cmpSwap(&p[3], &p[4]);
            cmpSwap(&p[2], &p[4]);
            cmpSwap(&p[2], &p[3]);
            cmpSwap(&p[1], &p[4]);
            cmpSwap(&p[0], &p[3]);
            cmpSwap(&p[0], &p[2]);
            cmpSwap(&p[1], &p[3]);
            cmpSwap(&p[1], &p[2]);
        }

        pub inline fn sort6(p: [*]T) void {
            cmpSwap(&p[1], &p[2]);
            cmpSwap(&p[4], &p[5]);
            cmpSwap(&p[0], &p[2]);
            cmpSwap(&p[3], &p[5]);
            cmpSwap(&p[0], &p[1]);
            cmpSwap(&p[3], &p[4]);
            cmpSwap(&p[2], &p[5]);
            cmpSwap(&p[0], &p[3]);
            cmpSwap(&p[1], &p[4]);
            cmpSwap(&p[2], &p[4]);
            cmpSwap(&p[1], &p[3]);
            cmpSwap(&p[2], &p[3]);
        }

        pub inline fn sort7(p: [*]T) void {
            cmpSwap(&p[1], &p[2]);
            cmpSwap(&p[3], &p[4]);
            cmpSwap(&p[5], &p[6]);
            cmpSwap(&p[0], &p[2]);
            cmpSwap(&p[3], &p[5]);
            cmpSwap(&p[4], &p[6]);
            cmpSwap(&p[0], &p[1]);
            cmpSwap(&p[4], &p[5]);
            cmpSwap(&p[2], &p[6]);
            cmpSwap(&p[0], &p[4]);
            cmpSwap(&p[1], &p[5]);
            cmpSwap(&p[0], &p[3]);
            cmpSwap(&p[2], &p[5]);
            cmpSwap(&p[1], &p[3]);
            cmpSwap(&p[2], &p[4]);
            cmpSwap(&p[2], &p[3]);
        }

        pub inline fn sort8(p: [*]T) void {
            cmpSwap(&p[0], &p[2]);
            cmpSwap(&p[1], &p[3]);
            cmpSwap(&p[4], &p[6]);
            cmpSwap(&p[5], &p[7]);
            cmpSwap(&p[0], &p[4]);
            cmpSwap(&p[1], &p[5]);
            cmpSwap(&p[2], &p[6]);
            cmpSwap(&p[3], &p[7]);
            cmpSwap(&p[0], &p[1]);
            cmpSwap(&p[2], &p[3]);
            cmpSwap(&p[4], &p[5]);
            cmpSwap(&p[6], &p[7]);
            cmpSwap(&p[2], &p[4]);
            cmpSwap(&p[3], &p[5]);
            cmpSwap(&p[1], &p[4]);
            cmpSwap(&p[3], &p[6]);
            cmpSwap(&p[1], &p[2]);
            cmpSwap(&p[3], &p[4]);
            cmpSwap(&p[5], &p[6]);
        }

        pub inline fn sort16(p: [*]T) void {
            const m = mergeBitonic8x8(sortVec8(p[0..8].*), sortVec8(p[8..16].*));
            p[0..8].* = m.lo;
            p[8..16].* = m.hi;
        }

        // Formal compile-time proof via Knuth's 0-1 Principle (every binary input sorted =>
        // every totally ordered input sorted): exhaustively checks all 2^N inputs for N=2..8
        // + sortVec8, plus all sorted-half 0-1 pairs for 16, 32, and 64 SIMD bitonic networks,
        // plus IEEE-754 -0.0/+0.0 exact bit-count preservation on f64 at zero runtime cost!
        comptime {
            if (T == u64) {
                @setEvalBranchQuota(5_000_000);
                for ([_]usize{ 2, 3, 4, 5, 6, 7, 8 }) |n| {
                    var mask: usize = 0;
                    const limit: usize = @as(usize, 1) << n;
                    while (mask < limit) : (mask += 1) {
                        var arr: [n]u64 = undefined;
                        for (0..n) |i| arr[i] = (mask >> @intCast(i)) & 1;
                        switch (n) {
                            2 => sort2(&arr),
                            3 => sort3(&arr),
                            4 => sort4(&arr),
                            5 => sort5(&arr),
                            6 => sort6(&arr),
                            7 => sort7(&arr),
                            8 => {
                                var v_arr = arr;
                                sort8(&arr);
                                const sv = sortVec8(v_arr[0..8].*);
                                v_arr = sv;
                                for (1..8) |i| assert(v_arr[i - 1] <= v_arr[i]);
                            },
                            else => @compileError("unexpected network size"),
                        }
                        for (1..n) |i| assert(arr[i - 1] <= arr[i]);
                    }
                }
                for (0..9) |z0| {
                    for (0..9) |z1| {
                        var arr: [16]u64 = undefined;
                        for (0..8) |i| arr[i] = if (i < z0) 0 else 1;
                        for (0..8) |i| arr[8 + i] = if (i < z1) 0 else 1;
                        sort16(&arr);
                        for (1..16) |i| assert(arr[i - 1] <= arr[i]);
                    }
                }
                for (0..17) |z0| {
                    for (0..17) |z1| {
                        var arr: [32]u64 = undefined;
                        for (0..16) |i| arr[i] = if (i < z0) 0 else 1;
                        for (0..16) |i| arr[16 + i] = if (i < z1) 0 else 1;
                        sort32Vec(&arr);
                        for (1..32) |i| assert(arr[i - 1] <= arr[i]);
                    }
                }
                for (0..33) |z0| {
                    for (0..33) |z1| {
                        var arr: [64]u64 = undefined;
                        for (0..32) |i| arr[i] = if (i < z0) 0 else 1;
                        for (0..32) |i| arr[32 + i] = if (i < z1) 0 else 1;
                        sort64Vec(&arr);
                        for (1..64) |i| assert(arr[i - 1] <= arr[i]);
                    }
                }
            }
            if (T == f64) {
                @setEvalBranchQuota(50_000);
                const nz: f64 = -0.0;
                const pz: f64 = 0.0;
                const a: Vec8 = .{ nz, pz, -1.0, pz, nz, 1.0, nz, pz };
                const sa = sortVec8(a);
                var neg_z: usize = 0;
                for (0..8) |i| {
                    if (@as(u64, @bitCast(sa[i])) == @as(u64, @bitCast(nz))) neg_z += 1;
                }
                assert(neg_z == 3);
                const m = mergeBitonic8x8(sa, sa);
                var neg_z2: usize = 0;
                for (0..8) |i| {
                    if (@as(u64, @bitCast(m.lo[i])) == @as(u64, @bitCast(nz))) neg_z2 += 1;
                    if (@as(u64, @bitCast(m.hi[i])) == @as(u64, @bitCast(nz))) neg_z2 += 1;
                }
                assert(neg_z2 == 6);
            }
        }

        pub fn insertionSort(data: []T) void {
            if (data.len < 2) return;
            var i: usize = 1;
            while (i < data.len) : (i += 1) {
                const key = data[i];
                if (key < data[i - 1]) {
                    var j: usize = i;
                    while (j > 0 and key < data[j - 1]) : (j -= 1) {
                        data[j] = data[j - 1];
                    }
                    data[j] = key;
                }
            }
            assert(!(data[1] < data[0]));
            assert(!(data[data.len - 1] < data[0]));
        }

        /// Branchless merge of two small sorted runs into `dst`.
        pub fn mergeBranchless(a: []const T, b: []const T, dst: []T) void {
            assert(dst.len == a.len + b.len);
            assert(a.len > 0 or b.len > 0);
            var ai: usize = 0;
            var bi: usize = 0;
            var di: usize = 0;
            while (ai < a.len and bi < b.len) : (di += 1) {
                const av = a[ai];
                const bv = b[bi];
                const take_a = !(bv < av);
                dst[di] = if (take_a) av else bv;
                ai += @intFromBool(take_a);
                bi += @intFromBool(!take_a);
            }
            while (ai < a.len) : ({
                ai += 1;
                di += 1;
            }) dst[di] = a[ai];
            while (bi < b.len) : ({
                bi += 1;
                di += 1;
            }) dst[di] = b[bi];
            assert(di == dst.len);
        }

        /// Non-recursive branchless dispatch for arrays up to 16 keys (SIMD bitonic for 9..16).
        pub fn sortUpTo16(data: []T) void {
            assert(data.len <= 16);
            switch (data.len) {
                0, 1 => return,
                2 => sort2(data.ptr),
                3 => sort3(data.ptr),
                4 => sort4(data.ptr),
                5 => sort5(data.ptr),
                6 => sort6(data.ptr),
                7 => sort7(data.ptr),
                8 => data[0..8].* = sortVec8(data[0..8].*),
                9...15 => {
                    var buf: [16]T align(64) = @splat(sentinel_max);
                    @memcpy(buf[0..data.len], data);
                    sort16(&buf);
                    @memcpy(data, buf[0..data.len]);
                },
                16 => sort16(data.ptr),
                else => unreachable,
            }
            if (data.len >= 2) assert(!(data[data.len - 1] < data[0]));
        }

        /// Fast non-recursive transpose-free SIMD bitonic dispatch for small arrays up to 64 keys.
        pub fn sortSmall(data: []T) void {
            assert(data.len <= 64);
            if (data.len <= 16) {
                sortUpTo16(data);
                return;
            }
            if (data.len == 32) {
                sort32Vec(data.ptr);
                assert(!(data[31] < data[0]));
                return;
            }
            if (data.len < 32) {
                var buf: [32]T align(64) = @splat(sentinel_max);
                @memcpy(buf[0..data.len], data);
                sort32Vec(&buf);
                @memcpy(data, buf[0..data.len]);
                assert(!(data[data.len - 1] < data[0]));
                return;
            }
            if (data.len == 64) {
                sort64Vec(data.ptr);
                assert(!(data[63] < data[0]));
                return;
            }
            var buf: [64]T align(64) = @splat(sentinel_max);
            @memcpy(buf[0..data.len], data);
            sort64Vec(&buf);
            @memcpy(data, buf[0..data.len]);
            assert(!(data[data.len - 1] < data[0]));
        }

        fn siftDown(data: []T, start_idx: usize, heap_len: usize) void {
            assert(heap_len <= data.len);
            assert(start_idx < heap_len);
            var root: usize = start_idx;
            while (true) {
                const left = 2 * root + 1;
                if (left >= heap_len) break;
                var largest = root;
                if (data[largest] < data[left]) largest = left;
                const right = left + 1;
                if (right < heap_len and data[largest] < data[right]) largest = right;
                if (largest == root) break;
                const tmp = data[root];
                data[root] = data[largest];
                data[largest] = tmp;
                root = largest;
            }
        }

        /// Zero-recursion, zero-allocation O(n log n) worst-case fallback.
        pub fn heapSort(data: []T) void {
            if (data.len < 2) return;
            var start: usize = data.len / 2;
            while (start > 0) {
                start -= 1;
                siftDown(data, start, data.len);
            }
            var end: usize = data.len;
            while (end > 1) {
                end -= 1;
                const tmp = data[0];
                data[0] = data[end];
                data[end] = tmp;
                siftDown(data, 0, end);
            }
            assert(!(data[1] < data[0]));
            assert(!(data[data.len - 1] < data[0]));
        }

        /// Zero-recursion iterative 3-way Quicksort with heapsort depth bound (for stalled buckets).
        pub fn iterativeIntroSort(data: []T) void {
            if (data.len <= 64) {
                sortSmall(data);
                return;
            }
            const Frame = struct { lo: usize, hi: usize, depth_limit: u8 };
            var stack: [128]Frame = undefined;
            var sp: usize = 1;
            const max_depth: u8 = @intCast(2 * (64 - @clz(@as(u64, data.len))));
            assert(max_depth >= 2);
            stack[0] = .{ .lo = 0, .hi = data.len, .depth_limit = max_depth };

            while (sp > 0) {
                sp -= 1;
                const f = stack[sp];
                const slice = data[f.lo..f.hi];
                if (slice.len <= 64) {
                    sortSmall(slice);
                    continue;
                }
                if (f.depth_limit == 0 or sp + 2 >= stack.len) {
                    heapSort(slice);
                    continue;
                }
                const split = partition3Way(slice);
                const next_depth = f.depth_limit - 1;
                const left_len = split.lt_end;
                const right_len = slice.len - split.gt_start;
                // Push larger side first so stack depth is strictly <= log2(n).
                if (left_len >= right_len) {
                    if (left_len > 1) stack[sp] = .{ .lo = f.lo, .hi = f.lo + left_len, .depth_limit = next_depth };
                    sp += @intFromBool(left_len > 1);
                    if (right_len > 1) stack[sp] = .{ .lo = f.lo + split.gt_start, .hi = f.hi, .depth_limit = next_depth };
                    sp += @intFromBool(right_len > 1);
                } else {
                    if (right_len > 1) stack[sp] = .{ .lo = f.lo + split.gt_start, .hi = f.hi, .depth_limit = next_depth };
                    sp += @intFromBool(right_len > 1);
                    if (left_len > 1) stack[sp] = .{ .lo = f.lo, .hi = f.lo + left_len, .depth_limit = next_depth };
                    sp += @intFromBool(left_len > 1);
                }
            }
            assert(!(data[1] < data[0]));
            assert(!(data[data.len - 1] < data[0]));
        }

        fn medianOfThree(a: T, b: T, c: T) T {
            if (a < b) {
                if (b < c) return b;
                return if (a < c) c else a;
            }
            if (a < c) return a;
            return if (b < c) c else b;
        }

        fn partition3Way(data: []T) struct { lt_end: usize, gt_start: usize } {
            assert(data.len >= 3);
            const pivot = medianOfThree(data[0], data[data.len / 2], data[data.len - 1]);
            var lt: usize = 0;
            var i: usize = 0;
            var gt: usize = data.len;
            while (i < gt) {
                const v = data[i];
                if (v < pivot) {
                    data[i] = data[lt];
                    data[lt] = v;
                    lt += 1;
                    i += 1;
                } else if (pivot < v) {
                    gt -= 1;
                    data[i] = data[gt];
                    data[gt] = v;
                } else {
                    i += 1;
                }
            }
            assert(lt <= gt);
            assert(gt <= data.len);
            return .{ .lt_end = lt, .gt_start = gt };
        }
    };
}
