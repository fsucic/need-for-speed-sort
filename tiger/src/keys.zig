const std = @import("std");
const assert = std.debug.assert;

/// Overflow-free stratified jitter offset in `[0, stride)` using a 128-bit intermediate.
pub inline fn jitteredOffset(rng: *u32, stride: usize) usize {
    assert(stride >= 1);
    rng.* = rng.* *% 1664525 +% 1013904223;
    const off: usize = @intCast((@as(u128, rng.*) * @as(u128, stride)) >> 32);
    assert(off < stride);
    return off;
}

/// Order-preserving unsigned transforms and NaN partitioning for 32/64-bit numeric keys.
/// Preserves exact IEEE-754 bit patterns (including `-0.0`/`+0.0`, subnormals, infinities, NaNs).
pub fn KeyOps(comptime T: type) type {
    comptime {
        const info = @typeInfo(T);
        assert((info == .int or info == .float) and (@sizeOf(T) == 4 or @sizeOf(T) == 8));
    }

    return struct {
        pub const is_float: bool = @typeInfo(T) == .float;
        pub const is_signed_int: bool = @typeInfo(T) == .int and @typeInfo(T).int.signedness == .signed;
        pub const Unsigned: type = if (@sizeOf(T) == 8) u64 else u32;
        pub const Signed: type = if (@sizeOf(T) == 8) i64 else i32;
        pub const ShiftInt: type = if (@sizeOf(T) == 8) u6 else u5;
        pub const bit_width: u32 = @bitSizeOf(T);
        const sign_bit_mask: Unsigned = @as(Unsigned, 1) << (bit_width - 1);

        /// Bijective, strictly order-preserving mapping for all non-NaN keys.
        pub inline fn toSortable(x: T) Unsigned {
            if (comptime is_float) {
                assert(!std.math.isNan(x));
                const bits: Unsigned = @bitCast(x);
                const sign_fill: Unsigned = @bitCast(@as(Signed, @bitCast(bits)) >> (bit_width - 1));
                return bits ^ (sign_fill | sign_bit_mask);
            }
            return if (comptime is_signed_int) @as(Unsigned, @bitCast(x)) ^ sign_bit_mask else x;
        }

        /// Exact bit-level inverse of `toSortable`.
        pub inline fn fromSortable(u: Unsigned) T {
            if (comptime is_float) {
                const top_bit: Unsigned = u >> (bit_width - 1);
                const result: T = @bitCast(u ^ ((top_bit -% 1) | sign_bit_mask));
                assert(!std.math.isNan(result));
                return result;
            }
            return if (comptime is_signed_int) @bitCast(u ^ sign_bit_mask) else u;
        }

        /// Overflow-free unsigned distance `x - low` for ordered keys (`x >= low`).
        pub inline fn distance(x: T, low: T) Unsigned {
            if (comptime is_float) {
                const ux = toSortable(x);
                const ul = toSortable(low);
                assert(ux >= ul);
                return ux -% ul;
            }
            assert(x >= low);
            return @as(Unsigned, @bitCast(x)) -% @as(Unsigned, @bitCast(low));
        }

        pub inline fn addOffset(low: T, offset: Unsigned) T {
            if (comptime is_float) {
                const ul = toSortable(low);
                assert(ul <= std.math.maxInt(Unsigned) - offset);
                return fromSortable(ul +% offset);
            }
            return @bitCast(@as(Unsigned, @bitCast(low)) +% offset);
        }

        /// Fixed-point reciprocal `floor(bins * 2^W / (span + 1))` for branchless `mulh` bucketing.
        pub inline fn computeRecip(bins: u32, span: Unsigned) Unsigned {
            assert(bins >= 2);
            assert(span >= bins);
            if (comptime @sizeOf(T) == 8) {
                return @intCast((@as(u128, bins) << 64) / (@as(u128, span) + 1));
            }
            return @intCast((@as(u64, bins) << 32) / (@as(u64, span) + 1));
        }

        /// Multiply-high `floor((d * recip) / 2^W)` shared across scatter, leaves, and intervals.
        pub inline fn mulHigh(d: Unsigned, recip: Unsigned) u32 {
            if (comptime @sizeOf(T) == 8) {
                return @intCast((@as(u128, d) * @as(u128, recip)) >> 64);
            }
            return @intCast((@as(u64, d) * @as(u64, recip)) >> 32);
        }

        /// Moves NaN values to the end of `data` without modifying bit payloads; returns valid prefix length.
        pub fn partitionNans(data: []T) usize {
            if (comptime !is_float) return data.len;
            if (data.len == 0) return 0;

            var write_idx: usize = 0;
            while (write_idx < data.len and !std.math.isNan(data[write_idx])) : (write_idx += 1) {}
            if (write_idx == data.len) {
                assert(!std.math.isNan(data[0]));
                assert(!std.math.isNan(data[data.len - 1]));
                return data.len;
            }
            var read_idx: usize = write_idx + 1;
            while (read_idx < data.len) : (read_idx += 1) {
                if (!std.math.isNan(data[read_idx])) {
                    const tmp = data[write_idx];
                    data[write_idx] = data[read_idx];
                    data[read_idx] = tmp;
                    write_idx += 1;
                }
            }
            assert(write_idx < data.len);
            assert(std.math.isNan(data[write_idx]));
            return write_idx;
        }
    };
}

/// Equal-width bucket classifier for integers (shift / multiply-high) and floats (linear / sortable-shift),
/// plus a 1-division Bresenham stepper for exact bucket boundary reconstruction.
pub fn Intervals(comptime T: type) type {
    const Ops = KeyOps(T);
    return struct {
        const Self = @This();
        low: T,
        high: T,
        bins_count: u32,
        shift_bits: Ops.ShiftInt,
        use_linear_float: bool,
        use_mulh: bool,
        recip: Ops.Unsigned,
        float_scale: f64,
        float_inv_scale: f64,
        sortable_low: Ops.Unsigned,

        pub const RangeBounds = struct { lo: T, hi: T };

        pub fn init(low: T, high: T, max_bins_pow2: u32) Self {
            assert(std.math.isPowerOfTwo(max_bins_pow2));
            assert(max_bins_pow2 >= 2);
            if (comptime Ops.is_float) {
                assert(!std.math.isNan(low));
                assert(!std.math.isNan(high));
                return initFloat(low, high, max_bins_pow2);
            }
            assert(low <= high);
            return initInt(low, high, max_bins_pow2);
        }

        fn initInt(low: T, high: T, max_bins_pow2: u32) Self {
            const span: Ops.Unsigned = Ops.distance(high, low);
            assert(span > 0);
            const max_bits: u32 = @intCast(std.math.log2_int(u32, max_bins_pow2));
            const span_bits: u32 = Ops.bit_width - @as(u32, @clz(span));
            const shift: Ops.ShiftInt = @intCast(if (span_bits > max_bits) span_bits - max_bits else 0);
            const shift_bins: u32 = @intCast((span >> shift) + 1);
            const use_mulh = span >= max_bins_pow2 and shift_bins < (max_bins_pow2 * 7) / 8;
            const bins: u32 = if (use_mulh) max_bins_pow2 else shift_bins;
            assert(bins >= 2);
            assert(bins <= max_bins_pow2);
            return .{
                .low = low,
                .high = high,
                .bins_count = bins,
                .shift_bits = shift,
                .use_linear_float = false,
                .use_mulh = use_mulh,
                .recip = if (use_mulh) Ops.computeRecip(max_bins_pow2, span) else 0,
                .float_scale = 0.0,
                .float_inv_scale = 0.0,
                .sortable_low = @bitCast(low),
            };
        }

        fn initFloat(low: T, high: T, max_bins_pow2: u32) Self {
            const span_f64: f64 = @as(f64, @floatCast(high)) - @as(f64, @floatCast(low));
            const scale: f64 = @as(f64, @floatFromInt(max_bins_pow2 - 1)) / span_f64;
            if (span_f64 > 0.0 and std.math.isFinite(span_f64) and scale > 0.0 and std.math.isFinite(scale)) {
                assert(max_bins_pow2 >= 2);
                return .{
                    .low = low,
                    .high = high,
                    .bins_count = max_bins_pow2,
                    .shift_bits = 0,
                    .use_linear_float = true,
                    .use_mulh = false,
                    .recip = 0,
                    .float_scale = scale,
                    .float_inv_scale = span_f64 / @as(f64, @floatFromInt(max_bins_pow2 - 1)),
                    .sortable_low = Ops.toSortable(low),
                };
            }
            const u_lo = Ops.toSortable(low);
            const u_hi = Ops.toSortable(high);
            assert(u_hi > u_lo);
            const u_span = u_hi -% u_lo;
            const max_bits: u32 = @intCast(std.math.log2_int(u32, max_bins_pow2));
            const span_bits: u32 = Ops.bit_width - @as(u32, @clz(u_span));
            const shift: Ops.ShiftInt = @intCast(if (span_bits > max_bits) span_bits - max_bits else 0);
            const bins: u32 = @intCast((u_span >> shift) + 1);
            assert(bins >= 2);
            assert(bins <= max_bins_pow2);
            return .{
                .low = low,
                .high = high,
                .bins_count = bins,
                .shift_bits = shift,
                .use_linear_float = false,
                .use_mulh = false,
                .recip = 0,
                .float_scale = 0.0,
                .float_inv_scale = 0.0,
                .sortable_low = u_lo,
            };
        }

        /// Comptime-specialized integer bucket classifier (eliminates branch on `use_mulh` in hot loops).
        pub inline fn classifyInt(self: Self, comptime use_mulh: bool, x: T) u32 {
            comptime assert(!Ops.is_float);
            const d: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(x)) -% self.sortable_low;
            return if (comptime use_mulh) Ops.mulHigh(d, self.recip) else @intCast(d >> self.shift_bits);
        }

        pub inline fn classify(self: Self, x: T) u32 {
            if (comptime Ops.is_float) {
                if (self.use_linear_float) {
                    const pos = (@as(f64, @floatCast(x)) - @as(f64, @floatCast(self.low))) * self.float_scale;
                    return @intFromFloat(@min(@max(pos, 0.0), @as(f64, @floatFromInt(self.bins_count - 1))));
                }
                const u = Ops.toSortable(x);
                if (u <= self.sortable_low) return 0;
                return @intCast(@min((u -% self.sortable_low) >> self.shift_bits, @as(Ops.Unsigned, self.bins_count - 1)));
            }
            const d: Ops.Unsigned = @as(Ops.Unsigned, @bitCast(x)) -% self.sortable_low;
            return if (self.use_mulh) Ops.mulHigh(d, self.recip) else @intCast(d >> self.shift_bits);
        }

        /// Unified read-only bucket lookup (including sampled outlier buckets 0 and `bins_count + 1`).
        pub inline fn classifyBucket(self: Self, comptime sampled: bool, x: T) u32 {
            if (comptime sampled) {
                if (x < self.low) {
                    @branchHint(.unlikely);
                    return 0;
                }
                if (self.high < x) {
                    @branchHint(.unlikely);
                    return self.bins_count + 1;
                }
                return self.classify(x) + 1;
            }
            return self.classify(x);
        }

        /// Division-free exact Bresenham stepper for `ceil(i * 2^W / recip)`.
        pub const MulhStepper = struct {
            step_q: Ops.Unsigned,
            step_r: Ops.Unsigned,
            recip: Ops.Unsigned,
            q: Ops.Unsigned,
            rem: Ops.Unsigned,

            pub fn init(recip: Ops.Unsigned) MulhStepper {
                assert(recip > 0);
                if (comptime @sizeOf(T) == 8) {
                    const num: u128 = @as(u128, 1) << 64;
                    return .{ .step_q = @intCast(num / recip), .step_r = @intCast(num % recip), .recip = recip, .q = 0, .rem = 0 };
                }
                const num: u64 = @as(u64, 1) << 32;
                return .{ .step_q = @intCast(num / recip), .step_r = @intCast(num % recip), .recip = recip, .q = 0, .rem = 0 };
            }

            pub inline fn nextCeil(self: *MulhStepper) Ops.Unsigned {
                assert(self.rem < self.recip);
                var nq = self.q +| self.step_q;
                const nr = @as(u128, self.rem) + @as(u128, self.step_r);
                if (nr >= self.recip) {
                    nq +|= 1;
                    self.rem = @intCast(nr - self.recip);
                } else {
                    self.rem = @intCast(nr);
                }
                self.q = nq;
                return nq +| @as(Ops.Unsigned, @intFromBool(self.rem != 0));
            }
        };

        pub inline fn childBoundsFast(self: Self, b: u32, start_off_in: Ops.Unsigned, next_off_in: Ops.Unsigned) RangeBounds {
            assert(b < self.bins_count);
            assert(!Ops.is_float);
            assert(self.use_mulh);
            const max_span = Ops.distance(self.high, self.low);
            const start_off = @min(max_span, start_off_in);
            const end_off = if (b + 1 == self.bins_count) max_span else @max(start_off, @min(max_span, next_off_in -| 1));
            const bounds = RangeBounds{ .lo = Ops.addOffset(self.low, start_off), .hi = Ops.addOffset(self.low, end_off) };
            assert(bounds.lo <= bounds.hi);
            return bounds;
        }

        fn mulhBoundary(i: u32, recip: Ops.Unsigned) Ops.Unsigned {
            assert(recip > 0);
            if (i == 0) return 0;
            if (comptime @sizeOf(T) == 8) {
                const raw = ((@as(u128, i) << 64) + @as(u128, recip) - 1) / @as(u128, recip);
                assert(raw <= std.math.maxInt(u64));
                return @intCast(raw);
            }
            const raw = ((@as(u64, i) << 32) + @as(u64, recip) - 1) / @as(u64, recip);
            assert(raw <= std.math.maxInt(u32));
            return @intCast(raw);
        }

        /// Exact inclusive `[lo, hi]` bounds for bucket `b` (widens linear float boundaries by 1 ULP).
        pub inline fn childBounds(self: Self, b: u32) RangeBounds {
            assert(b < self.bins_count);
            if (comptime Ops.is_float) {
                if (self.use_linear_float) {
                    const lo_f: f64 = @floatCast(self.low);
                    const hi_f: f64 = @floatCast(self.high);
                    const raw_lo: T = @floatCast(@min(@max(lo_f + @as(f64, @floatFromInt(b)) * self.float_inv_scale, lo_f), hi_f));
                    const raw_hi: T = @floatCast(@min(@max(lo_f + @as(f64, @floatFromInt(b + 1)) * self.float_inv_scale, lo_f), hi_f));
                    const c_lo: T = if (b == 0) self.low else @max(self.low, std.math.nextAfter(T, raw_lo, -std.math.inf(T)));
                    const c_hi: T = if (b + 1 == self.bins_count) self.high else @min(self.high, std.math.nextAfter(T, raw_hi, std.math.inf(T)));
                    assert(c_lo <= c_hi);
                    return .{ .lo = c_lo, .hi = c_hi };
                }
                const start_off: Ops.Unsigned = @as(Ops.Unsigned, b) << self.shift_bits;
                const width_mask: Ops.Unsigned = (@as(Ops.Unsigned, 1) << self.shift_bits) -% 1;
                const u_lo = self.sortable_low +| start_off;
                const u_hi_parent = Ops.toSortable(self.high);
                const c_lo = Ops.fromSortable(@min(u_lo, u_hi_parent));
                const c_hi = Ops.fromSortable(@min(u_lo +| width_mask, u_hi_parent));
                assert(Ops.toSortable(c_lo) <= Ops.toSortable(c_hi));
                return .{ .lo = c_lo, .hi = c_hi };
            }
            const max_span = Ops.distance(self.high, self.low);
            if (self.use_mulh) {
                const start_off = @min(max_span, mulhBoundary(b, self.recip));
                const end_off = if (b + 1 == self.bins_count) max_span else @max(start_off, @min(max_span, mulhBoundary(b + 1, self.recip) -| 1));
                const c_lo = Ops.addOffset(self.low, start_off);
                const c_hi = Ops.addOffset(self.low, end_off);
                assert(c_lo <= c_hi);
                return .{ .lo = c_lo, .hi = c_hi };
            }
            const start_off: Ops.Unsigned = @as(Ops.Unsigned, b) << self.shift_bits;
            const width_mask: Ops.Unsigned = (@as(Ops.Unsigned, 1) << self.shift_bits) -% 1;
            const c_lo = Ops.addOffset(self.low, @min(max_span, start_off));
            const c_hi = Ops.addOffset(self.low, @min(max_span, start_off +| width_mask));
            assert(c_lo <= c_hi);
            return .{ .lo = c_lo, .hi = c_hi };
        }
    };
}
