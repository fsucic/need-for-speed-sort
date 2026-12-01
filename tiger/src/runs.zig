const std = @import("std");
const assert = std.debug.assert;
const SmallSort = @import("networks.zig").SmallSort;
const SimdQSort = @import("simd_qsort.zig").SimdQSort;

/// Zero-recursion, zero-allocation adaptive run & disorder subsystem:
/// - SIMD monotonic run detection + galloping/branchy/bitonic/in-place block merge (`arXiv:2509.24540`).
/// - Spike-resilient Cook-Kim disorder extraction (`Cook & Kim, 1980`) with bounded scratch splitting.
pub fn RunOps(comptime T: type) type {
    const Small = SmallSort(T);
    const Simd = SimdQSort(T);
    const min_vec: comptime_int = 16 / @sizeOf(T);
    const max_vec: comptime_int = 64 / @sizeOf(T);
    const VecLen: comptime_int = blk: {
        if (std.simd.suggestVectorLength(T)) |s| break :blk @min(@max(s, min_vec), max_vec);
        break :blk min_vec;
    };
    const Vec = @Vector(VecLen, T);
    const MaskVec = @Vector(VecLen, bool);

    return struct {
        const max_runs_count: u32 = 4;
        const Carry = struct { out: usize, pos: usize, len: usize, orig: u8 };
        const NoHooks = struct {};

        /// Single deep entry point for natural runs and nearly-sorted disorder repair.
        /// `Hooks` supplies `inline_base`, `inline_cap`, `sortRemainder(ctx, slice)`, and `sortInline(ctx, slice)`.
        pub fn tryAdaptiveSort(data: []T, scratch: []T, ctx: anytype, comptime Hooks: type) bool {
            assert(data.len >= 32);
            assert(scratch.len >= 1024);
            if (tryNaturalRuns(data, scratch, ctx, Hooks)) return true;
            if (data.len >= 128 and tryNearlySortedSplit(data, scratch, ctx, Hooks)) return true;
            assert(data.len >= 32);
            return false;
        }

        /// Standalone Cook-Kim entry point for adversarial spike-recovery unit tests.
        pub fn tryCookKim(data: []T, scratch: []T) bool {
            assert(data.len >= 128);
            assert(scratch.len >= 1024);
            if (!looksNearlyOrdered(data)) return false;
            return cookKimExtractAndMerge(data, scratch, {}, NoHooks);
        }

        /// Zero-recursion bounded-scratch merge of sorted `data[0..mid_in)` and `data[mid_in..]`.
        pub fn mergeRuns(data: []T, mid_in: usize, scratch: []T) void {
            assert(mid_in <= data.len);
            assert(scratch.len >= 64);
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
                    const tmp = scratch[0..right_len];
                    @memcpy(tmp, data[f.mid..hi]);
                    mergeRightFromTmp(data[lo..hi], left_len, tmp);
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

        // --- Binary Search, Gallop, Reverse & Rotate Primitives ---

        fn upperBound(slice: []const T, value: T) usize {
            var lo: usize = 0;
            var hi: usize = slice.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (!(value < slice[mid])) lo = mid + 1 else hi = mid;
            }
            assert(lo == hi);
            assert(lo <= slice.len);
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
            assert(lo == hi);
            assert(lo <= slice.len);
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
            const lo_idx = len - @min(step, len);
            const idx = lo_idx + upperBound(slice[lo_idx .. len - prev], value);
            assert(idx <= len);
            return len - idx;
        }

        fn reverseSlice(slice: []T) void {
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
            assert(lo <= hi);
            assert(hi <= slice.len);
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

        fn computeRotateSplit(data: []const T, lo: usize, mid: usize, hi: usize) struct { a: usize, b: usize } {
            const left_len = mid - lo;
            const right_len = hi - mid;
            assert(left_len > 0);
            assert(right_len > 0);
            if (left_len >= right_len) {
                const a = lo + left_len / 2;
                return .{ .a = a, .b = mid + lowerBound(data[mid..hi], data[a]) };
            }
            const b = mid + right_len / 2;
            return .{ .a = lo + upperBound(data[lo..mid], data[b]), .b = b };
        }

        // --- Buffered Left / Right Merge Engines (Gallop, 8-Key SIMD Skip, Bitonic, Scalar) ---

        fn mergeBufferedLeft(data: []T, mid: usize, scratch: []T) void {
            assert(mid > 0);
            assert(mid <= scratch.len);
            assert(mid < data.len);
            const tmp = scratch[0..mid];
            @memcpy(tmp, data[0..mid]);
            if (mid * 512 < data.len - mid) return mergeGallopLeft(data, tmp, mid);
            if (mid * 6 < data.len - mid) return mergeBranchyLeftNoAlias(data.ptr, data.len, tmp.ptr, mid);
            if (mid >= 8 and data.len - mid >= 8) return mergeBitonicLeft(data.ptr, data.len, tmp.ptr, mid);
            var a: usize = 0;
            var b: usize = mid;
            var dst: usize = 0;
            while (a < mid and b < data.len) : (dst += 1) {
                const take_a = !(data[b] < tmp[a]);
                data[dst] = if (take_a) tmp[a] else data[b];
                a += @intFromBool(take_a);
                b += @intFromBool(!take_a);
            }
            if (a < mid) @memcpy(data[dst .. dst + (mid - a)], tmp[a..mid]);
            assert(!(data[data.len - 1] < data[0]));
        }

        /// Unified right-to-left merge when `tmp` already holds the sorted right run (`data[mid..]`).
        fn mergeRightFromTmp(data: []T, mid: usize, tmp: []const T) void {
            assert(mid + tmp.len == data.len);
            assert(tmp.len > 0);
            if (mid == 0) {
                @memcpy(data, tmp);
                return;
            }
            if (tmp.len * 512 < mid) return mergeGallopRight(data, tmp, mid);
            if (tmp.len * 6 < mid) return mergeBranchyRightNoAlias(data.ptr, mid, tmp.ptr, tmp.len);
            if (mid >= 8 and tmp.len >= 8) return mergeBitonicRight(data.ptr, mid, tmp.ptr, tmp.len);
            mergeScalarRightNoAlias(data.ptr, mid, tmp.ptr, tmp.len);
        }

        fn mergeScalarRightNoAlias(noalias data: [*]T, mid: usize, noalias tmp: [*]const T, right_len: usize) void {
            assert(mid > 0);
            assert(right_len > 0);
            var a: usize = mid;
            var b: usize = right_len;
            var dst: usize = mid + right_len;
            while (a > 0 and b > 0) {
                dst -= 1;
                const take_a = tmp[b - 1] < data[a - 1];
                data[dst] = if (take_a) data[a - 1] else tmp[b - 1];
                a -= @intFromBool(take_a);
                b -= @intFromBool(!take_a);
            }
            if (b > 0) @memcpy(data[0..b], tmp[0..b]);
            assert(!(data[mid + right_len - 1] < data[0]));
        }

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
            assert(tmp.len > 0);
            assert(mid + tmp.len == data.len);
            var a: usize = mid;
            var b: usize = tmp.len;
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

        fn mergeBranchyLeftNoAlias(noalias data: [*]T, total_len: usize, noalias tmp: [*]const T, mid: usize) void {
            assert(mid > 0);
            assert(mid < total_len);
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

        fn mergeBranchyRightNoAlias(noalias data: [*]T, mid: usize, noalias tmp: [*]const T, right_len: usize) void {
            assert(mid > 0);
            assert(right_len > 0);
            var a: usize = mid;
            var b: usize = right_len;
            var dst: usize = mid + right_len;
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
            assert(!(data[mid + right_len - 1] < data[0]));
        }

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

        fn drainBitonicLeftTail(noalias data: [*]T, total_len: usize, noalias tmp: [*]const T, mid: usize, ai: usize, bi_in: usize, di_in: usize, c_buf: *const [8]T) void {
            assert(ai <= mid);
            assert(bi_in <= total_len);
            assert(di_in + 8 + (mid - ai) == bi_in);
            var di = di_in;
            var bi = bi_in;
            if (mid - ai < 8) {
                var tail_a: [16]T = undefined;
                const ta_len = 8 + (mid - ai);
                Small.mergeBranchless(c_buf[0..8], tmp[ai..mid], tail_a[0..ta_len]);
                var ti: usize = 0;
                while (ti < ta_len and bi < total_len) : (di += 1) {
                    const take_a = !(data[bi] < tail_a[ti]);
                    data[di] = if (take_a) tail_a[ti] else data[bi];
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

        fn drainBitonicRightTail(noalias data: [*]T, ai_in: usize, noalias tmp: [*]const T, bi: usize, di_in: usize, c_buf: *const [8]T) void {
            assert(di_in == ai_in + bi + 8 and (ai_in < 8 or bi < 8));
            if (bi < 8) {
                var tail_b: [16]T = undefined;
                const tb_len = 8 + bi;
                Small.mergeBranchless(tmp[0..bi], c_buf[0..8], tail_b[0..tb_len]);
                mergeScalarRightNoAlias(data, ai_in, &tail_b, tb_len);
                return;
            }
            var tail_a: [16]T = undefined;
            const ta_len = 8 + ai_in;
            Small.mergeBranchless(data[0..ai_in], c_buf[0..8], tail_a[0..ta_len]);
            Small.mergeBranchless(tail_a[0..ta_len], tmp[0..bi], data[0..di_in]);
        }

        // --- Single-Sweep In-Place Block Merge (`arXiv:2509.24540`) ---

        fn tryMergeBlocksInPlace(data: []T, mid: usize, scratch: []T) bool {
            assert(mid > 0);
            assert(mid < data.len);
            const max_blocks: usize = 8192;
            const meta_keys: usize = (max_blocks * 3 + @sizeOf(T) - 1) / @sizeOf(T);
            const block_sz: usize = if (data.len / 4096 <= max_blocks) 4096 else if (data.len / 8192 <= max_blocks) 8192 else 16384;
            if (scratch.len < 2 * block_sz + meta_keys) return false;
            const n_a = mid / block_sz;
            const n_b = (data.len - mid) / block_sz;
            const n_blks = n_a + n_b;
            if (n_a < 2 or n_b < 2 or n_blks > max_blocks or n_a > n_b * 16 or n_b > n_a * 16) return false;

            const rem_a = mid - n_a * block_sz;
            const rem_b = (data.len - mid) - n_b * block_sz;
            const body_len = n_blks * block_sz;
            const body = data[rem_a .. rem_a + body_len];
            const meta_bytes: [*]u8 = @ptrCast(scratch[2 * block_sz ..].ptr);
            const perm: [*]u16 = @ptrCast(@alignCast(meta_bytes));
            const orig: [*]u8 = meta_bytes + max_blocks * 2;

            buildBlockPermutation(body, block_sz, n_a, n_b, perm, orig);
            permuteBlocksCycleLeader(body, block_sz, n_blks, perm, scratch[block_sz .. 2 * block_sz]);
            sweepMergeBlocks(body, block_sz, n_blks, orig, scratch[0..block_sz]);
            if (rem_a > 0 and body[0] < data[rem_a - 1]) mergeBufferedLeft(data[0 .. rem_a + body_len], rem_a, scratch);
            const mid_b = rem_a + body_len;
            if (rem_b > 0 and data[mid_b] < data[mid_b - 1]) {
                const tmp = scratch[0..rem_b];
                @memcpy(tmp, data[mid_b..]);
                mergeRightFromTmp(data, mid_b, tmp);
            }
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        fn buildBlockPermutation(body: []const T, block_sz: usize, n_a: usize, n_b: usize, perm: [*]u16, orig: [*]u8) void {
            assert(n_a >= 2);
            assert(n_b >= 2);
            assert(block_sz >= 64);
            var ia: usize = 0;
            var ib: usize = 0;
            var k: usize = 0;
            while (ia < n_a and ib < n_b) : (k += 1) {
                const take_a = !(body[(n_a + ib) * block_sz] < body[ia * block_sz]);
                perm[k] = @intCast(if (take_a) ia else n_a + ib);
                orig[k] = @intFromBool(!take_a);
                ia += @intFromBool(take_a);
                ib += @intFromBool(!take_a);
            }
            while (ia < n_a) : ({ ia += 1; k += 1; }) { perm[k] = @intCast(ia); orig[k] = 0; }
            while (ib < n_b) : ({ ib += 1; k += 1; }) { perm[k] = @intCast(n_a + ib); orig[k] = 1; }
            assert(k == n_a + n_b);
        }

        fn permuteBlocksCycleLeader(body: []T, block_sz: usize, n_blks: usize, perm: [*]u16, swap_buf: []T) void {
            assert(n_blks >= 4);
            assert(swap_buf.len == block_sz);
            const done_bit: u16 = 0x8000;
            for (0..n_blks) |start| {
                if ((perm[start] & done_bit) != 0) continue;
                if (perm[start] == start) { perm[start] |= done_bit; continue; }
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
            assert(n_blks >= 4);
            assert(carry_buf.len == block_sz);
            var st = Carry{ .out = 0, .pos = 0, .len = 0, .orig = 0 };
            for (0..n_blks) |k| {
                const blk_start = k * block_sz;
                const blk_orig = orig[k];
                if (st.len == 0 or blk_orig == st.orig or !(body[blk_start] < carry_buf[st.pos + st.len - 1])) {
                    if (st.len > 0) {
                        @memcpy(body[st.out .. st.out + st.len], carry_buf[st.pos .. st.pos + st.len]);
                        st = .{ .out = st.out + st.len, .pos = 0, .len = 0, .orig = 0 };
                    }
                    assert(st.out == blk_start);
                    if (k + 1 >= n_blks or orig[k + 1] == blk_orig) {
                        st.out += block_sz;
                    } else {
                        @memcpy(carry_buf, body[blk_start .. blk_start + block_sz]);
                        st = .{ .out = st.out, .pos = 0, .len = block_sz, .orig = blk_orig };
                    }
                    continue;
                }
                st = mergeBlockPair(body.ptr, blk_start, block_sz, blk_orig, carry_buf, st);
                assert(st.out + st.len == (k + 1) * block_sz);
            }
            if (st.len > 0) {
                @memcpy(body[st.out .. st.out + st.len], carry_buf[st.pos .. st.pos + st.len]);
                st.out += st.len;
            }
            assert(st.out == n_blks * block_sz);
            assert(!(body[st.out - 1] < body[0]));
        }

        fn mergeBlockPair(body: [*]T, blk_off: usize, b_len: usize, blk_orig: u8, carry_buf: []T, st: Carry) Carry {
            assert(st.out + st.len == blk_off);
            assert(st.len > 0);
            assert(b_len >= 8);
            if (st.len * 6 < b_len) return mergeBlockBranchy(body, blk_off, b_len, blk_orig, carry_buf, st);
            if (st.len >= 8) return mergeBlockBitonic(body, blk_off, b_len, blk_orig, carry_buf, st);
            var out = st.out;
            var ci: usize = 0;
            var bi: usize = 0;
            while (ci < st.len and bi < b_len) : (out += 1) {
                const take_a = !(body[blk_off + bi] < carry_buf[st.pos + ci]);
                body[out] = if (take_a) carry_buf[st.pos + ci] else body[blk_off + bi];
                ci += @intFromBool(take_a);
                bi += @intFromBool(!take_a);
            }
            if (ci == st.len) {
                const rem = b_len - bi;
                @memcpy(carry_buf[0..rem], body[blk_off + bi .. blk_off + b_len]);
                return .{ .out = out, .pos = 0, .len = rem, .orig = blk_orig };
            }
            return .{ .out = out, .pos = st.pos + ci, .len = st.len - ci, .orig = st.orig };
        }

        fn mergeBlockBranchy(noalias body: [*]T, blk_off: usize, b_len: usize, blk_orig: u8, noalias carry_buf: []T, st: Carry) Carry {
            assert(st.out + st.len == blk_off);
            assert(st.len > 0);
            var out = st.out;
            var ci: usize = 0;
            var bi: usize = 0;
            while (ci < st.len and bi < b_len) {
                const cv = carry_buf[st.pos + ci];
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
            if (ci == st.len) {
                const rem = b_len - bi;
                @memcpy(carry_buf[0..rem], body[blk_off + bi .. blk_off + b_len]);
                assert(out + rem == blk_off + b_len);
                return .{ .out = out, .pos = 0, .len = rem, .orig = blk_orig };
            }
            assert(out + (st.len - ci) == blk_off + b_len);
            return .{ .out = out, .pos = st.pos + ci, .len = st.len - ci, .orig = st.orig };
        }

        fn mergeBlockBitonic(noalias body: [*]T, blk_off: usize, b_len: usize, blk_orig: u8, noalias carry_buf: []T, st: Carry) Carry {
            assert(st.out + st.len == blk_off);
            assert(st.len >= 8);
            assert(b_len >= 8);
            const init_m = Small.mergeBitonic8x8(carry_buf[st.pos..][0..8].*, body[blk_off..][0..8].*);
            body[st.out..][0..8].* = init_m.lo;
            var v_carry = init_m.hi;
            var out = st.out + 8;
            var ci: usize = 8;
            var bi: usize = 8;
            while (ci + 8 < st.len and bi + 8 < b_len) {
                const next: Small.Vec8 = if (!(body[blk_off + bi] < carry_buf[st.pos + ci])) blk: {
                    const v: Small.Vec8 = carry_buf[st.pos + ci ..][0..8].*;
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
            const res = drainBlockBitonicTail(body, out, blk_off, b_len, blk_orig, carry_buf, st, ci, bi, &vc);
            assert(res.out + res.len == blk_off + b_len);
            return res;
        }

        fn drainBlockBitonicTail(noalias body: [*]T, out_in: usize, blk_off: usize, b_len: usize, blk_orig: u8, noalias carry_buf: []T, st: Carry, ci_in: usize, bi_in: usize, vc: *const [8]T) Carry {
            assert(st.len - ci_in <= 8 or b_len - bi_in <= 8);
            const winner_is_blk = !(body[blk_off + b_len - 1] < carry_buf[st.pos + st.len - 1]);
            const stop_val = if (winner_is_blk) carry_buf[st.pos + st.len - 1] else body[blk_off + b_len - 1];
            var out = out_in;
            if (st.len - ci_in <= 8) {
                var rem_c: [16]T = undefined;
                const rc_len = 8 + (st.len - ci_in);
                Small.mergeBranchless(vc[0..8], carry_buf[st.pos + ci_in .. st.pos + st.len], rem_c[0..rc_len]);
                var rci: usize = 0;
                var bi = bi_in;
                while (rci < rc_len and bi < b_len and (!winner_is_blk or !(stop_val < rem_c[rci]))) : (out += 1) {
                    const take_a = !(body[blk_off + bi] < rem_c[rci]);
                    body[out] = if (take_a) rem_c[rci] else body[blk_off + bi];
                    rci += @intFromBool(take_a);
                    bi += @intFromBool(!take_a);
                }
                while (winner_is_blk and rci < rc_len and !(stop_val < rem_c[rci])) : ({ rci += 1; out += 1; }) body[out] = rem_c[rci];
                const rc_rem = rc_len - rci;
                @memcpy(carry_buf[0..rc_rem], rem_c[rci..rc_len]);
                if (!winner_is_blk) return .{ .out = out, .pos = 0, .len = rc_rem, .orig = st.orig };
                const b_rem = b_len - bi;
                @memcpy(carry_buf[rc_rem .. rc_rem + b_rem], body[blk_off + bi .. blk_off + b_len]);
                return .{ .out = out, .pos = 0, .len = rc_rem + b_rem, .orig = blk_orig };
            }
            var rem_b: [16]T = undefined;
            const rb_len = 8 + (b_len - bi_in);
            Small.mergeBranchless(vc[0..8], body[blk_off + bi_in .. blk_off + b_len], rem_b[0..rb_len]);
            var ci = ci_in;
            var rbi: usize = 0;
            while (ci < st.len and rbi < rb_len and (winner_is_blk or !(stop_val < rem_b[rbi]))) : (out += 1) {
                const take_a = !(rem_b[rbi] < carry_buf[st.pos + ci]);
                body[out] = if (take_a) carry_buf[st.pos + ci] else rem_b[rbi];
                ci += @intFromBool(take_a);
                rbi += @intFromBool(!take_a);
            }
            while (!winner_is_blk and rbi < rb_len and !(stop_val < rem_b[rbi])) : ({ rbi += 1; out += 1; }) body[out] = rem_b[rbi];
            const rb_rem = rb_len - rbi;
            if (winner_is_blk) {
                @memcpy(carry_buf[0..rb_rem], rem_b[rbi..rb_len]);
                return .{ .out = out, .pos = 0, .len = rb_rem, .orig = blk_orig };
            }
            assert(st.pos + ci >= rb_rem);
            const new_pos = st.pos + ci - rb_rem;
            @memcpy(carry_buf[new_pos .. st.pos + ci], rem_b[rbi..rb_len]);
            return .{ .out = out, .pos = new_pos, .len = rb_rem + (st.len - ci), .orig = st.orig };
        }

        // --- Natural Run Detection ---

        fn scanRunEnd(comptime descending: bool, data: []const T, start_idx: usize) usize {
            assert(start_idx < data.len);
            var p: usize = start_idx + 1;
            const probe_end = @min(data.len, p + 8);
            while (p < probe_end) : (p += 1) {
                if (if (comptime descending) data[p - 1] < data[p] else data[p] < data[p - 1]) return p;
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
                if (if (comptime descending) data[p - 1] < data[p] else data[p] < data[p - 1]) break;
            }
            assert(p > start_idx);
            assert(p <= data.len);
            return p;
        }

        fn tryNaturalRuns(data: []T, scratch: []T, ctx: anytype, comptime Hooks: type) bool {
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
            if (p < data.len) return handlePartialRun(data, scratch, ctx, Hooks, &bounds, &desc, p, run_count);
            finalizeRuns(data, scratch, bounds[0 .. run_count + 1], desc[0..run_count]);
            return true;
        }

        fn handlePartialRun(data: []T, scratch: []T, ctx: anytype, comptime Hooks: type, bounds: *[max_runs_count + 1]usize, desc: *[max_runs_count]bool, p: usize, run_count: u32) bool {
            assert(p < data.len);
            assert(run_count <= max_runs_count);
            if (run_count > 0 and p >= data.len / 2 and run_count < max_runs_count) {
                Hooks.sortRemainder(ctx, data[p..]);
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
                    Hooks.sortRemainder(ctx, data[0..start]);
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
            assert(runs >= 1);
            assert(runs <= max_runs_count);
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

        // --- Nearly-Sorted Detection, Iterative Split & Cook-Kim Repair ---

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

        fn refineOrderedBreaks(data: []const T) usize {
            assert(data.len >= 128);
            const probes: usize = @min(@as(usize, 256), data.len - 1);
            const step = (data.len - 1) / probes;
            assert(step >= 1);
            var breaks: usize = 0;
            for (0..probes) |i| breaks += @intFromBool(data[i * step + 1] < data[i * step]);
            return (breaks * 256) / probes;
        }

        fn tryNearlySortedSplit(data: []T, scratch: []T, ctx: anytype, comptime Hooks: type) bool {
            assert(data.len >= 128);
            assert(scratch.len >= 1024);
            if (!looksNearlyOrdered(data)) return false;
            const breaks = refineOrderedBreaks(data);
            const target_chunk: usize = (scratch.len * 192) / (1 + breaks);
            if (breaks <= 8) {
                if (data.len <= target_chunk) return cookKimExtractAndMerge(data, scratch, ctx, Hooks);
                splitOrderedIterative(true, data, scratch, target_chunk, ctx, Hooks);
            } else {
                if (data.len <= target_chunk) return cookKimScalarRepair(data, scratch, ctx, Hooks);
                splitOrderedIterative(false, data, scratch, target_chunk, ctx, Hooks);
            }
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        fn splitOrderedIterative(comptime batched: bool, data: []T, scratch: []T, target_chunk: usize, ctx: anytype, comptime Hooks: type) void {
            assert(data.len >= 128);
            assert(scratch.len >= 1024);
            const Range = struct { lo: usize, hi: usize };
            var stack: [64]Range = undefined;
            var sp: usize = 1;
            stack[0] = .{ .lo = 0, .hi = data.len };
            while (sp > 0) {
                sp -= 1;
                const cur = stack[sp];
                const slice = data[cur.lo..cur.hi];
                if (slice.len <= 64) { Small.sortSmall(slice); continue; }
                if (slice.len <= target_chunk or slice.len <= scratch.len) {
                    const ok = if (comptime batched) cookKimExtractAndMerge(slice, scratch, ctx, Hooks) else cookKimScalarRepair(slice, scratch, ctx, Hooks);
                    if (!ok) Hooks.sortRemainder(ctx, slice);
                    continue;
                }
                const a = slice[slice.len / 4];
                const b = slice[slice.len / 2];
                const c = slice[slice.len - 1 - slice.len / 4];
                const pivot = if (a < b) (if (b < c) b else if (a < c) c else a) else (if (a < c) a else if (b < c) c else b);
                const mid = partitionHoareLess(slice, pivot);
                const right_len = slice.len - mid;
                if (@min(mid, right_len) < slice.len / 8 or sp + 2 > stack.len) {
                    Hooks.sortRemainder(ctx, slice);
                    continue;
                }
                const left_r = Range{ .lo = cur.lo, .hi = cur.lo + mid };
                const right_r = Range{ .lo = cur.lo + mid, .hi = cur.hi };
                stack[sp] = if (mid >= right_len) left_r else right_r;
                stack[sp + 1] = if (mid >= right_len) right_r else left_r;
                sp += 2;
            }
            assert(sp == 0);
        }

        fn partitionHoareLess(slice: []T, pivot: T) usize {
            assert(slice.len >= 2);
            const Vec8 = @Vector(8, T);
            const pv: Vec8 = @splat(pivot);
            var i: usize = 0;
            var j: usize = slice.len;
            while (true) {
                while (i + 8 <= j) : (i += 8) {
                    if (!@reduce(.And, @as(Vec8, slice[i..][0..8].*) < pv)) break;
                }
                while (i < j and slice[i] < pivot) : (i += 1) {}
                while (j >= i + 8) : (j -= 8) {
                    if (@reduce(.Or, @as(Vec8, slice[j - 8 ..][0..8].*) < pv)) break;
                }
                while (j > i and !(slice[j - 1] < pivot)) : (j -= 1) {}
                if (i >= j) break;
                j -= 1;
                const tmp = slice[i];
                slice[i] = slice[j];
                slice[j] = tmp;
                i += 1;
            }
            assert(i == j);
            assert(i <= slice.len);
            return i;
        }

        inline fn stepCookKimScalar(data: []T, out_buf: []T, r: usize, kept_len: *usize, disp_len: *usize, consec_drops: *u32, max_displaced: usize) bool {
            const x = data[r];
            if (!(x < data[kept_len.* - 1])) {
                if (kept_len.* != r) data[kept_len.*] = x;
                kept_len.* += 1;
                consec_drops.* = 0;
                return true;
            }
            if (disp_len.* == max_displaced or !handleCookKimDrop(data, out_buf, x, kept_len, disp_len, consec_drops, max_displaced)) {
                @memcpy(data[kept_len.* .. kept_len.* + disp_len.*], out_buf[0..disp_len.*]);
                return false;
            }
            return true;
        }

        fn cookKimExtractAndMerge(data: []T, scratch: []T, ctx: anytype, comptime Hooks: type) bool {
            assert(data.len >= 32);
            assert(scratch.len >= 64);
            const has_hooks = comptime @TypeOf(ctx) != void;
            const inline_base: usize = if (comptime has_hooks) Hooks.inline_base else 0;
            const inline_cap: usize = if (comptime has_hooks) Hooks.inline_cap else 0;
            const use_inline = has_hooks and inline_cap >= 1024 and data.len <= inline_cap * 10;
            const out_buf = if (use_inline) scratch[inline_base .. inline_base + inline_cap] else scratch;
            const max_displaced = @min(out_buf.len, @max(data.len / 10, @as(usize, 32)));
            var kept_len: usize = 1;
            var disp_len: usize = 0;
            var consec_drops: u32 = 0;
            var r: usize = 1;
            const Vec8 = @Vector(8, T);
            const Mask8 = @Vector(8, bool);
            const inner_mask: Mask8 = .{ false, true, true, true, true, true, true, true };
            while (r + 8 <= data.len) {
                const cur_v: Vec8 = data[r..][0..8].*;
                const prev_v: Vec8 = data[r - 1 ..][0..8].*;
                const inner_bad = @select(bool, inner_mask, cur_v < prev_v, @as(Mask8, @splat(false)));
                if (!(cur_v[0] < data[kept_len - 1]) and !@reduce(.Or, inner_bad)) {
                    if (kept_len != r) data[kept_len..][0..8].* = cur_v;
                    kept_len += 8;
                    r += 8;
                    consec_drops = 0;
                    continue;
                }
                const stop = r + 8;
                while (r < stop) : (r += 1) {
                    if (!stepCookKimScalar(data, out_buf, r, &kept_len, &disp_len, &consec_drops, max_displaced)) return false;
                }
            }
            while (r < data.len) : (r += 1) {
                if (!stepCookKimScalar(data, out_buf, r, &kept_len, &disp_len, &consec_drops, max_displaced)) return false;
            }
            assert(kept_len + disp_len == data.len);
            if (disp_len == 0) return true;
            finishExtractedDisplaced(data, kept_len, disp_len, out_buf, scratch, use_inline, ctx, Hooks);
            return true;
        }

        fn finishExtractedDisplaced(data: []T, kept_len: usize, disp_len: usize, out_buf: []T, scratch: []T, use_inline: bool, ctx: anytype, comptime Hooks: type) void {
            assert(kept_len + disp_len == data.len);
            assert(disp_len > 0);
            if ((comptime @TypeOf(ctx) == void) or disp_len < 128) {
                Simd.sortInPlace(out_buf[0..disp_len]);
                mergeRightFromTmp(data, kept_len, out_buf[0..disp_len]);
                return;
            }
            if (use_inline) {
                Hooks.sortInline(ctx, out_buf[0..disp_len]);
                mergeRightFromTmp(data, kept_len, out_buf[0..disp_len]);
                return;
            }
            if (disp_len <= Hooks.inline_cap) {
                const inl = scratch[Hooks.inline_base .. Hooks.inline_base + disp_len];
                @memcpy(inl, out_buf[0..disp_len]);
                Hooks.sortInline(ctx, inl);
                mergeRightFromTmp(data, kept_len, inl);
                return;
            }
            @memcpy(data[kept_len..data.len], out_buf[0..disp_len]);
            Hooks.sortRemainder(ctx, data[kept_len..data.len]);
            @memcpy(scratch[0..disp_len], data[kept_len..data.len]);
            mergeRightFromTmp(data, kept_len, scratch[0..disp_len]);
            assert(!(data[data.len - 1] < data[0]));
        }

        inline fn handleCookKimDrop(data: []T, scratch: []T, x: T, kept_len: *usize, disp_len: *usize, consec_drops: *u32, max_displaced: usize) bool {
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

        fn cookKimScalarRepair(data: []T, scratch: []T, ctx: anytype, comptime Hooks: type) bool {
            assert(data.len >= 32);
            assert(scratch.len >= 64);
            const has_hooks = comptime @TypeOf(ctx) != void;
            const inline_base: usize = if (comptime has_hooks) Hooks.inline_base else 0;
            const inline_cap: usize = if (comptime has_hooks) Hooks.inline_cap else 0;
            const use_inline = has_hooks and inline_cap >= 1024 and data.len <= 131_072;
            const out_buf = if (use_inline) scratch[inline_base .. inline_base + inline_cap] else scratch;
            const budget = @min(out_buf.len, @max(data.len / 6, @as(usize, 32)));
            const res = extractScalarNoAlias(data.ptr, data.len, out_buf.ptr, budget);
            if (!res.ok) return false;
            const disp_len = data.len - res.kept;
            if (disp_len == 0) return true;
            finishExtractedDisplaced(data, res.kept, disp_len, out_buf, scratch, use_inline, ctx, Hooks);
            assert(!(data[data.len - 1] < data[0]));
            return true;
        }

        fn extractScalarNoAlias(noalias data: [*]T, n: usize, noalias scratch: [*]T, budget: usize) struct { ok: bool, kept: usize } {
            assert(n >= 32);
            assert(budget >= 32);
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
    };
}
