const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const KeyOps = @import("keys.zig").KeyOps;
const Intervals = @import("keys.zig").Intervals;

/// IPS4o/IPS2Ra-inspired in-place block scatter + double-buffered cycle-leader
/// permutation + exact margin cleanup.
/// - Zero dynamic allocations (reuses caller's fixed workspace slices).
/// - Zero recursion, zero 3-way fragment swaps, full `usize` block-index cursors (no narrowing).
/// - Lean register-resident 4x classify loop with cold non-inlined block flush (0 induction spills).
/// - Supports fused sampled outlier peeling (bucket 0 = below low, bucket B+1 = above high).
pub fn BlockScatter(comptime T: type, comptime block_keys_count: u32, comptime total_buckets_max: u32) type {
    comptime {
        assert(std.math.isPowerOfTwo(block_keys_count));
        assert(block_keys_count >= 32);
        assert(total_buckets_max >= 4);
    }

    const Ops = KeyOps(T);
    const Iv = Intervals(T);

    return struct {
        pub const block_keys: usize = block_keys_count;
        const block_mask: usize = block_keys - 1;

        pub const Scratch = struct {
            staging: []T,
            bucket_counts: *[total_buckets_max]usize,
            bucket_starts: *[total_buckets_max + 1]usize,
            frag_lens: *[total_buckets_max]u32,
            write_blks: *[total_buckets_max]usize,
            read_end_blks: *[total_buckets_max]usize,
            swap_bufs: *[2][block_keys_count]T,
            overflow_buf: *[block_keys_count]T,
        };

        pub const Result = struct {
            total_buckets: u32,
            observed_min: T,
            observed_max: T,
        };

        inline fn alignUp(x: usize) usize {
            return (x + block_mask) & ~block_mask;
        }

        inline fn classifyIntFast(comptime use_mulh: bool, d: Ops.Unsigned, shift: Ops.ShiftInt, recip: Ops.Unsigned) u32 {
            if (comptime use_mulh) {
                if (comptime @sizeOf(T) == 8) {
                    return @intCast((@as(u128, d) * @as(u128, recip)) >> 64);
                }
                return @intCast((@as(u64, d) * @as(u64, recip)) >> 32);
            }
            return @intCast(d >> shift);
        }

        inline fn classifyOneFloat(comptime sampled: bool, iv: Iv, x: T, obs_min: *T, obs_max: *T) u32 {
            if (comptime sampled) {
                if (x < iv.low) {
                    @branchHint(.unlikely);
                    if (x < obs_min.*) obs_min.* = x;
                    return 0;
                }
                if (iv.high < x) {
                    @branchHint(.unlikely);
                    if (obs_max.* < x) obs_max.* = x;
                    return iv.bins_count + 1;
                }
                return iv.classify(x) + 1;
            }
            return iv.classify(x);
        }

        inline fn classifyReadOnly(comptime sampled: bool, iv: Iv, x: T) u32 {
            if (comptime sampled) {
                if (x < iv.low) {
                    @branchHint(.unlikely);
                    return 0;
                }
                if (iv.high < x) {
                    @branchHint(.unlikely);
                    return iv.bins_count + 1;
                }
                return iv.classify(x) + 1;
            }
            return iv.classify(x);
        }

        /// Executes full in-place block scatter, cycle-leader permutation, and margin cleanup.
        /// Bucket boundaries are written into `ws.bucket_starts[0 .. result.total_buckets + 1]`.
        pub fn partition(comptime sampled: bool, src: []T, iv: Iv, ws: Scratch) Result {
            const total_buckets: u32 = iv.bins_count + (if (comptime sampled) 2 else 0);
            assert(total_buckets >= 2 and total_buckets <= total_buckets_max);
            assert(ws.staging.len >= @as(usize, total_buckets) * block_keys);
            assert(src.len > block_keys);

            var obs_min: T = iv.low;
            var obs_max: T = iv.high;
            const flushed_end = dispatchClassify(sampled, src, iv, total_buckets, ws, &obs_min, &obs_max);
            const overflow_bucket = setupPointers(src.len, flushed_end, total_buckets, ws);
            const has_overflow = permuteBlocks(sampled, src, iv, total_buckets, ws);
            writeMargins(src, total_buckets, overflow_bucket, has_overflow, ws);

            assert(ws.bucket_starts[0] == 0 and ws.bucket_starts[total_buckets] == src.len);
            return .{
                .total_buckets = total_buckets,
                .observed_min = obs_min,
                .observed_max = obs_max,
            };
        }

        fn dispatchClassify(
            comptime sampled: bool,
            src: []T,
            iv: Iv,
            total_buckets: u32,
            ws: Scratch,
            obs_min: *T,
            obs_max: *T,
        ) usize {
            assert(total_buckets <= total_buckets_max);
            @memset(ws.bucket_counts[0..total_buckets], 0);
            @memset(ws.frag_lens[0..total_buckets], 0);
            const flushed = if (comptime Ops.is_float)
                @call(.never_inline, classifyLocallyFloat, .{ sampled, src, iv, ws, obs_min, obs_max })
            else if (iv.use_mulh)
                @call(.never_inline, classifyLocallyInt, .{ sampled, true, src, iv, ws, obs_min, obs_max })
            else
                @call(.never_inline, classifyLocallyInt, .{ sampled, false, src, iv, ws, obs_min, obs_max });
            for (0..total_buckets) |b| ws.bucket_counts[b] += ws.frag_lens[b];
            assert(flushed <= src.len and (flushed & block_mask) == 0);
            return flushed;
        }

        fn flushBlockCold(noalias src_ptr: [*]T, write_pos: *usize, noalias staging_ptr: [*]const T, b: u32, noalias counts: [*]usize) void {
            @branchHint(.cold);
            assert(b < total_buckets_max);
            const base: usize = @as(usize, b) * block_keys;
            @memcpy(src_ptr[write_pos.* .. write_pos.* + block_keys], staging_ptr[base .. base + block_keys]);
            write_pos.* += block_keys;
            counts[b] += block_keys;
            assert((write_pos.* & block_mask) == 0);
        }

        inline fn pushColdFlush(
            noalias src_ptr: [*]T,
            x: T,
            b: u32,
            write_pos: *usize,
            noalias staging_ptr: [*]T,
            noalias flens: [*]u32,
            noalias counts: [*]usize,
        ) void {
            var len = flens[b];
            if (len == block_keys_count) {
                @branchHint(.unlikely);
                @call(.never_inline, flushBlockCold, .{ src_ptr, write_pos, staging_ptr, b, counts });
                len = 0;
            }
            staging_ptr[@as(usize, b) * block_keys + len] = x;
            flens[b] = len + 1;
        }

        fn classifyOutlierInt(x: T, d: Ops.Unsigned, span: Ops.Unsigned, iv: Iv, comptime use_mulh: bool, lmin: *T, lmax: *T) u32 {
            @branchHint(.cold);
            assert(iv.bins_count >= 2);
            if (d > span) {
                if (x < iv.low) {
                    if (x < lmin.*) lmin.* = x;
                    return 0;
                }
                if (lmax.* < x) lmax.* = x;
                return iv.bins_count + 1;
            }
            const res = classifyIntFast(use_mulh, d, iv.shift_bits, iv.recip) + 1;
            assert(res <= iv.bins_count);
            return res;
        }

        inline fn classify4Int(
            comptime sampled: bool,
            comptime use_mulh: bool,
            x: [4]T,
            low_u: Ops.Unsigned,
            span: Ops.Unsigned,
            iv: Iv,
            lmin: *T,
            lmax: *T,
        ) [4]u32 {
            assert(iv.bins_count >= 2);
            const d0: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(x[0])) -% low_u;
            const d1: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(x[1])) -% low_u;
            const d2: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(x[2])) -% low_u;
            const d3: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(x[3])) -% low_u;
            if (comptime sampled) {
                if ((d0 > span) or (d1 > span) or (d2 > span) or (d3 > span)) {
                    @branchHint(.unlikely);
                    return .{
                        classifyOutlierInt(x[0], d0, span, iv, use_mulh, lmin, lmax),
                        classifyOutlierInt(x[1], d1, span, iv, use_mulh, lmin, lmax),
                        classifyOutlierInt(x[2], d2, span, iv, use_mulh, lmin, lmax),
                        classifyOutlierInt(x[3], d3, span, iv, use_mulh, lmin, lmax),
                    };
                }
                return .{
                    classifyIntFast(use_mulh, d0, iv.shift_bits, iv.recip) + 1,
                    classifyIntFast(use_mulh, d1, iv.shift_bits, iv.recip) + 1,
                    classifyIntFast(use_mulh, d2, iv.shift_bits, iv.recip) + 1,
                    classifyIntFast(use_mulh, d3, iv.shift_bits, iv.recip) + 1,
                };
            }
            const res = [4]u32{
                classifyIntFast(use_mulh, d0, iv.shift_bits, iv.recip),
                classifyIntFast(use_mulh, d1, iv.shift_bits, iv.recip),
                classifyIntFast(use_mulh, d2, iv.shift_bits, iv.recip),
                classifyIntFast(use_mulh, d3, iv.shift_bits, iv.recip),
            };
            assert(res[0] < iv.bins_count and res[3] < iv.bins_count);
            return res;
        }

        fn classifyLocallyInt(
            comptime sampled: bool,
            comptime use_mulh: bool,
            src: []T,
            iv: Iv,
            ws: Scratch,
            obs_min: *T,
            obs_max: *T,
        ) usize {
            assert(src.len > block_keys and iv.bins_count >= 2);
            const res = if (comptime builtin.cpu.arch == .x86_64)
                classifyInt1xNoAlias(sampled, use_mulh, src.ptr, src.len, ws.staging.ptr, ws.frag_lens, ws.bucket_counts, iv, obs_min, obs_max)
            else
                classifyInt4xNoAlias(sampled, use_mulh, src.ptr, src.len, ws.staging.ptr, ws.frag_lens, ws.bucket_counts, iv, obs_min, obs_max);
            assert(res <= src.len);
            return res;
        }

        /// Lean 1x register-resident classify loop for 16-GPR x86-64 with explicit LLVM `noalias`.
        fn classifyInt1xNoAlias(
            comptime sampled: bool,
            comptime use_mulh: bool,
            noalias src_ptr: [*]T,
            n: usize,
            noalias staging_ptr: [*]T,
            noalias flens: [*]u32,
            noalias counts: [*]usize,
            iv: Iv,
            obs_min: *T,
            obs_max: *T,
        ) usize {
            assert(n > block_keys and iv.bins_count >= 2);
            const low_u = iv.sortable_low;
            const span: Ops.Unsigned = Ops.distance(iv.high, iv.low);
            var lmin = obs_min.*;
            var lmax = obs_max.*;
            var write_pos: usize = 0;
            for (0..n) |i| {
                const x = src_ptr[i];
                const d: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(x)) -% low_u;
                const b = if (comptime sampled) blk: {
                    if (d > span) {
                        @branchHint(.unlikely);
                        break :blk classifyOutlierInt(x, d, span, iv, use_mulh, &lmin, &lmax);
                    }
                    break :blk classifyIntFast(use_mulh, d, iv.shift_bits, iv.recip) + 1;
                } else classifyIntFast(use_mulh, d, iv.shift_bits, iv.recip);
                pushColdFlush(src_ptr, x, b, &write_pos, staging_ptr, flens, counts);
            }
            obs_min.* = lmin;
            obs_max.* = lmax;
            assert(write_pos <= n and !(obs_max.* < obs_min.*));
            return write_pos;
        }

        /// 4x-unrolled same-bucket-batched classify loop for 31-GPR ARM64 with explicit LLVM `noalias`.
        fn classifyInt4xNoAlias(
            comptime sampled: bool,
            comptime use_mulh: bool,
            noalias src_ptr: [*]T,
            n: usize,
            noalias staging_ptr: [*]T,
            noalias flens: [*]u32,
            noalias counts: [*]usize,
            iv: Iv,
            obs_min: *T,
            obs_max: *T,
        ) usize {
            assert(n > block_keys and iv.bins_count >= 2);
            const low_u = iv.sortable_low;
            const span: Ops.Unsigned = Ops.distance(iv.high, iv.low);
            var lmin = obs_min.*;
            var lmax = obs_max.*;
            var write_pos: usize = 0;
            var i: usize = 0;

            while (i + 4 <= n) : (i += 4) {
                const x = [4]T{ src_ptr[i], src_ptr[i + 1], src_ptr[i + 2], src_ptr[i + 3] };
                const b = classify4Int(sampled, use_mulh, x, low_u, span, iv, &lmin, &lmax);
                if (((b[0] ^ b[1]) | (b[2] ^ b[3]) | (b[0] ^ b[2])) == 0) {
                    const len = flens[b[0]];
                    if (len + 4 <= block_keys_count) {
                        const base: usize = @as(usize, b[0]) * block_keys + len;
                        staging_ptr[base] = x[0];
                        staging_ptr[base + 1] = x[1];
                        staging_ptr[base + 2] = x[2];
                        staging_ptr[base + 3] = x[3];
                        flens[b[0]] = len + 4;
                        continue;
                    }
                }
                pushColdFlush(src_ptr, x[0], b[0], &write_pos, staging_ptr, flens, counts);
                pushColdFlush(src_ptr, x[1], b[1], &write_pos, staging_ptr, flens, counts);
                pushColdFlush(src_ptr, x[2], b[2], &write_pos, staging_ptr, flens, counts);
                pushColdFlush(src_ptr, x[3], b[3], &write_pos, staging_ptr, flens, counts);
            }
            while (i < n) : (i += 1) {
                const x = src_ptr[i];
                const d: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(x)) -% low_u;
                const b = if (comptime sampled)
                    classifyOutlierInt(x, d, span, iv, use_mulh, &lmin, &lmax)
                else
                    classifyIntFast(use_mulh, d, iv.shift_bits, iv.recip);
                pushColdFlush(src_ptr, x, b, &write_pos, staging_ptr, flens, counts);
            }
            obs_min.* = lmin;
            obs_max.* = lmax;
            assert(write_pos <= n and !(obs_max.* < obs_min.*));
            return write_pos;
        }

        fn classifyLocallyFloat(
            comptime sampled: bool,
            src: []T,
            iv: Iv,
            ws: Scratch,
            obs_min: *T,
            obs_max: *T,
        ) usize {
            assert(src.len > block_keys);
            const res = classifyFloatNoAlias(sampled, src.ptr, src.len, ws.staging.ptr, ws.frag_lens, ws.bucket_counts, iv, obs_min, obs_max);
            assert(res <= src.len);
            return res;
        }

        fn classifyFloatNoAlias(
            comptime sampled: bool,
            noalias src_ptr: [*]T,
            n: usize,
            noalias staging_ptr: [*]T,
            noalias flens: [*]u32,
            noalias counts: [*]usize,
            iv: Iv,
            obs_min: *T,
            obs_max: *T,
        ) usize {
            assert(n > block_keys);
            var lmin = obs_min.*;
            var lmax = obs_max.*;
            var write_pos: usize = 0;
            var i: usize = 0;
            if (comptime builtin.cpu.arch != .x86_64) {
                while (i + 4 <= n) : (i += 4) {
                    const x0 = src_ptr[i];
                    const x1 = src_ptr[i + 1];
                    const x2 = src_ptr[i + 2];
                    const x3 = src_ptr[i + 3];
                    const b0 = classifyOneFloat(sampled, iv, x0, &lmin, &lmax);
                    const b1 = classifyOneFloat(sampled, iv, x1, &lmin, &lmax);
                    const b2 = classifyOneFloat(sampled, iv, x2, &lmin, &lmax);
                    const b3 = classifyOneFloat(sampled, iv, x3, &lmin, &lmax);
                    pushColdFlush(src_ptr, x0, b0, &write_pos, staging_ptr, flens, counts);
                    pushColdFlush(src_ptr, x1, b1, &write_pos, staging_ptr, flens, counts);
                    pushColdFlush(src_ptr, x2, b2, &write_pos, staging_ptr, flens, counts);
                    pushColdFlush(src_ptr, x3, b3, &write_pos, staging_ptr, flens, counts);
                }
            }
            while (i < n) : (i += 1) {
                const x = src_ptr[i];
                const b = classifyOneFloat(sampled, iv, x, &lmin, &lmax);
                pushColdFlush(src_ptr, x, b, &write_pos, staging_ptr, flens, counts);
            }
            obs_min.* = lmin;
            obs_max.* = lmax;
            assert(write_pos <= n and !(obs_max.* < obs_min.*));
            return write_pos;
        }

        pub fn setupPointers(n: usize, flushed_end: usize, total_buckets: u32, ws: Scratch) ?u32 {
            assert(flushed_end <= n and total_buckets <= total_buckets_max);
            var sum: usize = 0;
            ws.bucket_starts[0] = 0;
            var overflow_bucket: ?u32 = null;
            for (0..total_buckets) |b| {
                const count = ws.bucket_counts[b];
                if (count > block_keys) overflow_bucket = @intCast(b);
                sum += count;
                ws.bucket_starts[b + 1] = sum;
            }
            assert(sum == n);

            const flushed_blks: usize = flushed_end / block_keys;
            for (0..total_buckets) |b| {
                const start_blk: usize = alignUp(ws.bucket_starts[b]) / block_keys;
                const stop_blk: usize = alignUp(ws.bucket_starts[b + 1]) / block_keys;
                ws.write_blks[b] = start_blk;
                ws.read_end_blks[b] = if (start_blk >= flushed_blks)
                    start_blk
                else
                    @min(stop_blk, flushed_blks);
                assert(ws.read_end_blks[b] >= ws.write_blks[b]);
            }
            return overflow_bucket;
        }

        fn permuteBlocks(
            comptime sampled: bool,
            src: []T,
            iv: Iv,
            total_buckets: u32,
            ws: Scratch,
        ) bool {
            assert(total_buckets <= total_buckets_max);
            const max_blk: usize = src.len / block_keys;
            var has_overflow: bool = false;

            for (0..total_buckets) |read_b| {
                while (ws.read_end_blks[read_b] > ws.write_blks[read_b]) {
                    ws.read_end_blks[read_b] -= 1;
                    const src_blk = ws.read_end_blks[read_b];
                    const src_off: usize = src_blk * block_keys;
                    @memcpy(&ws.swap_bufs[0], src[src_off .. src_off + block_keys]);
                    var dest_b = classifyReadOnly(sampled, iv, ws.swap_bufs[0][0]);
                    var cur_swap: u1 = 0;

                    while (true) {
                        const step = advanceSwapStep(
                            sampled,
                            src,
                            iv,
                            dest_b,
                            cur_swap,
                            max_blk,
                            ws,
                            &has_overflow,
                        );
                        if (step) |next_b| {
                            dest_b = next_b;
                            cur_swap = 1 - cur_swap;
                        } else break;
                    }
                }
            }
            assert(ws.read_end_blks[total_buckets - 1] <= ws.write_blks[total_buckets - 1]);
            return has_overflow;
        }

        inline fn advanceSwapStep(
            comptime sampled: bool,
            src: []T,
            iv: Iv,
            dest_b: u32,
            cur_swap: u1,
            max_blk: usize,
            ws: Scratch,
            has_overflow: *bool,
        ) ?u32 {
            assert(dest_b < total_buckets_max);
            while (true) {
                const w_blk = ws.write_blks[dest_b];
                ws.write_blks[dest_b] = w_blk + 1;
                if (w_blk >= ws.read_end_blks[dest_b]) {
                    if (w_blk >= max_blk) {
                        assert(!has_overflow.*);
                        @memcpy(ws.overflow_buf, &ws.swap_bufs[cur_swap]);
                        has_overflow.* = true;
                        return null;
                    }
                    const dst_off: usize = w_blk * block_keys;
                    @memcpy(src[dst_off .. dst_off + block_keys], &ws.swap_bufs[cur_swap]);
                    return null;
                }
                const dst_off: usize = w_blk * block_keys;
                const incumbent_b = classifyReadOnly(sampled, iv, src[dst_off]);
                if (incumbent_b == dest_b) continue;
                @memcpy(&ws.swap_bufs[1 - cur_swap], src[dst_off .. dst_off + block_keys]);
                @memcpy(src[dst_off .. dst_off + block_keys], &ws.swap_bufs[cur_swap]);
                return incumbent_b;
            }
        }

        fn writeMargins(
            src: []T,
            total_buckets: u32,
            overflow_bucket: ?u32,
            has_overflow: bool,
            ws: Scratch,
        ) void {
            assert(total_buckets <= total_buckets_max);
            if (has_overflow) assert(overflow_bucket != null);
            for (0..total_buckets) |b| {
                const bstart = ws.bucket_starts[b];
                const bend = ws.bucket_starts[b + 1];
                if (bstart == bend) continue;
                const aligned_start = alignUp(bstart);
                const bwrite: usize = ws.write_blks[b] * block_keys;
                const frag_len: usize = ws.frag_lens[b];
                const frag = ws.staging[b * block_keys .. b * block_keys + frag_len];
                const is_ovf = has_overflow and overflow_bucket.? == @as(u32, @intCast(b));
                writeOneBucketMargin(src, bstart, bend, aligned_start, bwrite, frag, is_ovf, ws.overflow_buf);
            }
        }

        fn writeOneBucketMargin(
            src: []T,
            bstart: usize,
            bend: usize,
            aligned_start: usize,
            bwrite: usize,
            frag: []const T,
            is_ovf: bool,
            overflow_buf: *const [block_keys_count]T,
        ) void {
            assert(bstart < bend and bend <= src.len);
            if (is_ovf) {
                const head_gap = aligned_start - bstart;
                const tail_from_ovf = block_keys - head_gap;
                const tail_base = bwrite - block_keys;
                assert(tail_base + tail_from_ovf + frag.len == bend);
                @memcpy(src[bstart..aligned_start], overflow_buf[0..head_gap]);
                @memcpy(src[tail_base .. tail_base + tail_from_ovf], overflow_buf[head_gap..block_keys]);
                @memcpy(src[tail_base + tail_from_ovf .. bend], frag);
            } else if (bwrite > aligned_start and bwrite > bend) {
                const excess = bwrite - bend;
                assert(bwrite <= src.len);
                assert(bstart + excess + frag.len == aligned_start);
                @memcpy(src[bstart .. bstart + excess], src[bend..bwrite]);
                @memcpy(src[bstart + excess .. aligned_start], frag);
            } else if (bwrite == aligned_start) {
                assert(frag.len == bend - bstart);
                @memcpy(src[bstart..bend], frag);
            } else {
                const head_gap = aligned_start - bstart;
                assert(head_gap <= frag.len);
                assert(bwrite + (frag.len - head_gap) == bend);
                @memcpy(src[bstart..aligned_start], frag[0..head_gap]);
                @memcpy(src[bwrite..bend], frag[head_gap..]);
            }
        }

        pub const cdf_segments: u32 = 2048;

        pub const CdfSeg = extern struct {
            base: u32,
            delta: u32,
        };

        pub const CdfModel = struct {
            low: T,
            high: T,
            low_u: Ops.Unsigned,
            span: Ops.Unsigned,
            recip: Ops.Unsigned,
            bins_count: u32,
            lut: *const [cdf_segments]CdfSeg,
        };

        /// Builds a provably monotonic 2,048-segment fixed-point Piecewise-Linear CDF (`16 KiB` in L1D)
        /// from a raw sample slice (`1024..4096` keys): zero floats, zero branches, exact range `[0, B-1]`.
        pub fn buildCdfModel(
            sample: []const T,
            low: T,
            high: T,
            bins_count: u32,
            lut: *[cdf_segments]CdfSeg,
            seg_counts: *[cdf_segments]u32,
        ) ?CdfModel {
            assert(sample.len >= 256 and bins_count >= 2 and bins_count <= total_buckets_max - 2);
            if (!(low < high)) return null;
            const low_u: Ops.Unsigned = if (comptime Ops.is_float) Ops.toSortable(low) else @bitCast(low);
            const span: Ops.Unsigned = Ops.distance(high, low);
            if (span < cdf_segments) return null;
            const recip: Ops.Unsigned = if (comptime @sizeOf(T) == 8)
                @intCast((@as(u128, cdf_segments) << 64) / (@as(u128, span) + 1))
            else
                @intCast((@as(u64, cdf_segments) << 32) / (@as(u64, span) + 1));
            @memset(seg_counts, 0);
            var total_core: u64 = 0;
            for (sample) |x| {
                const xu: Ops.Unsigned = if (comptime Ops.is_float) Ops.toSortable(x) else @bitCast(x);
                const d: Ops.Unsigned = xu -% low_u;
                if (d <= span) {
                    const seg_idx: usize = @intCast(fixedPos(d, recip) >> 32);
                    seg_counts[seg_idx] += 1;
                    total_core += 1;
                }
            }
            if (total_core < 64) return null;
            const max_coord: u64 = (@as(u64, bins_count) << 16) - 1;
            var prefix: u64 = 0;
            var prev_coord: u32 = 0;
            for (0..cdf_segments) |k| {
                prefix += seg_counts[k];
                const next_coord: u32 = @intCast((prefix * max_coord) / total_core);
                lut[k] = .{ .base = prev_coord, .delta = next_coord - prev_coord };
                prev_coord = next_coord;
            }
            assert(lut[0].base == 0 and prev_coord == max_coord);
            assert(prefix == total_core);
            return .{ .low = low, .high = high, .low_u = low_u, .span = span, .recip = recip, .bins_count = bins_count, .lut = lut };
        }

        inline fn fixedPos(d: Ops.Unsigned, recip: Ops.Unsigned) u64 {
            assert(recip > 0);
            if (comptime @sizeOf(T) == 8) {
                return @intCast((@as(u128, d) * @as(u128, recip)) >> 32);
            }
            return @as(u64, d) * @as(u64, recip);
        }

        inline fn classifyCdfCore(d: Ops.Unsigned, recip: Ops.Unsigned, noalias lut: [*]const CdfSeg) u32 {
            const p = fixedPos(d, recip);
            const seg_idx: usize = @intCast(p >> 32);
            assert(seg_idx < cdf_segments);
            const seg = lut[seg_idx];
            const frac: u64 = @as(u32, @truncate(p));
            return (seg.base + @as(u32, @intCast((frac * @as(u64, seg.delta)) >> 32))) >> 16;
        }

        inline fn classifyCdfReadOnly(comptime sampled: bool, m: CdfModel, x: T) u32 {
            const xu: Ops.Unsigned = if (comptime Ops.is_float) Ops.toSortable(x) else @bitCast(x);
            const d: Ops.Unsigned = xu -% m.low_u;
            if (comptime sampled) {
                if (d > m.span) {
                    @branchHint(.unlikely);
                    return if (x < m.low) 0 else m.bins_count + 1;
                }
                const res = classifyCdfCore(d, m.recip, m.lut) + 1;
                assert(res <= m.bins_count);
                return res;
            }
            const res = classifyCdfCore(d, m.recip, m.lut);
            assert(res < m.bins_count);
            return res;
        }

        /// Branchless 4-op Learned Piecewise-Linear CDF block partition (reuses cycle-leader permute & margins).
        pub fn partitionCdf(comptime sampled: bool, src: []T, m: CdfModel, ws: Scratch) u32 {
            const total_buckets: u32 = m.bins_count + (if (comptime sampled) 2 else 0);
            assert(total_buckets >= 2 and total_buckets <= total_buckets_max);
            assert(ws.staging.len >= @as(usize, total_buckets) * block_keys and src.len > block_keys);
            @memset(ws.bucket_counts[0..total_buckets], 0);
            @memset(ws.frag_lens[0..total_buckets], 0);
            const flushed = @call(.never_inline, classifyCdfNoAlias, .{
                sampled, src.ptr, src.len, ws.staging.ptr, ws.frag_lens, ws.bucket_counts, m,
            });
            for (0..total_buckets) |b| ws.bucket_counts[b] += ws.frag_lens[b];
            const overflow_bucket = setupPointers(src.len, flushed, total_buckets, ws);
            const has_overflow = permuteBlocksCdf(sampled, src, m, total_buckets, ws);
            writeMargins(src, total_buckets, overflow_bucket, has_overflow, ws);
            assert(ws.bucket_starts[0] == 0 and ws.bucket_starts[total_buckets] == src.len);
            return total_buckets;
        }

        fn classifyCdfNoAlias(
            comptime sampled: bool,
            noalias src_ptr: [*]T,
            n: usize,
            noalias staging_ptr: [*]T,
            noalias flens: [*]u32,
            noalias counts: [*]usize,
            m: CdfModel,
        ) usize {
            assert(n > block_keys and m.bins_count >= 2);
            const low_u = m.low_u;
            const span = m.span;
            const recip = m.recip;
            const lut: [*]const CdfSeg = m.lut;
            var write_pos: usize = 0;
            for (0..n) |i| {
                const x = src_ptr[i];
                const xu: Ops.Unsigned = if (comptime Ops.is_float) Ops.toSortable(x) else @bitCast(x);
                const d: Ops.Unsigned = xu -% low_u;
                const b: u32 = if (comptime sampled) blk: {
                    if (d > span) {
                        @branchHint(.unlikely);
                        break :blk if (x < m.low) 0 else m.bins_count + 1;
                    }
                    break :blk classifyCdfCore(d, recip, lut) + 1;
                } else classifyCdfCore(d, recip, lut);
                pushColdFlush(src_ptr, x, b, &write_pos, staging_ptr, flens, counts);
            }
            assert(write_pos <= n and (write_pos & block_mask) == 0);
            return write_pos;
        }

        fn permuteBlocksCdf(comptime sampled: bool, src: []T, m: CdfModel, total_buckets: u32, ws: Scratch) bool {
            assert(total_buckets <= total_buckets_max);
            const max_blk: usize = src.len / block_keys;
            var has_overflow: bool = false;
            for (0..total_buckets) |read_b| {
                while (ws.read_end_blks[read_b] > ws.write_blks[read_b]) {
                    ws.read_end_blks[read_b] -= 1;
                    const src_off: usize = ws.read_end_blks[read_b] * block_keys;
                    @memcpy(&ws.swap_bufs[0], src[src_off .. src_off + block_keys]);
                    var dest_b = classifyCdfReadOnly(sampled, m, ws.swap_bufs[0][0]);
                    var cur_swap: u1 = 0;
                    while (true) {
                        const w_blk = ws.write_blks[dest_b];
                        ws.write_blks[dest_b] = w_blk + 1;
                        if (w_blk >= ws.read_end_blks[dest_b]) {
                            if (w_blk >= max_blk) {
                                assert(!has_overflow);
                                @memcpy(ws.overflow_buf, &ws.swap_bufs[cur_swap]);
                                has_overflow = true;
                            } else {
                                @memcpy(src[w_blk * block_keys .. (w_blk + 1) * block_keys], &ws.swap_bufs[cur_swap]);
                            }
                            break;
                        }
                        const dst_off: usize = w_blk * block_keys;
                        const inc_b = classifyCdfReadOnly(sampled, m, src[dst_off]);
                        if (inc_b == dest_b) continue;
                        @memcpy(&ws.swap_bufs[1 - cur_swap], src[dst_off .. dst_off + block_keys]);
                        @memcpy(src[dst_off .. dst_off + block_keys], &ws.swap_bufs[cur_swap]);
                        dest_b = inc_b;
                        cur_swap = 1 - cur_swap;
                    }
                }
            }
            assert(ws.read_end_blks[total_buckets - 1] <= ws.write_blks[total_buckets - 1]);
            return has_overflow;
        }
    };
}
