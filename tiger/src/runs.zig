const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const keys = @import("keys.zig");
const SmallSort = @import("networks.zig").SmallSort;

/// Zero-recursion, zero-allocation SIMD natural-run detector (native NEON 128-bit / AVX2 256-bit / AVX-512 512-bit),
/// galloping/branchy merger, and spike-resilient Cook-Kim near-sorted extractor.
pub fn RunOps(comptime T: type) type {
    const Small = SmallSort(T);
    const min_vec: comptime_int = 16 / @sizeOf(T);
    const max_vec: comptime_int = 64 / @sizeOf(T);
    const VecLen: comptime_int = blk: {
        if (std.simd.suggestVectorLength(T)) |suggested| {
            break :blk @min(@max(suggested, min_vec), max_vec);
        }
        break :blk min_vec;
    };
    const Vec = @Vector(VecLen, T);
    const MaskVec = @Vector(VecLen, bool);

    return struct {
        const max_runs_count: u32 = 4;

        fn upperBound(slice: []const T, value: T) usize {
            var lo: usize = 0;
            var hi: usize = slice.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (!(value < slice[mid])) lo = mid + 1 else hi = mid;
            }
            assert(lo == hi and lo <= slice.len);
            if (lo < slice.len) assert(value < slice[lo]);
            return lo;
        }

        fn lowerBound(slice: []const T, value: T) usize {
            var lo: usize = 0;
            var hi: usize = slice.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (slice[mid] < value) lo = mid + 1 else hi = mid;
            }
            assert(lo == hi and lo <= slice.len);
            if (lo < slice.len) assert(!(slice[lo] < value));
            return lo;
        }

        fn gallopForward(comptime strict: bool, slice: []const T, value: T) usize {
            assert(slice.len > 0);
            var step: usize = 1;
            var lo: usize = 0;
            while (step < slice.len) {
                const cmp = if (comptime strict) !(value < slice[step]) else slice[step] < value;
                if (!cmp) break;
                lo = step;
                step = (step << 1) + 1;
            }
            const hi = @min(step, slice.len);
            assert(lo <= hi);
            const sub = if (comptime strict) upperBound(slice[lo..hi], value) else lowerBound(slice[lo..hi], value);
            assert(lo + sub <= slice.len);
            return lo + sub;
        }

        fn gallopBackward(slice: []const T, value: T) usize {
            assert(slice.len > 0);
            const len = slice.len;
            var step: usize = 1;
            var prev: usize = 0;
            while (step < len and value < slice[len - 1 - step]) {
                prev = step;
                step = (step << 1) + 1;
            }
            const hi_idx = len - prev;
            const lo_idx = len - @min(step, len);
            assert(lo_idx <= hi_idx);
            const idx = lo_idx + upperBound(slice[lo_idx..hi_idx], value);
            assert(idx <= len);
            return len - idx;
        }

        /// SIMD-accelerated in-place slice reversal (128-bit NEON vector lane swaps).
        pub fn reverseSlice(slice: []T) void {
            if (slice.len < 2) return;
            var lo: usize = 0;
            var hi: usize = slice.len;
            const rev_mask = comptime blk: {
                var m: [VecLen]i32 = undefined;
                for (0..VecLen) |k| m[k] = @intCast(VecLen - 1 - k);
                break :blk m;
            };
            while (hi - lo >= 2 * VecLen) {
                hi -= VecLen;
                const v_lo: Vec = slice[lo..][0..VecLen].*;
                const v_hi: Vec = slice[hi..][0..VecLen].*;
                slice[lo..][0..VecLen].* = @shuffle(T, v_hi, undefined, rev_mask);
                slice[hi..][0..VecLen].* = @shuffle(T, v_lo, undefined, rev_mask);
                lo += VecLen;
            }
            while (lo + 1 < hi) {
                hi -= 1;
                const tmp = slice[lo];
                slice[lo] = slice[hi];
                slice[hi] = tmp;
                lo += 1;
            }
            assert(lo <= hi and hi <= slice.len);
        }

        fn rotateLeft(slice: []T, mid: usize, scratch: []T) void {
            assert(mid <= slice.len);
            assert(scratch.len >= 64);
            if (mid == 0 or mid == slice.len) return;
            if (mid == 1) {
                const first_val = slice[0];
                std.mem.copyForwards(T, slice[0 .. slice.len - 1], slice[1..]);
                slice[slice.len - 1] = first_val;
                return;
            }
            if (mid + 1 == slice.len) {
                const last_val = slice[slice.len - 1];
                std.mem.copyBackwards(T, slice[1..], slice[0 .. slice.len - 1]);
                slice[0] = last_val;
                return;
            }
            if (mid <= scratch.len) {
                @memcpy(scratch[0..mid], slice[0..mid]);
                std.mem.copyForwards(T, slice[0 .. slice.len - mid], slice[mid..]);
                @memcpy(slice[slice.len - mid ..], scratch[0..mid]);
                return;
            }
            const right_len = slice.len - mid;
            if (right_len <= scratch.len) {
                @memcpy(scratch[0..right_len], slice[mid..]);
                std.mem.copyBackwards(T, slice[right_len..], slice[0..mid]);
                @memcpy(slice[0..right_len], scratch[0..right_len]);
                return;
            }
            reverseSlice(slice[0..mid]);
            reverseSlice(slice[mid..]);
            reverseSlice(slice);
        }

        /// NEON SIMD 64-key branchless monotonic run scanner (single branch per 64 keys).
        fn scanRunEnd(comptime descending: bool, data: []const T, start_idx: usize) usize {
            assert(start_idx < data.len);
            var p: usize = start_idx + 1;
            const probe_end = @min(data.len, p + 8);
            while (p < probe_end) : (p += 1) {
                const broken = if (comptime descending) data[p - 1] < data[p] else data[p] < data[p - 1];
                if (broken) return p;
            }
            const chunk_keys: usize = @max(@as(usize, 64), VecLen * 8);
            while (p + chunk_keys <= data.len) {
                var acc: MaskVec = @splat(false);
                var k: usize = 0;
                while (k < chunk_keys) : (k += VecLen) {
                    const prev_v: Vec = data[p + k - 1 ..][0..VecLen].*;
                    const curr_v: Vec = data[p + k ..][0..VecLen].*;
                    const cmp = if (comptime descending) prev_v < curr_v else curr_v < prev_v;
                    acc = @select(bool, acc, @as(MaskVec, @splat(true)), cmp);
                }
                if (@reduce(.Or, acc)) break;
                p += chunk_keys;
            }
            while (p < data.len) : (p += 1) {
                const broken = if (comptime descending) data[p - 1] < data[p] else data[p] < data[p - 1];
                if (broken) break;
            }
            assert(p > start_idx);
            assert(p <= data.len);
            return p;
        }

        /// Galloping merge for extreme ratios (>= 32:1, e.g. tail1 / nearlysorted 1%),
        /// using fast `@memcpy` whenever destination and source do not overlap.
        fn mergeGallopLeft(data: []T, tmp: []const T, mid: usize) void {
            assert(tmp.len == mid);
            assert(mid < data.len);
            var a: usize = 0;
            var b: usize = mid;
            var dst: usize = 0;
            while (a < mid and b < data.len) {
                const take_b = gallopForward(false, data[b..], tmp[a]);
                if (take_b > 0) {
                    if (dst + take_b <= b) {
                        @memcpy(data[dst .. dst + take_b], data[b .. b + take_b]);
                    } else {
                        std.mem.copyForwards(T, data[dst .. dst + take_b], data[b .. b + take_b]);
                    }
                    dst += take_b;
                    b += take_b;
                }
                if (b == data.len) break;
                const count_a = @max(gallopForward(true, tmp[a..], data[b]), 1);
                @memcpy(data[dst .. dst + count_a], tmp[a .. a + count_a]);
                dst += count_a;
                a += count_a;
            }
            if (a < mid) @memcpy(data[dst .. dst + (mid - a)], tmp[a..mid]);
            assert(!(data[data.len - 1] < data[0]));
        }

        fn mergeGallopRight(data: []T, tmp: []const T, mid: usize) void {
            const right_len = tmp.len;
            assert(right_len > 0);
            assert(mid + right_len == data.len);
            var a: usize = mid;
            var b: usize = right_len;
            var dst: usize = data.len;
            while (a > 0 and b > 0) {
                const take_a = gallopBackward(data[0..a], tmp[b - 1]);
                if (take_a > 0) {
                    dst -= take_a;
                    a -= take_a;
                    if (dst >= a + take_a) {
                        @memcpy(data[dst .. dst + take_a], data[a .. a + take_a]);
                    } else {
                        std.mem.copyBackwards(T, data[dst .. dst + take_a], data[a .. a + take_a]);
                    }
                }
                if (a == 0) break;
                dst -= 1;
                b -= 1;
                data[dst] = tmp[b];
            }
            if (b > 0) @memcpy(data[0..b], tmp[0..b]);
            assert(!(data[data.len - 1] < data[0]));
        }

        /// Vectorized 8-key bitonic carry-merge (left-to-right in-place: `tmp` holds `data[0..mid)`).
        /// Processes 8 keys per loop iteration in SIMD registers with 1 branch/8 keys and zero overlap.
        fn mergeBitonicLeft(noalias data: [*]T, total_len: usize, noalias tmp: [*]const T, mid: usize) void {
            assert(mid >= 8);
            assert(total_len - mid >= 8);
            const init_m = Small.mergeBitonic8x8(tmp[0..8].*, data[mid..][0..8].*);
            data[0..8].* = init_m.lo;
            var carry = init_m.hi;
            var ai: usize = 8;
            var bi: usize = mid + 8;
            var di: usize = 8;
            while (ai + 8 <= mid and bi + 8 <= total_len) {
                const next: Small.Vec8 = if (!(data[bi] < tmp[ai])) blk: {
                    const v: Small.Vec8 = tmp[ai..][0..8].*;
                    ai += 8;
                    break :blk v;
                } else blk: {
                    const v: Small.Vec8 = data[bi..][0..8].*;
                    bi += 8;
                    break :blk v;
                };
                const m = Small.mergeBitonic8x8(carry, next);
                data[di..][0..8].* = m.lo;
                di += 8;
                carry = m.hi;
            }
            const c_buf: [8]T = carry;
            drainBitonicLeftTail(data, total_len, tmp, mid, ai, bi, di, &c_buf);
            assert(!(data[total_len - 1] < data[0]));
        }

        fn drainBitonicLeftTail(
            noalias data: [*]T,
            total_len: usize,
            noalias tmp: [*]const T,
            mid: usize,
            ai: usize,
            bi_in: usize,
            di_in: usize,
            c_buf: *const [8]T,
        ) void {
            assert(ai <= mid and bi_in <= total_len);
            assert(di_in + 8 + (mid - ai) == bi_in);
            var di = di_in;
            var bi = bi_in;
            if (mid - ai < 8) {
                var tail_a: [16]T = undefined;
                const ta_len = 8 + (mid - ai);
                Small.mergeBranchless(c_buf[0..8], tmp[ai..mid], tail_a[0..ta_len]);
                var ti: usize = 0;
                while (ti < ta_len and bi < total_len) : (di += 1) {
                    const av = tail_a[ti];
                    const bv = data[bi];
                    const take_a = !(bv < av);
                    data[di] = if (take_a) av else bv;
                    ti += @intFromBool(take_a);
                    bi += @intFromBool(!take_a);
                }
                if (ti < ta_len) @memcpy(data[di .. di + (ta_len - ti)], tail_a[ti..ta_len]);
                return;
            }
            var tail_b: [16]T = undefined;
            const tb_len = 8 + (total_len - bi);
            Small.mergeBranchless(c_buf[0..8], data[bi..total_len], tail_b[0..tb_len]);
            Small.mergeBranchless(tmp[ai..mid], tail_b[0..tb_len], data[di..total_len]);
        }

        /// Vectorized 8-key bitonic carry-merge (right-to-left in-place: `tmp` holds `data[mid..]`).
        fn mergeBitonicRight(noalias data: [*]T, mid: usize, noalias tmp: [*]const T, right_len: usize) void {
            assert(mid >= 8);
            assert(right_len >= 8);
            const total_len = mid + right_len;
            const init_m = Small.mergeBitonic8x8(data[mid - 8 ..][0..8].*, tmp[right_len - 8 ..][0..8].*);
            data[total_len - 8 ..][0..8].* = init_m.hi;
            var carry = init_m.lo;
            var ai: usize = mid - 8;
            var bi: usize = right_len - 8;
            var di: usize = total_len - 8;
            while (ai >= 8 and bi >= 8) {
                const next: Small.Vec8 = if (tmp[bi - 1] < data[ai - 1]) blk: {
                    ai -= 8;
                    break :blk data[ai..][0..8].*;
                } else blk: {
                    bi -= 8;
                    break :blk tmp[bi..][0..8].*;
                };
                const m = Small.mergeBitonic8x8(carry, next);
                di -= 8;
                data[di..][0..8].* = m.hi;
                carry = m.lo;
            }
            const c_buf: [8]T = carry;
            drainBitonicRightTail(data, ai, tmp, bi, di, &c_buf);
            assert(!(data[total_len - 1] < data[0]));
        }

        fn drainBitonicRightTail(
            noalias data: [*]T,
            ai_in: usize,
            noalias tmp: [*]const T,
            bi: usize,
            di_in: usize,
            c_buf: *const [8]T,
        ) void {
            assert(di_in == ai_in + bi + 8);
            assert(ai_in < 8 or bi < 8);
            var di = di_in;
            if (bi < 8) {
                var tail_b: [16]T = undefined;
                const tb_len = 8 + bi;
                Small.mergeBranchless(tmp[0..bi], c_buf[0..8], tail_b[0..tb_len]);
                var a = ai_in;
                var b = tb_len;
                while (a > 0 and b > 0) {
                    di -= 1;
                    const av = data[a - 1];
                    const bv = tail_b[b - 1];
                    const take_a = bv < av;
                    data[di] = if (take_a) av else bv;
                    a -= @intFromBool(take_a);
                    b -= @intFromBool(!take_a);
                }
                if (b > 0) @memcpy(data[0..b], tail_b[0..b]);
                return;
            }
            var tail_a: [16]T = undefined;
            const ta_len = 8 + ai_in;
            Small.mergeBranchless(data[0..ai_in], c_buf[0..8], tail_a[0..ta_len]);
            Small.mergeBranchless(tail_a[0..ta_len], tmp[0..bi], data[0..di]);
        }

        /// 8-key SIMD block-skip branch-predicted merge for skewed runs (6:1..512:1, e.g. tail10 & Cook-Kim):
        /// skips 8-key sorted stretches in one compare + zero-overlap vector copy (no store-queue stalls!).
        fn mergeBranchyLeft(data: []T, tmp: []const T, mid: usize) void {
            assert(tmp.len == mid and mid < data.len);
            mergeBranchyLeftNoAlias(data.ptr, data.len, tmp.ptr, mid);
            assert(!(data[data.len - 1] < data[0]));
        }

        fn mergeBranchyLeftNoAlias(noalias data: [*]T, total_len: usize, noalias tmp: [*]const T, mid: usize) void {
            assert(mid > 0 and mid < total_len);
            var a: usize = 0;
            var b: usize = mid;
            var dst: usize = 0;
            while (a < mid and b < total_len) {
                const av = tmp[a];
                while (b + 8 <= total_len and data[b + 7] < av) {
                    const v: @Vector(8, T) = data[b..][0..8].*;
                    data[dst..][0..8].* = v;
                    dst += 8;
                    b += 8;
                }
                while (b < total_len and data[b] < av) {
                    data[dst] = data[b];
                    dst += 1;
                    b += 1;
                }
                data[dst] = av;
                dst += 1;
                a += 1;
            }
            if (a < mid) @memcpy(data[dst .. dst + (mid - a)], tmp[a..mid]);
            assert(!(data[total_len - 1] < data[0]));
        }

        fn mergeBranchyRight(data: []T, tmp: []const T, mid: usize) void {
            const right_len = tmp.len;
            assert(right_len > 0 and mid + right_len == data.len);
            mergeBranchyRightNoAlias(data.ptr, mid, tmp.ptr, right_len);
            assert(!(data[data.len - 1] < data[0]));
        }

        fn mergeBranchyRightNoAlias(noalias data: [*]T, mid: usize, noalias tmp: [*]const T, right_len: usize) void {
            assert(mid > 0 and right_len > 0);
            const total_len = mid + right_len;
            var a: usize = mid;
            var b: usize = right_len;
            var dst: usize = total_len;
            while (a > 0 and b > 0) {
                const bv = tmp[b - 1];
                while (a >= 8 and bv < data[a - 8]) {
                    a -= 8;
                    dst -= 8;
                    const v: @Vector(8, T) = data[a..][0..8].*;
                    data[dst..][0..8].* = v;
                }
                while (a > 0 and bv < data[a - 1]) {
                    dst -= 1;
                    a -= 1;
                    data[dst] = data[a];
                }
                dst -= 1;
                b -= 1;
                data[dst] = bv;
            }
            if (b > 0) @memcpy(data[0..b], tmp[0..b]);
            assert(!(data[total_len - 1] < data[0]));
        }

        fn mergeBufferedLeft(data: []T, mid: usize, scratch: []T) void {
            assert(mid > 0 and mid <= scratch.len and mid < data.len);
            const tmp = scratch[0..mid];
            @memcpy(tmp, data[0..mid]);
            if (mid * 512 < data.len - mid) {
                mergeGallopLeft(data, tmp, mid);
                return;
            }
            if (mid * 6 < data.len - mid) {
                mergeBranchyLeft(data, tmp, mid);
                return;
            }
            if (mid >= 8 and data.len - mid >= 8) {
                mergeBitonicLeft(data.ptr, data.len, tmp.ptr, mid);
                return;
            }
            var a: usize = 0;
            var b: usize = mid;
            var dst: usize = 0;
            while (a < mid and b < data.len) : (dst += 1) {
                const av = tmp[a];
                const bv = data[b];
                const take_a = !(bv < av);
                data[dst] = if (take_a) av else bv;
                a += @intFromBool(take_a);
                b += @intFromBool(!take_a);
            }
            if (a < mid) @memcpy(data[dst .. dst + (mid - a)], tmp[a..mid]);
            assert(!(data[data.len - 1] < data[0]));
        }

        fn mergeBufferedRight(data: []T, mid: usize, scratch: []T) void {
            const right_len = data.len - mid;
            assert(right_len > 0 and right_len <= scratch.len and mid > 0);
            const tmp = scratch[0..right_len];
            @memcpy(tmp, data[mid..]);
            if (right_len * 512 < mid) {
                mergeGallopRight(data, tmp, mid);
                return;
            }
            if (right_len * 6 < mid) {
                mergeBranchyRight(data, tmp, mid);
                return;
            }
            if (mid >= 8 and right_len >= 8) {
                mergeBitonicRight(data.ptr, mid, tmp.ptr, right_len);
                return;
            }
            var a: usize = mid;
            var b: usize = right_len;
            var dst: usize = data.len;
            while (a > 0 and b > 0) {
                dst -= 1;
                const av = data[a - 1];
                const bv = tmp[b - 1];
                const take_a = bv < av;
                data[dst] = if (take_a) av else bv;
                a -= @intFromBool(take_a);
                b -= @intFromBool(!take_a);
            }
            if (b > 0) @memcpy(data[0..b], tmp[0..b]);
            assert(!(data[data.len - 1] < data[0]));
        }

        /// Zero-recursion bounded-scratch merge of `data[0..mid)` and `data[mid..]`.
        pub fn mergeRuns(data: []T, mid_in: usize, scratch: []T) void {
            assert(mid_in <= data.len and scratch.len >= 64);
            const Frame = struct { lo: usize, mid: usize, hi: usize };
            var stack: [128]Frame = undefined;
            var sp: usize = 1;
            stack[0] = .{ .lo = 0, .mid = mid_in, .hi = data.len };

            while (sp > 0) {
                sp -= 1;
                const f = stack[sp];
                if (f.mid == f.lo or f.mid == f.hi or !(data[f.mid] < data[f.mid - 1])) continue;
                const lo = f.lo + upperBound(data[f.lo..f.mid], data[f.mid]);
                const hi = f.mid + lowerBound(data[f.mid..f.hi], data[f.mid - 1]);
                const left_len = f.mid - lo;
                const right_len = hi - f.mid;
                if (left_len == 0 or right_len == 0) continue;
                if (left_len == 1 or right_len == 1) {
                    rotateLeft(data[lo..hi], left_len, scratch);
                } else if (left_len <= scratch.len and left_len <= right_len) {
                    mergeBufferedLeft(data[lo..hi], left_len, scratch);
                } else if (right_len <= scratch.len) {
                    mergeBufferedRight(data[lo..hi], left_len, scratch);
                } else if (tryMergeBlocksInPlace(data[lo..hi], left_len, scratch)) {
                    continue;
                } else {
                    const split = computeRotateSplit(data, lo, f.mid, hi);
                    rotateLeft(data[split.a..split.b], f.mid - split.a, scratch);
                    const cut = split.a + (split.b - f.mid);
                    assert(sp + 2 <= stack.len);
                    stack[sp] = .{ .lo = cut, .mid = split.b, .hi = hi };
                    stack[sp + 1] = .{ .lo = lo, .mid = split.a, .hi = cut };
                    sp += 2;
                }
            }
        }

        const MergePairRes = struct { out: usize, carry_pos: usize, carry_len: usize, carry_orig: u8 };

        /// Single-sweep in-place block merge (Huang-Langston / Kim & Kutzner / WikiSort, `arXiv:2509.24540`):
        /// permutes L2-hot blocks by first key in one cycle-leader pass, then merges in one rolling-carry
        /// sweep (zero-copy skip on consecutive same-origin blocks + SIMD bitonic / vector-skip pair merge).
        fn tryMergeBlocksInPlace(data: []T, mid: usize, scratch: []T) bool {
            assert(mid > 0 and mid < data.len);
            const max_blocks: usize = 8192;
            const meta_keys: usize = (max_blocks * 3 + @sizeOf(T) - 1) / @sizeOf(T);
            const block_sz: usize = if (data.len / 4096 <= max_blocks)
                4096
            else if (data.len / 8192 <= max_blocks)
                8192
            else
                16384;
            if (scratch.len < 2 * block_sz + meta_keys) return false;
            const n_a = mid / block_sz;
            const n_b = (data.len - mid) / block_sz;
            const n_blks = n_a + n_b;
            if (n_a < 2 or n_b < 2 or n_blks > max_blocks) return false;
            if (n_a > n_b * 16 or n_b > n_a * 16) return false;

            const rem_a = mid - n_a * block_sz;
            const rem_b = (data.len - mid) - n_b * block_sz;
            const body_len = n_blks * block_sz;
            const body = data[rem_a .. rem_a + body_len];
            const carry_buf = scratch[0..block_sz];
            const swap_buf = scratch[block_sz .. 2 * block_sz];
            const meta_bytes: [*]u8 = @ptrCast(scratch[2 * block_sz ..].ptr);
            const perm: [*]u16 = @ptrCast(@alignCast(meta_bytes));
            const orig: [*]u8 = meta_bytes + max_blocks * 2;

            buildBlockPermutation(body, block_sz, n_a, n_b, perm, orig);
            permuteBlocksCycleLeader(body, block_sz, n_blks, perm, swap_buf);
            sweepMergeBlocks(body, block_sz, n_blks, orig, carry_buf);
            if (rem_a > 0 and body[0] < data[rem_a - 1]) {
                mergeBufferedLeft(data[0 .. rem_a + body_len], rem_a, scratch);
            }
            const mid_b = rem_a + body_len;
            if (rem_b > 0 and data[mid_b] < data[mid_b - 1]) {
                mergeBufferedRight(data, mid_b, scratch);
            }
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        fn buildBlockPermutation(body: []const T, block_sz: usize, n_a: usize, n_b: usize, perm: [*]u16, orig: [*]u8) void {
            assert(n_a >= 2 and n_b >= 2 and block_sz >= 64);
            var ia: usize = 0;
            var ib: usize = 0;
            var k: usize = 0;
            while (ia < n_a and ib < n_b) : (k += 1) {
                if (!(body[(n_a + ib) * block_sz] < body[ia * block_sz])) {
                    perm[k] = @intCast(ia);
                    orig[k] = 0;
                    ia += 1;
                } else {
                    perm[k] = @intCast(n_a + ib);
                    orig[k] = 1;
                    ib += 1;
                }
            }
            while (ia < n_a) : ({ ia += 1; k += 1; }) {
                perm[k] = @intCast(ia);
                orig[k] = 0;
            }
            while (ib < n_b) : ({ ib += 1; k += 1; }) {
                perm[k] = @intCast(n_a + ib);
                orig[k] = 1;
            }
            assert(k == n_a + n_b);
        }

        fn permuteBlocksCycleLeader(body: []T, block_sz: usize, n_blks: usize, perm: [*]u16, swap_buf: []T) void {
            assert(n_blks >= 4 and swap_buf.len == block_sz);
            const done_bit: u16 = 0x8000;
            for (0..n_blks) |start| {
                if ((perm[start] & done_bit) != 0) continue;
                if (perm[start] == start) {
                    perm[start] |= done_bit;
                    continue;
                }
                @memcpy(swap_buf, body[start * block_sz .. (start + 1) * block_sz]);
                var cur = start;
                while (true) {
                    const src: usize = perm[cur] & ~done_bit;
                    perm[cur] |= done_bit;
                    if (src == start) {
                        @memcpy(body[cur * block_sz .. (cur + 1) * block_sz], swap_buf);
                        break;
                    }
                    @memcpy(body[cur * block_sz .. (cur + 1) * block_sz], body[src * block_sz .. (src + 1) * block_sz]);
                    cur = src;
                }
            }
            assert((perm[n_blks - 1] & done_bit) != 0);
        }

        fn sweepMergeBlocks(body: []T, block_sz: usize, n_blks: usize, orig: [*]const u8, carry_buf: []T) void {
            assert(n_blks >= 4 and carry_buf.len == block_sz);
            var out: usize = 0;
            var carry_pos: usize = 0;
            var carry_len: usize = 0;
            var carry_orig: u8 = 0;
            for (0..n_blks) |k| {
                const blk_start = k * block_sz;
                const blk_orig = orig[k];
                if (carry_len == 0 or blk_orig == carry_orig or !(body[blk_start] < carry_buf[carry_pos + carry_len - 1])) {
                    if (carry_len > 0) {
                        @memcpy(body[out .. out + carry_len], carry_buf[carry_pos .. carry_pos + carry_len]);
                        out += carry_len;
                        carry_len = 0;
                        carry_pos = 0;
                    }
                    assert(out == blk_start);
                    if (k + 1 >= n_blks or orig[k + 1] == blk_orig) {
                        out += block_sz;
                    } else {
                        @memcpy(carry_buf, body[blk_start .. blk_start + block_sz]);
                        carry_len = block_sz;
                        carry_orig = blk_orig;
                    }
                    continue;
                }
                const res = mergeBlockPair(body.ptr, out, blk_start, block_sz, carry_buf, carry_pos, carry_len, blk_orig, carry_orig);
                out = res.out;
                carry_pos = res.carry_pos;
                carry_len = res.carry_len;
                carry_orig = res.carry_orig;
                assert(out + carry_len == (k + 1) * block_sz);
            }
            if (carry_len > 0) {
                @memcpy(body[out .. out + carry_len], carry_buf[carry_pos .. carry_pos + carry_len]);
                out += carry_len;
            }
            assert(out == n_blks * block_sz and !(body[out - 1] < body[0]));
        }

        fn mergeBlockPair(
            body: [*]T,
            out_in: usize,
            blk_off: usize,
            b_len: usize,
            carry_buf: []T,
            c_pos: usize,
            c_len: usize,
            blk_orig: u8,
            carry_orig: u8,
        ) MergePairRes {
            assert(out_in + c_len == blk_off and c_len > 0 and b_len >= 8);
            if (c_len * 6 < b_len) {
                return mergeBlockBranchy(body, out_in, blk_off, b_len, carry_buf, c_pos, c_len, blk_orig, carry_orig);
            }
            if (c_len >= 8) {
                return mergeBlockBitonic(body, out_in, blk_off, b_len, carry_buf, c_pos, c_len, blk_orig, carry_orig);
            }
            var out = out_in;
            var ci: usize = 0;
            var bi: usize = 0;
            while (ci < c_len and bi < b_len) : (out += 1) {
                const av = carry_buf[c_pos + ci];
                const bv = body[blk_off + bi];
                const take_a = !(bv < av);
                body[out] = if (take_a) av else bv;
                ci += @intFromBool(take_a);
                bi += @intFromBool(!take_a);
            }
            if (ci == c_len) {
                const rem = b_len - bi;
                @memcpy(carry_buf[0..rem], body[blk_off + bi .. blk_off + b_len]);
                return .{ .out = out, .carry_pos = 0, .carry_len = rem, .carry_orig = blk_orig };
            }
            return .{ .out = out, .carry_pos = c_pos + ci, .carry_len = c_len - ci, .carry_orig = carry_orig };
        }

        fn mergeBlockBranchy(
            noalias body: [*]T,
            out_in: usize,
            blk_off: usize,
            b_len: usize,
            noalias carry_buf: []T,
            c_pos: usize,
            c_len: usize,
            blk_orig: u8,
            carry_orig: u8,
        ) MergePairRes {
            assert(out_in + c_len == blk_off and c_len > 0);
            var out = out_in;
            var ci: usize = 0;
            var bi: usize = 0;
            while (ci < c_len and bi < b_len) {
                const cv = carry_buf[c_pos + ci];
                while (bi + 8 <= b_len and body[blk_off + bi + 7] < cv) {
                    const v: @Vector(8, T) = body[blk_off + bi ..][0..8].*;
                    body[out..][0..8].* = v;
                    out += 8;
                    bi += 8;
                }
                while (bi < b_len and body[blk_off + bi] < cv) {
                    body[out] = body[blk_off + bi];
                    out += 1;
                    bi += 1;
                }
                if (bi == b_len) break;
                body[out] = cv;
                out += 1;
                ci += 1;
            }
            if (ci == c_len) {
                const rem = b_len - bi;
                @memcpy(carry_buf[0..rem], body[blk_off + bi .. blk_off + b_len]);
                assert(out + rem == blk_off + b_len);
                return .{ .out = out, .carry_pos = 0, .carry_len = rem, .carry_orig = blk_orig };
            }
            assert(out + (c_len - ci) == blk_off + b_len);
            return .{ .out = out, .carry_pos = c_pos + ci, .carry_len = c_len - ci, .carry_orig = carry_orig };
        }

        fn mergeBlockBitonic(
            noalias body: [*]T,
            out_in: usize,
            blk_off: usize,
            b_len: usize,
            noalias carry_buf: []T,
            c_pos: usize,
            c_len: usize,
            blk_orig: u8,
            carry_orig: u8,
        ) MergePairRes {
            assert(out_in + c_len == blk_off and c_len >= 8 and b_len >= 8);
            const init_m = Small.mergeBitonic8x8(carry_buf[c_pos..][0..8].*, body[blk_off..][0..8].*);
            body[out_in..][0..8].* = init_m.lo;
            var v_carry = init_m.hi;
            var out = out_in + 8;
            var ci: usize = 8;
            var bi: usize = 8;
            while (ci + 8 < c_len and bi + 8 < b_len) {
                const next: Small.Vec8 = if (!(body[blk_off + bi] < carry_buf[c_pos + ci])) blk: {
                    const v: Small.Vec8 = carry_buf[c_pos + ci ..][0..8].*;
                    ci += 8;
                    break :blk v;
                } else blk: {
                    const v: Small.Vec8 = body[blk_off + bi ..][0..8].*;
                    bi += 8;
                    break :blk v;
                };
                const m = Small.mergeBitonic8x8(v_carry, next);
                body[out..][0..8].* = m.lo;
                out += 8;
                v_carry = m.hi;
            }
            const vc: [8]T = v_carry;
            const res = drainBlockBitonicTail(body, out, blk_off, b_len, carry_buf, c_pos, c_len, ci, bi, &vc, blk_orig, carry_orig);
            assert(res.out + res.carry_len == blk_off + b_len);
            return res;
        }

        fn drainBlockBitonicTail(
            noalias body: [*]T,
            out_in: usize,
            blk_off: usize,
            b_len: usize,
            noalias carry_buf: []T,
            c_pos: usize,
            c_len: usize,
            ci_in: usize,
            bi_in: usize,
            vc: *const [8]T,
            blk_orig: u8,
            carry_orig: u8,
        ) MergePairRes {
            assert(c_len - ci_in <= 8 or b_len - bi_in <= 8);
            const winner_is_blk = !(body[blk_off + b_len - 1] < carry_buf[c_pos + c_len - 1]);
            const stop_val = if (winner_is_blk) carry_buf[c_pos + c_len - 1] else body[blk_off + b_len - 1];
            var out = out_in;
            if (c_len - ci_in <= 8) {
                var rem_c: [16]T = undefined;
                const rc_len = 8 + (c_len - ci_in);
                Small.mergeBranchless(vc[0..8], carry_buf[c_pos + ci_in .. c_pos + c_len], rem_c[0..rc_len]);
                var rci: usize = 0;
                var bi = bi_in;
                while (rci < rc_len and bi < b_len and (!winner_is_blk or !(stop_val < rem_c[rci]))) : (out += 1) {
                    const take_a = !(body[blk_off + bi] < rem_c[rci]);
                    body[out] = if (take_a) rem_c[rci] else body[blk_off + bi];
                    rci += @intFromBool(take_a); bi += @intFromBool(!take_a);
                }
                while (winner_is_blk and rci < rc_len and !(stop_val < rem_c[rci])) : ({ rci += 1; out += 1; }) body[out] = rem_c[rci];
                const rc_rem = rc_len - rci;
                @memcpy(carry_buf[0..rc_rem], rem_c[rci..rc_len]);
                if (!winner_is_blk) return .{ .out = out, .carry_pos = 0, .carry_len = rc_rem, .carry_orig = carry_orig };
                const b_rem = b_len - bi;
                @memcpy(carry_buf[rc_rem .. rc_rem + b_rem], body[blk_off + bi .. blk_off + b_len]);
                return .{ .out = out, .carry_pos = 0, .carry_len = rc_rem + b_rem, .carry_orig = blk_orig };
            }
            var rem_b: [16]T = undefined;
            const rb_len = 8 + (b_len - bi_in);
            Small.mergeBranchless(vc[0..8], body[blk_off + bi_in .. blk_off + b_len], rem_b[0..rb_len]);
            var ci = ci_in;
            var rbi: usize = 0;
            while (ci < c_len and rbi < rb_len and (winner_is_blk or !(stop_val < rem_b[rbi]))) : (out += 1) {
                const take_a = !(rem_b[rbi] < carry_buf[c_pos + ci]);
                body[out] = if (take_a) carry_buf[c_pos + ci] else rem_b[rbi];
                ci += @intFromBool(take_a); rbi += @intFromBool(!take_a);
            }
            while (!winner_is_blk and rbi < rb_len and !(stop_val < rem_b[rbi])) : ({ rbi += 1; out += 1; }) body[out] = rem_b[rbi];
            const rb_rem = rb_len - rbi;
            if (winner_is_blk) {
                @memcpy(carry_buf[0..rb_rem], rem_b[rbi..rb_len]);
                return .{ .out = out, .carry_pos = 0, .carry_len = rb_rem, .carry_orig = blk_orig };
            }
            assert(c_pos + ci >= rb_rem);
            const new_pos = c_pos + ci - rb_rem;
            @memcpy(carry_buf[new_pos .. c_pos + ci], rem_b[rbi..rb_len]);
            return .{ .out = out, .carry_pos = new_pos, .carry_len = rb_rem + (c_len - ci), .carry_orig = carry_orig };
        }

        fn computeRotateSplit(data: []const T, lo: usize, mid: usize, hi: usize) struct { a: usize, b: usize } {
            const left_len = mid - lo;
            const right_len = hi - mid;
            assert(left_len > 0);
            assert(right_len > 0);
            if (left_len >= right_len) {
                const a = lo + left_len / 2;
                const b = mid + lowerBound(data[mid..hi], data[a]);
                return .{ .a = a, .b = b };
            }
            const b = mid + right_len / 2;
            const a = lo + upperBound(data[lo..mid], data[b]);
            return .{ .a = a, .b = b };
        }

        /// Detects up to 4 long natural monotonic runs or a sorted prefix/suffix >= n/2.
        pub fn tryNaturalRuns(
            data: []T,
            scratch: []T,
            ctx: anytype,
            comptime sort_remainder_fn: fn (@TypeOf(ctx), []T) void,
        ) bool {
            assert(data.len >= 32);
            assert(scratch.len >= 64);
            var bounds: [max_runs_count + 1]usize = undefined;
            var desc: [max_runs_count]bool = undefined;
            bounds[0] = 0;
            var p: usize = 0;
            var run_count: u32 = 0;
            const min_run_len = @max(@as(usize, 16), data.len / 16);

            while (p < data.len and run_count < max_runs_count) {
                const is_desc = p + 1 < data.len and data[p + 1] < data[p];
                const run_end = if (is_desc) scanRunEnd(true, data, p) else scanRunEnd(false, data, p);
                if (run_end < data.len and (run_end - p) < min_run_len) break;
                desc[run_count] = is_desc;
                run_count += 1;
                bounds[run_count] = run_end;
                p = run_end;
            }
            if (p < data.len) {
                return handlePartialRun(data, scratch, ctx, sort_remainder_fn, &bounds, &desc, p, run_count);
            }
            finalizeRuns(data, scratch, bounds[0 .. run_count + 1], desc[0..run_count]);
            return true;
        }

        fn handlePartialRun(
            data: []T,
            scratch: []T,
            ctx: anytype,
            comptime sort_remainder_fn: fn (@TypeOf(ctx), []T) void,
            bounds: *[max_runs_count + 1]usize,
            desc: *[max_runs_count]bool,
            p: usize,
            run_count: u32,
        ) bool {
            assert(p < data.len);
            assert(run_count <= max_runs_count);
            if (run_count > 0 and p >= data.len / 2 and run_count < max_runs_count) {
                sort_remainder_fn(ctx, data[p..]);
                desc[run_count] = false;
                bounds[run_count + 1] = data.len;
                finalizeRuns(data, scratch, bounds[0 .. run_count + 2], desc[0 .. run_count + 1]);
                return true;
            }
            if (run_count == 0 and data.len >= 32) {
                const is_desc = data[data.len - 1] < data[data.len - 2];
                var start: usize = data.len - 2;
                if (is_desc) {
                    while (start > 0 and !(data[start - 1] < data[start])) : (start -= 1) {}
                } else {
                    while (start > 0 and !(data[start] < data[start - 1])) : (start -= 1) {}
                }
                if (data.len - start >= data.len / 2) {
                    sort_remainder_fn(ctx, data[0..start]);
                    if (is_desc) reverseSlice(data[start..]);
                    mergeRuns(data, start, scratch);
                    return true;
                }
            }
            return false;
        }

        fn finalizeRuns(data: []T, scratch: []T, bounds: []const usize, desc: []const bool) void {
            const runs = desc.len;
            assert(bounds.len == runs + 1);
            assert(runs >= 1 and runs <= max_runs_count);
            for (0..runs) |i| {
                if (desc[i]) reverseSlice(data[bounds[i]..bounds[i + 1]]);
            }
            var width: usize = 1;
            while (width < runs) : (width *= 2) {
                var i: usize = 0;
                while (i + width < runs) : (i += 2 * width) {
                    const hi = bounds[@min(runs, i + 2 * width)];
                    mergeRuns(data[bounds[i]..hi], bounds[i + width] - bounds[i], scratch);
                }
            }
        }

        /// Spike-resilient Cook-Kim near-sorted extractor (standalone entry for tests & conformance).
        pub fn tryNearlySorted(data: []T, scratch: []T) bool {
            assert(data.len >= 128);
            assert(scratch.len >= 1024);
            const est_disp = probeOrderedDisplaced(data) orelse return false;
            if (est_disp * 2 > scratch.len) return false;
            return cookKimExtractAndMerge(data, scratch, 0, 0, {}, {}, {});
        }

        /// Bounded-scratch near-sorted handler keeping full 512 KiB `scratch` for large split chunks
        /// while using Driftsort/Glidesort zero-copy inline sorting (`arXiv:2506.08261`) inside the
        /// disjoint `[inline_base .. inline_base + inline_cap)` slice whenever displaced keys fit!
        pub fn tryNearlySortedSplit(
            data: []T,
            scratch: []T,
            inline_base: usize,
            inline_cap: usize,
            ctx: anytype,
            comptime sort_general_fn: anytype,
            comptime sort_inline_fn: anytype,
        ) bool {
            assert(data.len >= 128 and scratch.len >= 1024);
            assert(inline_base + inline_cap <= scratch.len);
            if (!looksNearlyOrdered(data)) return false;
            const breaks = refineOrderedBreaks(data);
            const target_chunk: usize = (@as(usize, scratch.len) * 192) / (1 + breaks);
            if (breaks <= 8) {
                if (data.len <= target_chunk) {
                    return cookKimExtractAndMerge(data, scratch, inline_base, inline_cap, ctx, sort_general_fn, sort_inline_fn);
                }
                splitOrderedIterative(true, data, scratch, inline_base, inline_cap, target_chunk, ctx, sort_general_fn, sort_inline_fn);
            } else {
                if (data.len <= target_chunk) {
                    return cookKimScalarRepair(data, scratch, inline_base, inline_cap, ctx, sort_general_fn, sort_inline_fn);
                }
                splitOrderedIterative(false, data, scratch, inline_base, inline_cap, target_chunk, ctx, sort_general_fn, sort_inline_fn);
            }
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        fn refineOrderedBreaks(data: []const T) usize {
            assert(data.len >= 128);
            const probes: usize = @min(@as(usize, 256), data.len - 1);
            const step = (data.len - 1) / probes;
            assert(step >= 1);
            var breaks: usize = 0;
            for (0..probes) |i| {
                breaks += @intFromBool(data[i * step + 1] < data[i * step]);
            }
            return (breaks * 256) / probes;
        }

        fn splitOrderedIterative(
            comptime batched: bool,
            data: []T,
            scratch: []T,
            inline_base: usize,
            inline_cap: usize,
            target_chunk: usize,
            ctx: anytype,
            comptime sort_general_fn: anytype,
            comptime sort_inline_fn: anytype,
        ) void {
            assert(data.len >= 128 and scratch.len >= 1024);
            const Range = struct { lo: usize, hi: usize };
            var stack: [64]Range = undefined;
            var sp: usize = 1;
            stack[0] = .{ .lo = 0, .hi = data.len };
            while (sp > 0) {
                sp -= 1;
                const cur = stack[sp];
                const slice = data[cur.lo..cur.hi];
                if (slice.len <= 64) {
                    Small.sortSmall(slice);
                    continue;
                }
                if (slice.len <= target_chunk or slice.len <= scratch.len) {
                    const ok = if (comptime batched)
                        cookKimExtractAndMerge(slice, scratch, inline_base, inline_cap, ctx, sort_general_fn, sort_inline_fn)
                    else
                        cookKimScalarRepair(slice, scratch, inline_base, inline_cap, ctx, sort_general_fn, sort_inline_fn);
                    if (!ok) sort_general_fn(ctx, slice);
                    continue;
                }
                const a = slice[slice.len / 4];
                const b = slice[slice.len / 2];
                const c = slice[slice.len - 1 - slice.len / 4];
                const pivot = if (a < b) (if (b < c) b else if (a < c) c else a) else (if (a < c) a else if (b < c) c else b);
                const mid = partitionHoareLess(slice, pivot);
                const left_len = mid;
                const right_len = slice.len - mid;
                if (@min(left_len, right_len) < slice.len / 8 or sp + 2 > stack.len) {
                    sort_general_fn(ctx, slice);
                    continue;
                }
                const left_r = Range{ .lo = cur.lo, .hi = cur.lo + mid };
                const right_r = Range{ .lo = cur.lo + mid, .hi = cur.hi };
                if (left_len >= right_len) {
                    stack[sp] = left_r;
                    stack[sp + 1] = right_r;
                } else {
                    stack[sp] = right_r;
                    stack[sp + 1] = left_r;
                }
                sp += 2;
            }
            assert(sp == 0);
        }

        /// SIMD 8-key cache-line fast-skip Hoare partition for nearly-ordered splits:
        /// skips 64-byte chunks of already-partitioned keys in one vector compare, falling back
        /// to scalar step only on the rare displaced keys (~0.5-5% on nearlysorted).
        fn partitionHoareLess(slice: []T, pivot: T) usize {
            assert(slice.len >= 2);
            const Vec8 = @Vector(8, T);
            const pv: Vec8 = @splat(pivot);
            var i: usize = 0;
            var j: usize = slice.len;
            while (true) {
                while (i + 8 <= j) : (i += 8) {
                    const v: Vec8 = slice[i..][0..8].*;
                    if (!@reduce(.And, v < pv)) break;
                }
                while (i < j and slice[i] < pivot) : (i += 1) {}
                while (j >= i + 8) : (j -= 8) {
                    const v: Vec8 = slice[j - 8 ..][0..8].*;
                    if (@reduce(.Or, v < pv)) break;
                }
                while (j > i and !(slice[j - 1] < pivot)) : (j -= 1) {}
                if (i >= j) break;
                j -= 1;
                const tmp = slice[i];
                slice[i] = slice[j];
                slice[j] = tmp;
                i += 1;
            }
            assert(i == j and i <= slice.len);
            if (i > 0 and i < slice.len) assert(slice[0] < pivot and !(slice[slice.len - 1] < pivot));
            return i;
        }

        fn cookKimExtractAndMerge(
            data: []T,
            scratch: []T,
            inline_base: usize,
            inline_cap: usize,
            ctx: anytype,
            comptime sort_general_fn: anytype,
            comptime sort_inline_fn: anytype,
        ) bool {
            assert(data.len >= 32 and scratch.len >= 64);
            const use_inline = (@TypeOf(ctx) != void) and inline_cap >= 1024 and data.len <= inline_cap * 10;
            const out_buf = if (use_inline) scratch[inline_base .. inline_base + inline_cap] else scratch;
            const max_displaced = @min(out_buf.len, @max(data.len / 10, @as(usize, 32)));
            var kept_len: usize = 1;
            var disp_len: usize = 0;
            var consec_drops: u32 = 0;
            var r: usize = 1;
            const Vec8 = @Vector(8, T);
            const Mask8 = @Vector(8, bool);
            const inner_mask: Mask8 = .{ false, true, true, true, true, true, true, true };
            const all_false: Mask8 = @splat(false);
            while (r + 8 <= data.len) {
                const cur_v: Vec8 = data[r..][0..8].*;
                const prev_v: Vec8 = data[r - 1 ..][0..8].*;
                const inner_bad = @select(bool, inner_mask, cur_v < prev_v, all_false);
                if (!(cur_v[0] < data[kept_len - 1]) and !@reduce(.Or, inner_bad)) {
                    if (kept_len != r) data[kept_len..][0..8].* = cur_v;
                    kept_len += 8;
                    r += 8;
                    consec_drops = 0;
                    continue;
                }
                const stop = r + 8;
                while (r < stop) : (r += 1) {
                    const x = data[r];
                    if (!(x < data[kept_len - 1])) {
                        if (kept_len != r) data[kept_len] = x;
                        kept_len += 1;
                        consec_drops = 0;
                    } else if (disp_len == max_displaced or
                        !handleCookKimDrop(data, out_buf, x, &kept_len, &disp_len, &consec_drops, max_displaced))
                    {
                        @memcpy(data[kept_len .. kept_len + disp_len], out_buf[0..disp_len]);
                        return false;
                    }
                }
            }
            while (r < data.len) : (r += 1) {
                const x = data[r];
                if (!(x < data[kept_len - 1])) {
                    if (kept_len != r) data[kept_len] = x;
                    kept_len += 1;
                    consec_drops = 0;
                } else if (disp_len == max_displaced or
                    !handleCookKimDrop(data, out_buf, x, &kept_len, &disp_len, &consec_drops, max_displaced))
                {
                    @memcpy(data[kept_len .. kept_len + disp_len], out_buf[0..disp_len]);
                    return false;
                }
            }
            assert(kept_len + disp_len == data.len);
            if (disp_len == 0) return true;
            finishExtractedDisplaced(data, kept_len, disp_len, out_buf, scratch, inline_base, inline_cap, use_inline, ctx, sort_general_fn, sort_inline_fn);
            return true;
        }

        fn finishExtractedDisplaced(
            data: []T,
            kept_len: usize,
            disp_len: usize,
            out_buf: []T,
            scratch: []T,
            inline_base: usize,
            inline_cap: usize,
            use_inline: bool,
            ctx: anytype,
            comptime sort_general_fn: anytype,
            comptime sort_inline_fn: anytype,
        ) void {
            assert(kept_len + disp_len == data.len and disp_len > 0);
            if (@TypeOf(ctx) == void or disp_len < 128) {
                Small.iterativeIntroSort(out_buf[0..disp_len]);
                mergeDisplacedBack(data, kept_len, out_buf[0..disp_len]);
                return;
            }
            if (use_inline) {
                sort_inline_fn(ctx, out_buf[0..disp_len]);
                mergeDisplacedBack(data, kept_len, out_buf[0..disp_len]);
                return;
            }
            if (disp_len <= inline_cap) {
                const inl = scratch[inline_base .. inline_base + disp_len];
                @memcpy(inl, out_buf[0..disp_len]);
                sort_inline_fn(ctx, inl);
                mergeDisplacedBack(data, kept_len, inl);
                return;
            }
            @memcpy(data[kept_len..data.len], out_buf[0..disp_len]);
            sort_general_fn(ctx, data[kept_len..data.len]);
            @memcpy(scratch[0..disp_len], data[kept_len..data.len]);
            mergeDisplacedBack(data, kept_len, scratch[0..disp_len]);
            assert(!(data[data.len - 1] < data[0]));
        }

        inline fn handleCookKimDrop(
            data: []T,
            scratch: []T,
            x: T,
            kept_len: *usize,
            disp_len: *usize,
            consec_drops: *u32,
            max_displaced: usize,
        ) bool {
            assert(disp_len.* < max_displaced);
            if (kept_len.* >= 2 and !(x < data[kept_len.* - 2])) {
                scratch[disp_len.*] = data[kept_len.* - 1];
                data[kept_len.* - 1] = x;
                disp_len.* += 1;
                consec_drops.* = 0;
                return true;
            }
            if (kept_len.* == 1) {
                scratch[disp_len.*] = data[0];
                data[0] = x;
                disp_len.* += 1;
                consec_drops.* = 0;
                return true;
            }
            scratch[disp_len.*] = x;
            disp_len.* += 1;
            consec_drops.* += 1;
            // Unwind bounded multi-key high spike using max of last 3 dropped keys (immune to low spikes!).
            if (consec_drops.* >= 3) {
                assert(disp_len.* >= 3);
                const d0 = scratch[disp_len.* - 3];
                const d1 = scratch[disp_len.* - 2];
                const d2 = scratch[disp_len.* - 1];
                const m01 = if (d0 < d1) d1 else d0;
                const ref = if (m01 < d2) d2 else m01;
                var unwound: u32 = 0;
                while (unwound < 4 and kept_len.* > 1 and ref < data[kept_len.* - 1]) : (unwound += 1) {
                    if (disp_len.* == max_displaced) return false;
                    kept_len.* -= 1;
                    scratch[disp_len.*] = data[kept_len.*];
                    disp_len.* += 1;
                }
                consec_drops.* = 0;
            }
            return true;
        }

        /// 1-key-lookahead Cook-Kim repair for moderate disorder (`nearlysorted5`, up to n/6 displaced).
        /// Extracts directly into the disjoint upper scratch slice whenever `n <= 131,072` (zero copies!),
        /// otherwise uses full 512 KiB scratch and merges via zero-overlap 8-key SIMD `mergeDisplacedBack`.
        fn cookKimScalarRepair(
            data: []T,
            scratch: []T,
            inline_base: usize,
            inline_cap: usize,
            ctx: anytype,
            comptime sort_general_fn: anytype,
            comptime sort_inline_fn: anytype,
        ) bool {
            assert(data.len >= 32 and scratch.len >= 64);
            const use_inline = (@TypeOf(ctx) != void) and inline_cap >= 1024 and data.len <= 131_072;
            const out_buf = if (use_inline) scratch[inline_base .. inline_base + inline_cap] else scratch;
            const budget = @min(out_buf.len, @max(data.len / 6, @as(usize, 32)));
            const res = extractScalarNoAlias(data.ptr, data.len, out_buf.ptr, budget);
            if (!res.ok) return false;
            const kept_len = res.kept;
            const disp_len = data.len - kept_len;
            if (disp_len == 0) return true;
            finishExtractedDisplaced(data, kept_len, disp_len, out_buf, scratch, inline_base, inline_cap, use_inline, ctx, sort_general_fn, sort_inline_fn);
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        const ExtractResult = struct { ok: bool, kept: usize };

        fn extractScalarNoAlias(noalias data: [*]T, n: usize, noalias scratch: [*]T, budget: usize) ExtractResult {
            assert(n >= 32 and budget >= 32);
            var kept_len: usize = 1;
            var disp_len: usize = 0;
            var last_kept: T = data[0];
            for (1..n) |r| {
                const x = data[r];
                if (!(x < last_kept)) {
                    @branchHint(.likely);
                    data[kept_len] = x;
                    kept_len += 1;
                    last_kept = x;
                    continue;
                }
                if (disp_len + 2 > budget) {
                    @memcpy(data[kept_len .. kept_len + disp_len], scratch[0..disp_len]);
                    return .{ .ok = false, .kept = 0 };
                }
                if (r + 1 == n or data[r + 1] < last_kept) {
                    kept_len -= 1;
                    scratch[disp_len] = last_kept;
                    disp_len += 1;
                    if (kept_len == 0 or !(x < data[kept_len - 1])) {
                        data[kept_len] = x;
                        kept_len += 1;
                        last_kept = x;
                        continue;
                    }
                    last_kept = data[kept_len - 1];
                }
                scratch[disp_len] = x;
                disp_len += 1;
            }
            assert(kept_len + disp_len == n);
            return .{ .ok = true, .kept = kept_len };
        }

        fn mergeScalarRightNoAlias(noalias data: [*]T, kept_len: usize, noalias disp: [*]const T, disp_len: usize) void {
            assert(disp_len > 0);
            var a: usize = kept_len;
            var b: usize = disp_len;
            var dst: usize = kept_len + disp_len;
            while (a > 0 and b > 0) {
                dst -= 1;
                const av = data[a - 1];
                const bv = disp[b - 1];
                const take_a = bv < av;
                data[dst] = if (take_a) av else bv;
                a -= @intFromBool(take_a);
                b -= @intFromBool(!take_a);
            }
            if (b > 0) @memcpy(data[0..b], disp[0..b]);
            assert(!(data[kept_len + disp_len - 1] < data[0]));
        }

        fn looksNearlyOrdered(data: []const T) bool {
            assert(data.len >= 128);
            const step = (data.len - 2) / 64;
            assert(step >= 1);
            var adjacent: u32 = 0;
            var distant: u32 = 0;
            for (0..64) |i| {
                const j = i * step;
                adjacent += @intFromBool(data[j + 1] < data[j]);
                if (i > 0) distant += @intFromBool(data[j] < data[j - step]);
            }
            return adjacent <= 8 and distant <= 10;
        }

        fn probeOrderedDisplaced(data: []const T) ?usize {
            assert(data.len >= 128);
            const probes: usize = if (data.len < 65_536) 32 else 64;
            const stride = (data.len - 1) / probes;
            assert(stride >= 1);
            var rng: u32 = 0x7A3D_9E11;
            var local_descents: u32 = 0;
            var macro_descents: u32 = 0;
            var prev_val = data[0];
            for (0..probes) |k| {
                const idx = if (data.len < 65_536) k * stride else k * stride + keys.jitteredOffset(&rng, stride);
                const cur_val = data[idx];
                local_descents += @intFromBool(data[idx + 1] < cur_val);
                if (k > 0) macro_descents += @intFromBool(cur_val < prev_val);
                prev_val = cur_val;
            }
            if (local_descents * 16 > probes or macro_descents * 16 > probes) return null;
            return (data.len * @as(usize, @max(local_descents, 1))) / probes;
        }

        fn mergeDisplacedBack(data: []T, kept_len: usize, disp: []const T) void {
            assert(kept_len + disp.len == data.len);
            assert(disp.len > 0);
            if (kept_len == 0) {
                @memcpy(data, disp);
                return;
            }
            if (disp.len * 512 < kept_len) {
                mergeGallopRight(data, disp, kept_len);
                return;
            }
            if (disp.len * 6 < kept_len) {
                mergeBranchyRightNoAlias(data.ptr, kept_len, disp.ptr, disp.len);
                return;
            }
            if (kept_len >= 8 and disp.len >= 8) {
                mergeBitonicRight(data.ptr, kept_len, disp.ptr, disp.len);
                return;
            }
            mergeScalarRightNoAlias(data.ptr, kept_len, disp.ptr, disp.len);
        }
    };
}
