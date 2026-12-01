const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const KeyOps = @import("keys.zig").KeyOps;
const Intervals = @import("keys.zig").Intervals;

/// IPS4o/IPS2Ra-inspired in-place block scatter + double-buffered cycle-leader permutation
/// + exact margin cleanup, unified across equal-width intervals and 2,048-segment piecewise-linear CDFs.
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
        pub const cdf_segments: u32 = 2048;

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

        pub const CdfSeg = extern struct { base: u32, delta: u32 };

        pub const CdfModel = struct {
            low: T,
            high: T,
            low_u: Ops.Unsigned,
            span: Ops.Unsigned,
            recip: Ops.Unsigned,
            bins_count: u32,
            lut: *const [cdf_segments]CdfSeg,

            inline fn classifyBucket(self: CdfModel, comptime sampled: bool, x: T) u32 {
                const xu: Ops.Unsigned = if (comptime Ops.is_float) Ops.toSortable(x) else @bitCast(x);
                const d: Ops.Unsigned = xu -% self.low_u;
                if (comptime sampled) {
                    if (d > self.span) {
                        @branchHint(.unlikely);
                        return if (x < self.low) 0 else self.bins_count + 1;
                    }
                    const res = classifyCdfCore(d, self.recip, self.lut) + 1;
                    assert(res <= self.bins_count);
                    return res;
                }
                const res = classifyCdfCore(d, self.recip, self.lut);
                assert(res < self.bins_count);
                return res;
            }
        };

        inline fn alignUp(x: usize) usize {
            return (x + block_mask) & ~block_mask;
        }

        /// Executes equal-width in-place block scatter, cycle-leader permutation, and margin cleanup.
        pub fn partition(comptime sampled: bool, src: []T, iv: Iv, ws: Scratch) Result {
            const total_buckets: u32 = iv.bins_count + (if (comptime sampled) 2 else 0);
            assert(total_buckets >= 2);
            assert(total_buckets <= total_buckets_max);
            assert(ws.staging.len >= @as(usize, total_buckets) * block_keys);
            assert(src.len > block_keys);

            var obs_min: T = iv.low;
            var obs_max: T = iv.high;
            @memset(ws.bucket_counts[0..total_buckets], 0);
            @memset(ws.frag_lens[0..total_buckets], 0);
            const flushed_end = if (comptime Ops.is_float)
                @call(.never_inline, classifyFloatNoAlias, .{ sampled, src.ptr, src.len, ws.staging.ptr, ws.frag_lens, ws.bucket_counts, iv, &obs_min, &obs_max })
            else if (iv.use_mulh)
                @call(.never_inline, classifyLocallyInt, .{ sampled, true, src, iv, ws, &obs_min, &obs_max })
            else
                @call(.never_inline, classifyLocallyInt, .{ sampled, false, src, iv, ws, &obs_min, &obs_max });
            for (0..total_buckets) |b| ws.bucket_counts[b] += ws.frag_lens[b];
            finishPartition(sampled, src, iv, flushed_end, total_buckets, ws);
            return .{ .total_buckets = total_buckets, .observed_min = obs_min, .observed_max = obs_max };
        }

        /// Executes 4-op Learned Piecewise-Linear CDF block partition (reuses unified permute & margins).
        pub fn partitionCdf(comptime sampled: bool, src: []T, m: CdfModel, ws: Scratch) u32 {
            const total_buckets: u32 = m.bins_count + (if (comptime sampled) 2 else 0);
            assert(total_buckets >= 2);
            assert(total_buckets <= total_buckets_max);
            assert(ws.staging.len >= @as(usize, total_buckets) * block_keys);
            assert(src.len > block_keys);
            @memset(ws.bucket_counts[0..total_buckets], 0);
            @memset(ws.frag_lens[0..total_buckets], 0);
            const flushed_end = @call(.never_inline, classifyCdfNoAlias, .{
                sampled, src.ptr, src.len, ws.staging.ptr, ws.frag_lens, ws.bucket_counts, m,
            });
            for (0..total_buckets) |b| ws.bucket_counts[b] += ws.frag_lens[b];
            finishPartition(sampled, src, m, flushed_end, total_buckets, ws);
            return total_buckets;
        }

        fn finishPartition(
            comptime sampled: bool,
            src: []T,
            classifier: anytype,
            flushed_end: usize,
            total_buckets: u32,
            ws: Scratch,
        ) void {
            assert(flushed_end <= src.len);
            assert((flushed_end & block_mask) == 0);
            const overflow_bucket = setupPointers(src.len, flushed_end, total_buckets, ws);
            const has_overflow = permuteBlocks(sampled, src, classifier, total_buckets, ws);
            writeMargins(src, total_buckets, overflow_bucket, has_overflow, ws);
            assert(ws.bucket_starts[0] == 0);
            assert(ws.bucket_starts[total_buckets] == src.len);
        }

        /// Builds a provably monotonic 2,048-segment fixed-point Piecewise-Linear CDF (`16 KiB` in L1D).
        pub fn buildCdfModel(
            sample: []const T,
            low: T,
            high: T,
            bins_count: u32,
            lut: *[cdf_segments]CdfSeg,
            seg_counts: *[cdf_segments]u32,
        ) ?CdfModel {
            assert(sample.len >= 256);
            assert(bins_count >= 2);
            assert(bins_count <= total_buckets_max - 2);
            if (!(low < high)) return null;
            const low_u: Ops.Unsigned = if (comptime Ops.is_float) Ops.toSortable(low) else @bitCast(low);
            const span: Ops.Unsigned = Ops.distance(high, low);
            if (span < cdf_segments) return null;
            const recip = Ops.computeRecip(cdf_segments, span);
            @memset(seg_counts, 0);
            var total_core: u64 = 0;
            for (sample) |x| {
                const xu: Ops.Unsigned = if (comptime Ops.is_float) Ops.toSortable(x) else @bitCast(x);
                const d: Ops.Unsigned = xu -% low_u;
                if (d <= span) {
                    seg_counts[@intCast(fixedPos(d, recip) >> 32)] += 1;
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
            assert(lut[0].base == 0);
            assert(prev_coord == max_coord);
            assert(prefix == total_core);
            return .{ .low = low, .high = high, .low_u = low_u, .span = span, .recip = recip, .bins_count = bins_count, .lut = lut };
        }

        pub fn setupPointers(n: usize, flushed_end: usize, total_buckets: u32, ws: Scratch) ?u32 {
            assert(flushed_end <= n);
            assert(total_buckets <= total_buckets_max);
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
                ws.read_end_blks[b] = if (start_blk >= flushed_blks) start_blk else @min(stop_blk, flushed_blks);
                assert(ws.read_end_blks[b] >= ws.write_blks[b]);
            }
            return overflow_bucket;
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
            const res = (if (comptime use_mulh) Ops.mulHigh(d, iv.recip) else @as(u32, @intCast(d >> iv.shift_bits))) + 1;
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
                    (if (comptime use_mulh) Ops.mulHigh(d0, iv.recip) else @as(u32, @intCast(d0 >> iv.shift_bits))) + 1,
                    (if (comptime use_mulh) Ops.mulHigh(d1, iv.recip) else @as(u32, @intCast(d1 >> iv.shift_bits))) + 1,
                    (if (comptime use_mulh) Ops.mulHigh(d2, iv.recip) else @as(u32, @intCast(d2 >> iv.shift_bits))) + 1,
                    (if (comptime use_mulh) Ops.mulHigh(d3, iv.recip) else @as(u32, @intCast(d3 >> iv.shift_bits))) + 1,
                };
            }
            const res = [4]u32{
                if (comptime use_mulh) Ops.mulHigh(d0, iv.recip) else @as(u32, @intCast(d0 >> iv.shift_bits)),
                if (comptime use_mulh) Ops.mulHigh(d1, iv.recip) else @as(u32, @intCast(d1 >> iv.shift_bits)),
                if (comptime use_mulh) Ops.mulHigh(d2, iv.recip) else @as(u32, @intCast(d2 >> iv.shift_bits)),
                if (comptime use_mulh) Ops.mulHigh(d3, iv.recip) else @as(u32, @intCast(d3 >> iv.shift_bits)),
            };
            assert(res[0] < iv.bins_count);
            assert(res[3] < iv.bins_count);
            return res;
        }

        fn classifyLocallyInt(comptime sampled: bool, comptime use_mulh: bool, src: []T, iv: Iv, ws: Scratch, obs_min: *T, obs_max: *T) usize {
            assert(src.len > block_keys);
            assert(iv.bins_count >= 2);
            const res = if (comptime builtin.cpu.arch == .x86_64)
                classifyInt1xNoAlias(sampled, use_mulh, src.ptr, src.len, ws.staging.ptr, ws.frag_lens, ws.bucket_counts, iv, obs_min, obs_max)
            else
                classifyInt4xNoAlias(sampled, use_mulh, src.ptr, src.len, ws.staging.ptr, ws.frag_lens, ws.bucket_counts, iv, obs_min, obs_max);
            assert(res <= src.len);
            return res;
        }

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
            assert(n > block_keys);
            assert(iv.bins_count >= 2);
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
                    break :blk (if (comptime use_mulh) Ops.mulHigh(d, iv.recip) else @as(u32, @intCast(d >> iv.shift_bits))) + 1;
                } else if (comptime use_mulh) Ops.mulHigh(d, iv.recip) else @as(u32, @intCast(d >> iv.shift_bits));
                pushColdFlush(src_ptr, x, b, &write_pos, staging_ptr, flens, counts);
            }
            obs_min.* = lmin;
            obs_max.* = lmax;
            assert(write_pos <= n);
            assert(!(obs_max.* < obs_min.*));
            return write_pos;
        }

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
            assert(n > block_keys);
            assert(iv.bins_count >= 2);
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
                        inline for (0..4) |k| staging_ptr[base + k] = x[k];
                        flens[b[0]] = len + 4;
                        continue;
                    }
                }
                inline for (0..4) |k| pushColdFlush(src_ptr, x[k], b[k], &write_pos, staging_ptr, flens, counts);
            }
            while (i < n) : (i += 1) {
                const x = src_ptr[i];
                const d: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(x)) -% low_u;
                const b = if (comptime sampled)
                    classifyOutlierInt(x, d, span, iv, use_mulh, &lmin, &lmax)
                else
                    iv.classifyInt(use_mulh, x);
                pushColdFlush(src_ptr, x, b, &write_pos, staging_ptr, flens, counts);
            }
            obs_min.* = lmin;
            obs_max.* = lmax;
            assert(write_pos <= n);
            assert(!(obs_max.* < obs_min.*));
            return write_pos;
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
                    inline for (0..4) |k| {
                        const x = src_ptr[i + k];
                        pushColdFlush(src_ptr, x, classifyOneFloat(sampled, iv, x, &lmin, &lmax), &write_pos, staging_ptr, flens, counts);
                    }
                }
            }
            while (i < n) : (i += 1) {
                const x = src_ptr[i];
                pushColdFlush(src_ptr, x, classifyOneFloat(sampled, iv, x, &lmin, &lmax), &write_pos, staging_ptr, flens, counts);
            }
            obs_min.* = lmin;
            obs_max.* = lmax;
            assert(write_pos <= n);
            assert(!(obs_max.* < obs_min.*));
            return write_pos;
        }

        inline fn fixedPos(d: Ops.Unsigned, recip: Ops.Unsigned) u64 {
            assert(recip > 0);
            if (comptime @sizeOf(T) == 8) return @intCast((@as(u128, d) * @as(u128, recip)) >> 32);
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

        fn classifyCdfNoAlias(
            comptime sampled: bool,
            noalias src_ptr: [*]T,
            n: usize,
            noalias staging_ptr: [*]T,
            noalias flens: [*]u32,
            noalias counts: [*]usize,
            m: CdfModel,
        ) usize {
            assert(n > block_keys);
            assert(m.bins_count >= 2);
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
            assert(write_pos <= n);
            assert((write_pos & block_mask) == 0);
            return write_pos;
        }

        /// Unified cycle-leader block permutation shared across equal-width `Intervals` and `CdfModel`.
        fn permuteBlocks(comptime sampled: bool, src: []T, classifier: anytype, total_buckets: u32, ws: Scratch) bool {
            assert(total_buckets <= total_buckets_max);
            const max_blk: usize = src.len / block_keys;
            var has_overflow: bool = false;
            for (0..total_buckets) |read_b| {
                while (ws.read_end_blks[read_b] > ws.write_blks[read_b]) {
                    ws.read_end_blks[read_b] -= 1;
                    const src_off: usize = ws.read_end_blks[read_b] * block_keys;
                    @memcpy(&ws.swap_bufs[0], src[src_off .. src_off + block_keys]);
                    var dest_b = classifier.classifyBucket(sampled, ws.swap_bufs[0][0]);
                    var cur_swap: u1 = 0;
                    while (advanceSwapStep(sampled, src, classifier, dest_b, cur_swap, max_blk, ws, &has_overflow)) |next_b| {
                        dest_b = next_b;
                        cur_swap = 1 - cur_swap;
                    }
                }
            }
            assert(ws.read_end_blks[total_buckets - 1] <= ws.write_blks[total_buckets - 1]);
            return has_overflow;
        }

        inline fn advanceSwapStep(
            comptime sampled: bool,
            src: []T,
            classifier: anytype,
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
                const incumbent_b = classifier.classifyBucket(sampled, src[dst_off]);
                if (incumbent_b == dest_b) continue;
                @memcpy(&ws.swap_bufs[1 - cur_swap], src[dst_off .. dst_off + block_keys]);
                @memcpy(src[dst_off .. dst_off + block_keys], &ws.swap_bufs[cur_swap]);
                return incumbent_b;
            }
        }

        fn writeMargins(src: []T, total_buckets: u32, overflow_bucket: ?u32, has_overflow: bool, ws: Scratch) void {
            assert(total_buckets <= total_buckets_max);
            if (has_overflow) assert(overflow_bucket != null);
            for (0..total_buckets) |b| {
                const bstart = ws.bucket_starts[b];
                const bend = ws.bucket_starts[b + 1];
                if (bstart == bend) continue;
                const aligned_start = alignUp(bstart);
                const bwrite: usize = ws.write_blks[b] * block_keys;
                const frag = ws.staging[b * block_keys .. b * block_keys + ws.frag_lens[b]];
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
            assert(bstart < bend);
            assert(bend <= src.len);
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
    };
}
