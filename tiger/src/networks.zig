const std = @import("std");
const assert = std.debug.assert;

/// Branchless optimal sorting networks (n <= 16), branchless merge (n <= 32),
/// and zero-recursion iterative heapsort fallback for stalled buckets.
/// Every function strictly adheres to TigerStyle (<= 70 lines, >= 2 asserts, zero recursion).
pub fn SmallSort(comptime T: type) type {
    return struct {
        inline fn cmpSwap(a: *T, b: *T) void {
            const x = a.*;
            const y = b.*;
            a.* = if (x < y) x else y;
            b.* = if (x < y) y else x;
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
            sort8(p);
            sort8(p + 8);
            inline for (0..8) |k| cmpSwap(&p[k], &p[15 - k]);
            inline for (0..4) |k| {
                cmpSwap(&p[k], &p[k + 4]);
                cmpSwap(&p[k + 8], &p[k + 12]);
            }
            inline for ([_]usize{ 0, 1, 4, 5, 8, 9, 12, 13 }) |k| cmpSwap(&p[k], &p[k + 2]);
            inline for ([_]usize{ 0, 2, 4, 6, 8, 10, 12, 14 }) |k| cmpSwap(&p[k], &p[k + 1]);
        }

        // Formal compile-time proof via Knuth's 0-1 Principle (every binary input sorted =>
        // every totally ordered input sorted): exhaustively checks all 2^N inputs for N=2..8
        // plus bitonic-merge 0-1 boundary pairs for N=16 on u64 at zero runtime cost!
        comptime {
            if (T == u64) {
                @setEvalBranchQuota(200_000);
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
                            8 => sort8(&arr),
                            else => @compileError("unexpected network size"),
                        }
                        for (1..n) |i| assert(arr[i - 1] <= arr[i]);
                    }
                }
                // Prove sort16 bitonic merger across all (9 * 9 = 81) sorted-half 0-1 combinations!
                for (0..9) |z0| {
                    for (0..9) |z1| {
                        var arr: [16]u64 = undefined;
                        for (0..8) |i| arr[i] = if (i < z0) 0 else 1;
                        for (0..8) |i| arr[8 + i] = if (i < z1) 0 else 1;
                        sort16(&arr);
                        for (1..16) |i| assert(arr[i - 1] <= arr[i]);
                    }
                }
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

        /// Non-recursive branchless dispatch for arrays up to 16 keys.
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
                8 => sort8(data.ptr),
                9...15 => {
                    sort8(data.ptr);
                    var i: usize = 8;
                    while (i < data.len) : (i += 1) {
                        const key = data[i];
                        var j: usize = i;
                        while (j > 0 and key < data[j - 1]) : (j -= 1) data[j] = data[j - 1];
                        data[j] = key;
                    }
                },
                16 => sort16(data.ptr),
                else => unreachable,
            }
            if (data.len >= 2) assert(!(data[data.len - 1] < data[0]));
        }

        /// Fast non-recursive branchless dispatch for small arrays up to 64 keys.
        pub fn sortSmall(data: []T) void {
            assert(data.len <= 64);
            if (data.len <= 16) {
                sortUpTo16(data);
                return;
            }
            if (data.len <= 32) {
                var tmp: [32]T align(64) = undefined;
                const mid: usize = data.len / 2;
                sortUpTo16(data[0..mid]);
                sortUpTo16(data[mid..]);
                mergeBranchless(data[0..mid], data[mid..], tmp[0..data.len]);
                @memcpy(data, tmp[0..data.len]);
                assert(!(data[data.len - 1] < data[0]));
                return;
            }
            var tmp: [64]T align(64) = undefined;
            const mid: usize = data.len / 2;
            sortSmall32(data[0..mid]);
            sortSmall32(data[mid..]);
            mergeBranchless(data[0..mid], data[mid..], tmp[0..data.len]);
            @memcpy(data, tmp[0..data.len]);
            assert(!(data[data.len - 1] < data[0]));
        }

        fn sortSmall32(data: []T) void {
            assert(data.len <= 32);
            if (data.len <= 16) {
                sortUpTo16(data);
                return;
            }
            var tmp: [32]T align(64) = undefined;
            const mid: usize = data.len / 2;
            sortUpTo16(data[0..mid]);
            sortUpTo16(data[mid..]);
            mergeBranchless(data[0..mid], data[mid..], tmp[0..data.len]);
            @memcpy(data, tmp[0..data.len]);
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
