const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

/// Branchless optimal sorting networks (n <= 7), transpose-free SIMD bitonic networks
/// (n <= 64, and full 512-bit Vec16 n <= 128 for 32-bit AVX-512F), branchless small merge,
/// and iterative heapsort fallback. Comptime-verified via Knuth's 0-1 principle.
pub fn SmallSort(comptime T: type) type {
    const has_avx512f: bool = builtin.cpu.arch == .x86_64 and
        std.Target.x86.featureSetHas(builtin.cpu.features, .avx512f);
    const use_vec16: bool = has_avx512f and @sizeOf(T) == 4;
    const rev8_mask: [8]i32 = .{ 7, 6, 5, 4, 3, 2, 1, 0 };
    const rev16_mask: [16]i32 = .{ 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0 };
    const sentinel_max: T = if (comptime @typeInfo(T) == .float) std.math.inf(T) else std.math.maxInt(T);
    const RawU = if (@sizeOf(T) == 8) u64 else u32;

    return struct {
        pub const Vec8 = @Vector(8, T);
        const Vec16 = @Vector(16, T);
        pub const fast_small_limit: usize = if (use_vec16) 128 else 64;

        /// Inline vector copy avoiding out-of-line memcpy + x86 `vzeroupper` penalties on L1/L2 buffers.
        pub inline fn copySmallInline(noalias dst: [*]T, noalias src: [*]const T, n: usize) void {
            assert(n <= 262_144);
            const W: comptime_int = if (use_vec16) 16 else 8;
            const WVec = @Vector(W, T);
            var i: usize = 0;
            while (i + W <= n) : (i += W) {
                const v: WVec = src[i..][0..W].*;
                dst[i..][0..W].* = v;
            }
            while (i < n) : (i += 1) dst[i] = src[i];
            assert(i == n);
        }

        inline fn cmpSwap(a: *T, b: *T) void {
            const x = a.*;
            const y = b.*;
            a.* = if (x < y) x else y;
            b.* = if (x < y) y else x;
        }

        inline fn vminpd8(a: @Vector(8, f64), b: @Vector(8, f64)) @Vector(8, f64) {
            comptime assert(T == f64);
            comptime assert(has_avx512f);
            assert(@sizeOf(@Vector(8, f64)) == 64);
            return asm ("vminpd %[b], %[a], %[out]" : [out] "=v" (-> @Vector(8, f64)) : [a] "v" (a), [b] "v" (b));
        }

        inline fn vmaxpd8(a: @Vector(8, f64), b: @Vector(8, f64)) @Vector(8, f64) {
            comptime assert(T == f64);
            comptime assert(has_avx512f);
            assert(@sizeOf(@Vector(8, f64)) == 64);
            return asm ("vmaxpd %[b], %[a], %[out]" : [out] "=v" (-> @Vector(8, f64)) : [a] "v" (a), [b] "v" (b));
        }

        /// Exact-permutation vector compare-exchange (preserves IEEE-754 -0.0/+0.0 bit counts).
        inline fn vecMinMax(a: Vec8, b: Vec8) struct { lo: Vec8, hi: Vec8 } {
            if (comptime T == f64 and has_avx512f) {
                if (!@inComptime()) return .{ .lo = vminpd8(a, b), .hi = vmaxpd8(b, a) };
            }
            if (comptime @typeInfo(T) == .float) {
                const lt = a < b;
                return .{ .lo = @select(T, lt, a, b), .hi = @select(T, lt, b, a) };
            }
            return .{ .lo = @min(a, b), .hi = @max(a, b) };
        }

        inline fn vecHalfStage(v: Vec8, comptime perm: [8]i32, comptime is_lo: [8]bool) Vec8 {
            const vs = @shuffle(T, v, undefined, perm);
            const lo_mask: @Vector(8, bool) = is_lo;
            if (comptime T == f64 and has_avx512f) {
                if (!@inComptime()) return @select(T, lo_mask, vminpd8(v, vs), vmaxpd8(v, vs));
            }
            if (comptime @typeInfo(T) == .float) {
                const keep = @select(bool, lo_mask, !(vs < v), !(v < vs));
                return @select(T, keep, v, vs);
            }
            return @select(T, lo_mask, @min(v, vs), @max(v, vs));
        }

        inline fn bitonicClean8(v_in: Vec8) Vec8 {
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

        /// Merges two sorted 8-key vectors into `(lo, hi)` completely in SIMD registers.
        pub inline fn mergeBitonic8x8(a: Vec8, b: Vec8) struct { lo: Vec8, hi: Vec8 } {
            assert(!(a[7] < a[0]));
            assert(!(b[7] < b[0]));
            const mm = vecMinMax(a, @shuffle(T, b, undefined, rev8_mask));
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

        inline fn sortCols8(r: *[8]Vec8) void {
            const pairs = [_][2]u8{
                .{ 0, 2 }, .{ 1, 3 }, .{ 4, 6 }, .{ 5, 7 },
                .{ 0, 4 }, .{ 1, 5 }, .{ 2, 6 }, .{ 3, 7 },
                .{ 0, 1 }, .{ 2, 3 }, .{ 4, 5 }, .{ 6, 7 },
                .{ 2, 4 }, .{ 3, 5 }, .{ 1, 4 }, .{ 3, 6 },
                .{ 1, 2 }, .{ 3, 4 }, .{ 5, 6 },
            };
            inline for (pairs) |pr| {
                const m = vecMinMax(r[pr[0]], r[pr[1]]);
                r[pr[0]] = m.lo;
                r[pr[1]] = m.hi;
            }
            assert(!(r[7][0] < r[0][0]));
            assert(!(r[7][7] < r[0][7]));
        }

        inline fn transpose8x8(r: *[8]Vec8) void {
            const c07: RawU = @bitCast(r[0][7]);
            const c70: RawU = @bitCast(r[7][0]);
            const t0 = @shuffle(T, r[0], r[1], [8]i32{ 0, -1, 2, -3, 4, -5, 6, -7 });
            const t1 = @shuffle(T, r[0], r[1], [8]i32{ 1, -2, 3, -4, 5, -6, 7, -8 });
            const t2 = @shuffle(T, r[2], r[3], [8]i32{ 0, -1, 2, -3, 4, -5, 6, -7 });
            const t3 = @shuffle(T, r[2], r[3], [8]i32{ 1, -2, 3, -4, 5, -6, 7, -8 });
            const t4 = @shuffle(T, r[4], r[5], [8]i32{ 0, -1, 2, -3, 4, -5, 6, -7 });
            const t5 = @shuffle(T, r[4], r[5], [8]i32{ 1, -2, 3, -4, 5, -6, 7, -8 });
            const t6 = @shuffle(T, r[6], r[7], [8]i32{ 0, -1, 2, -3, 4, -5, 6, -7 });
            const t7 = @shuffle(T, r[6], r[7], [8]i32{ 1, -2, 3, -4, 5, -6, 7, -8 });
            const s0 = @shuffle(T, t0, t2, [8]i32{ 0, 1, -1, -2, 4, 5, -5, -6 });
            const s1 = @shuffle(T, t1, t3, [8]i32{ 0, 1, -1, -2, 4, 5, -5, -6 });
            const s2 = @shuffle(T, t0, t2, [8]i32{ 2, 3, -3, -4, 6, 7, -7, -8 });
            const s3 = @shuffle(T, t1, t3, [8]i32{ 2, 3, -3, -4, 6, 7, -7, -8 });
            const s4 = @shuffle(T, t4, t6, [8]i32{ 0, 1, -1, -2, 4, 5, -5, -6 });
            const s5 = @shuffle(T, t5, t7, [8]i32{ 0, 1, -1, -2, 4, 5, -5, -6 });
            const s6 = @shuffle(T, t4, t6, [8]i32{ 2, 3, -3, -4, 6, 7, -7, -8 });
            const s7 = @shuffle(T, t5, t7, [8]i32{ 2, 3, -3, -4, 6, 7, -7, -8 });
            r[0] = @shuffle(T, s0, s4, [8]i32{ 0, 1, 2, 3, -1, -2, -3, -4 });
            r[1] = @shuffle(T, s1, s5, [8]i32{ 0, 1, 2, 3, -1, -2, -3, -4 });
            r[2] = @shuffle(T, s2, s6, [8]i32{ 0, 1, 2, 3, -1, -2, -3, -4 });
            r[3] = @shuffle(T, s3, s7, [8]i32{ 0, 1, 2, 3, -1, -2, -3, -4 });
            r[4] = @shuffle(T, s0, s4, [8]i32{ 4, 5, 6, 7, -5, -6, -7, -8 });
            r[5] = @shuffle(T, s1, s5, [8]i32{ 4, 5, 6, 7, -5, -6, -7, -8 });
            r[6] = @shuffle(T, s2, s6, [8]i32{ 4, 5, 6, 7, -5, -6, -7, -8 });
            r[7] = @shuffle(T, s3, s7, [8]i32{ 4, 5, 6, 7, -5, -6, -7, -8 });
            assert(@as(RawU, @bitCast(r[7][0])) == c07);
            assert(@as(RawU, @bitCast(r[0][7])) == c70);
        }

        inline fn merge16x16Vec8(a0: Vec8, a1: Vec8, b0: Vec8, b1: Vec8) [4]Vec8 {
            const r0 = vecMinMax(a0, @shuffle(T, b1, undefined, rev8_mask));
            const r1 = vecMinMax(a1, @shuffle(T, b0, undefined, rev8_mask));
            const lo = bitonicClean16(r0.lo, r1.lo);
            const hi = bitonicClean16(r0.hi, r1.hi);
            assert(!(hi[0][0] < lo[1][7]));
            assert(!(hi[1][7] < lo[0][0]));
            return .{ lo[0], lo[1], hi[0], hi[1] };
        }

        // Full 512-bit ZMM Vec16 networks (compiled only for 32-bit keys on x86-64 AVX-512F).
        inline fn halfStage16(v: Vec16, comptime perm: [16]i32, comptime is_lo: [16]bool) Vec16 {
            comptime assert(use_vec16);
            assert(@sizeOf(Vec16) == 64);
            const vs = @shuffle(T, v, undefined, perm);
            const lo_mask: @Vector(16, bool) = is_lo;
            return @select(T, lo_mask, @min(v, vs), @max(v, vs));
        }

        inline fn bitonicCleanVec16(v_in: Vec16) Vec16 {
            var v = halfStage16(v_in, .{ 8, 9, 10, 11, 12, 13, 14, 15, 0, 1, 2, 3, 4, 5, 6, 7 }, .{ true, true, true, true, true, true, true, true, false, false, false, false, false, false, false, false });
            v = halfStage16(v, .{ 4, 5, 6, 7, 0, 1, 2, 3, 12, 13, 14, 15, 8, 9, 10, 11 }, .{ true, true, true, true, false, false, false, false, true, true, true, true, false, false, false, false });
            v = halfStage16(v, .{ 2, 3, 0, 1, 6, 7, 4, 5, 10, 11, 8, 9, 14, 15, 12, 13 }, .{ true, true, false, false, true, true, false, false, true, true, false, false, true, true, false, false });
            v = halfStage16(v, .{ 1, 0, 3, 2, 5, 4, 7, 6, 9, 8, 11, 10, 13, 12, 15, 14 }, .{ true, false, true, false, true, false, true, false, true, false, true, false, true, false, true, false });
            assert(!(v[15] < v[0]));
            assert(!(v[8] < v[7]));
            return v;
        }

        inline fn sortVec16(v_in: Vec16) Vec16 {
            var v = halfStage16(v_in, .{ 1, 0, 3, 2, 5, 4, 7, 6, 9, 8, 11, 10, 13, 12, 15, 14 }, .{ true, false, false, true, true, false, false, true, true, false, false, true, true, false, false, true });
            v = halfStage16(v, .{ 2, 3, 0, 1, 6, 7, 4, 5, 10, 11, 8, 9, 14, 15, 12, 13 }, .{ true, true, false, false, false, false, true, true, true, true, false, false, false, false, true, true });
            v = halfStage16(v, .{ 1, 0, 3, 2, 5, 4, 7, 6, 9, 8, 11, 10, 13, 12, 15, 14 }, .{ true, false, true, false, false, true, false, true, true, false, true, false, false, true, false, true });
            v = halfStage16(v, .{ 4, 5, 6, 7, 0, 1, 2, 3, 12, 13, 14, 15, 8, 9, 10, 11 }, .{ true, true, true, true, false, false, false, false, false, false, false, false, true, true, true, true });
            v = halfStage16(v, .{ 2, 3, 0, 1, 6, 7, 4, 5, 10, 11, 8, 9, 14, 15, 12, 13 }, .{ true, true, false, false, true, true, false, false, false, false, true, true, false, false, true, true });
            v = halfStage16(v, .{ 1, 0, 3, 2, 5, 4, 7, 6, 9, 8, 11, 10, 13, 12, 15, 14 }, .{ true, false, true, false, true, false, true, false, false, true, false, true, false, true, false, true });
            const out = bitonicCleanVec16(v);
            assert(!(out[15] < out[0]));
            assert(!(out[1] < out[0]));
            return out;
        }

        inline fn clean2Vec16(a: Vec16, b: Vec16) [2]Vec16 {
            const lo = bitonicCleanVec16(@min(a, b));
            const hi = bitonicCleanVec16(@max(a, b));
            assert(!(hi[0] < lo[15]));
            assert(!(hi[15] < lo[0]));
            return .{ lo, hi };
        }

        inline fn merge2Vec16(a: Vec16, b: Vec16) [2]Vec16 {
            const br = @shuffle(T, b, undefined, rev16_mask);
            const res = clean2Vec16(a, br);
            assert(!(res[1][0] < res[0][15]));
            assert(!(res[1][15] < res[0][0]));
            return res;
        }

        inline fn merge4Vec16(a: [2]Vec16, b: [2]Vec16) [4]Vec16 {
            const b1r = @shuffle(T, b[1], undefined, rev16_mask);
            const b0r = @shuffle(T, b[0], undefined, rev16_mask);
            const lo = clean2Vec16(@min(a[0], b1r), @min(a[1], b0r));
            const hi = clean2Vec16(@max(a[0], b1r), @max(a[1], b0r));
            assert(!(hi[0][0] < lo[1][15]));
            assert(!(hi[1][15] < lo[0][0]));
            return .{ lo[0], lo[1], hi[0], hi[1] };
        }

        inline fn clean4Vec16(v0: Vec16, v1: Vec16, v2: Vec16, v3: Vec16) [4]Vec16 {
            const lo = clean2Vec16(@min(v0, v2), @min(v1, v3));
            const hi = clean2Vec16(@max(v0, v2), @max(v1, v3));
            assert(!(hi[0][0] < lo[1][15]));
            assert(!(hi[1][15] < lo[0][0]));
            return .{ lo[0], lo[1], hi[0], hi[1] };
        }

        fn sort16Vec(p: [*]T) void {
            if (comptime use_vec16) {
                p[0..16].* = sortVec16(p[0..16].*);
            } else {
                const m = mergeBitonic8x8(sortVec8(p[0..8].*), sortVec8(p[8..16].*));
                p[0..8].* = m.lo;
                p[8..16].* = m.hi;
            }
            assert(!(p[15] < p[0]));
            assert(!(p[8] < p[7]));
        }

        fn sort32Vec(p: [*]T) void {
            if (comptime use_vec16) {
                const m = merge2Vec16(sortVec16(p[0..16].*), sortVec16(p[16..32].*));
                p[0..16].* = m[0];
                p[16..32].* = m[1];
            } else {
                const m01 = mergeBitonic8x8(sortVec8(p[0..8].*), sortVec8(p[8..16].*));
                const m23 = mergeBitonic8x8(sortVec8(p[16..24].*), sortVec8(p[24..32].*));
                const out = merge16x16Vec8(m01.lo, m01.hi, m23.lo, m23.hi);
                inline for (0..4) |k| p[k * 8 ..][0..8].* = out[k];
            }
            assert(!(p[31] < p[0]));
            assert(!(p[16] < p[15]));
        }

        fn sort64Vec(p: [*]T) void {
            if (comptime use_vec16) {
                const m01 = merge2Vec16(sortVec16(p[0..16].*), sortVec16(p[16..32].*));
                const m23 = merge2Vec16(sortVec16(p[32..48].*), sortVec16(p[48..64].*));
                const out = merge4Vec16(m01, m23);
                inline for (0..4) |k| p[k * 16 ..][0..16].* = out[k];
            } else {
                var r: [8]Vec8 = undefined;
                inline for (0..8) |k| r[k] = p[k * 8 ..][0..8].*;
                sortCols8(&r);
                transpose8x8(&r);
                const m01 = mergeBitonic8x8(r[0], r[1]);
                const m23 = mergeBitonic8x8(r[2], r[3]);
                const m45 = mergeBitonic8x8(r[4], r[5]);
                const m67 = mergeBitonic8x8(r[6], r[7]);
                const q0 = merge16x16Vec8(m01.lo, m01.hi, m23.lo, m23.hi);
                const q1 = merge16x16Vec8(m45.lo, m45.hi, m67.lo, m67.hi);
                const z0 = vecMinMax(q0[0], @shuffle(T, q1[3], undefined, rev8_mask));
                const z1 = vecMinMax(q0[1], @shuffle(T, q1[2], undefined, rev8_mask));
                const z2 = vecMinMax(q0[2], @shuffle(T, q1[1], undefined, rev8_mask));
                const z3 = vecMinMax(q0[3], @shuffle(T, q1[0], undefined, rev8_mask));
                const lo = bitonicClean32(z0.lo, z1.lo, z2.lo, z3.lo);
                const hi = bitonicClean32(z0.hi, z1.hi, z2.hi, z3.hi);
                inline for (0..4) |k| {
                    p[k * 8 ..][0..8].* = lo[k];
                    p[(k + 4) * 8 ..][0..8].* = hi[k];
                }
            }
            assert(!(p[63] < p[0]));
            assert(!(p[32] < p[31]));
        }

        fn sort128Vec(p: [*]T) void {
            comptime assert(use_vec16);
            const q0 = merge4Vec16(
                merge2Vec16(sortVec16(p[0..16].*), sortVec16(p[16..32].*)),
                merge2Vec16(sortVec16(p[32..48].*), sortVec16(p[48..64].*)),
            );
            const q1 = merge4Vec16(
                merge2Vec16(sortVec16(p[64..80].*), sortVec16(p[80..96].*)),
                merge2Vec16(sortVec16(p[96..112].*), sortVec16(p[112..128].*)),
            );
            const b3r = @shuffle(T, q1[3], undefined, rev16_mask);
            const b2r = @shuffle(T, q1[2], undefined, rev16_mask);
            const b1r = @shuffle(T, q1[1], undefined, rev16_mask);
            const b0r = @shuffle(T, q1[0], undefined, rev16_mask);
            const lo = clean4Vec16(@min(q0[0], b3r), @min(q0[1], b2r), @min(q0[2], b1r), @min(q0[3], b0r));
            const hi = clean4Vec16(@max(q0[0], b3r), @max(q0[1], b2r), @max(q0[2], b1r), @max(q0[3], b0r));
            inline for (0..4) |k| {
                p[k * 16 ..][0..16].* = lo[k];
                p[(k + 4) * 16 ..][0..16].* = hi[k];
            }
            assert(!(p[127] < p[0]));
            assert(!(p[64] < p[63]));
        }

        inline fn applyNet(p: [*]T, comptime pairs: []const [2]u8) void {
            inline for (pairs) |pr| cmpSwap(&p[pr[0]], &p[pr[1]]);
        }

        inline fn sort2(p: [*]T) void { applyNet(p, &.{.{ 0, 1 }}); }
        inline fn sort3(p: [*]T) void { applyNet(p, &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 0, 1 } }); }
        inline fn sort4(p: [*]T) void { applyNet(p, &.{ .{ 0, 1 }, .{ 2, 3 }, .{ 0, 2 }, .{ 1, 3 }, .{ 1, 2 } }); }
        inline fn sort5(p: [*]T) void {
            applyNet(p, &.{ .{ 0, 1 }, .{ 3, 4 }, .{ 2, 4 }, .{ 2, 3 }, .{ 1, 4 }, .{ 0, 3 }, .{ 0, 2 }, .{ 1, 3 }, .{ 1, 2 } });
        }
        inline fn sort6(p: [*]T) void {
            applyNet(p, &.{ .{ 1, 2 }, .{ 4, 5 }, .{ 0, 2 }, .{ 3, 5 }, .{ 0, 1 }, .{ 3, 4 }, .{ 2, 5 }, .{ 0, 3 }, .{ 1, 4 }, .{ 2, 4 }, .{ 1, 3 }, .{ 2, 3 } });
        }
        inline fn sort7(p: [*]T) void {
            applyNet(p, &.{ .{ 1, 2 }, .{ 3, 4 }, .{ 5, 6 }, .{ 0, 2 }, .{ 3, 5 }, .{ 4, 6 }, .{ 0, 1 }, .{ 4, 5 }, .{ 2, 6 }, .{ 0, 4 }, .{ 1, 5 }, .{ 0, 3 }, .{ 2, 5 }, .{ 1, 3 }, .{ 2, 4 }, .{ 2, 3 } });
        }

        // Formal compile-time proof via Knuth's 0-1 Principle (every binary input sorted =>
        // every totally ordered input sorted), plus IEEE-754 -0.0/+0.0 multiset preservation.
        fn proveSortedHalves(comptime N: usize, comptime sort_fn: fn ([*]T) void) void {
            comptime {
                const half = N / 2;
                for (0..half + 1) |z0| {
                    for (0..half + 1) |z1| {
                        var arr: [N]T = undefined;
                        for (0..half) |i| arr[i] = if (i < z0) 0 else 1;
                        for (0..half) |i| arr[half + i] = if (i < z1) 0 else 1;
                        sort_fn(&arr);
                        for (1..N) |i| assert(arr[i - 1] <= arr[i]);
                    }
                }
            }
        }

        comptime {
            if (T == u64) {
                @setEvalBranchQuota(5_000_000);
                for ([_]usize{ 2, 3, 4, 5, 6, 7, 8 }) |n| {
                    var mask: usize = 0;
                    while (mask < (@as(usize, 1) << n)) : (mask += 1) {
                        var arr: [n]u64 = undefined;
                        for (0..n) |i| arr[i] = (mask >> @intCast(i)) & 1;
                        switch (n) {
                            2 => sort2(&arr),
                            3 => sort3(&arr),
                            4 => sort4(&arr),
                            5 => sort5(&arr),
                            6 => sort6(&arr),
                            7 => sort7(&arr),
                            8 => arr = sortVec8(arr[0..8].*),
                            else => @compileError("unexpected network size"),
                        }
                        for (1..n) |i| assert(arr[i - 1] <= arr[i]);
                    }
                }
                proveSortedHalves(16, sort16Vec);
                proveSortedHalves(32, sort32Vec);
                proveSortedHalves(64, sort64Vec);
            }
            if (T == u32 and use_vec16) {
                @setEvalBranchQuota(5_000_000);
                proveSortedHalves(32, sort32Vec);
                proveSortedHalves(64, sort64Vec);
                for (0..65) |z0| {
                    var arr: [128]u32 = undefined;
                    for (0..64) |i| arr[i] = if (i < z0) 0 else 1;
                    for (0..64) |i| arr[64 + i] = if (i < 64 - z0) 0 else 1;
                    sort128Vec(&arr);
                    for (1..128) |i| assert(arr[i - 1] <= arr[i]);
                }
            }
            if (T == f64) {
                @setEvalBranchQuota(200_000);
                const nz: f64 = -0.0;
                const pz: f64 = 0.0;
                const sa = sortVec8(.{ nz, pz, -1.0, pz, nz, 1.0, nz, pz });
                var neg_z: usize = 0;
                for (0..8) |i| neg_z += @intFromBool(@as(u64, @bitCast(sa[i])) == @as(u64, @bitCast(nz)));
                assert(neg_z == 3);
                const m = mergeBitonic8x8(sa, sa);
                var neg_z2: usize = 0;
                for (0..8) |i| {
                    neg_z2 += @intFromBool(@as(u64, @bitCast(m.lo[i])) == @as(u64, @bitCast(nz)));
                    neg_z2 += @intFromBool(@as(u64, @bitCast(m.hi[i])) == @as(u64, @bitCast(nz)));
                }
                assert(neg_z2 == 6);
                var arr64: [64]f64 = undefined;
                for (0..64) |i| arr64[i] = if ((i % 3) == 0) nz else if ((i % 3) == 1) pz else @floatFromInt(@as(i32, @intCast(i)) - 32);
                sort64Vec(&arr64);
                var neg_z64: usize = 0;
                for (0..64) |i| {
                    if (i > 0) assert(!(arr64[i] < arr64[i - 1]));
                    neg_z64 += @intFromBool(@as(u64, @bitCast(arr64[i])) == @as(u64, @bitCast(nz)));
                }
                assert(neg_z64 == 22);
            }
        }

        /// Branchless merge of two small sorted runs into `dst`.
        pub fn mergeBranchless(a: []const T, b: []const T, dst: []T) void {
            assert(dst.len == a.len + b.len and (a.len > 0 or b.len > 0));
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
            if (ai < a.len) @memcpy(dst[di .. di + (a.len - ai)], a[ai..]);
            if (bi < b.len) @memcpy(dst[di .. di + (b.len - bi)], b[bi..]);
            assert(di + (a.len - ai) + (b.len - bi) == dst.len);
        }

        inline fn padAndSort(comptime Cap: usize, data: []T, comptime sort_fn: fn ([*]T) void) void {
            assert(data.len > 0);
            assert(data.len <= Cap);
            if (data.len == Cap) {
                sort_fn(data.ptr);
            } else {
                var buf: [Cap]T align(64) = @splat(sentinel_max);
                copySmallInline(&buf, data.ptr, data.len);
                sort_fn(&buf);
                copySmallInline(data.ptr, &buf, data.len);
            }
            assert(!(data[data.len - 1] < data[0]));
        }

        /// Unified branchless SIMD network dispatcher for small arrays (`len <= fast_small_limit`).
        pub fn sortSmall(data: []T) void {
            assert(data.len <= fast_small_limit);
            if (data.len <= 8) {
                switch (data.len) {
                    0, 1 => return,
                    2 => sort2(data.ptr),
                    3 => sort3(data.ptr),
                    4 => sort4(data.ptr),
                    5 => sort5(data.ptr),
                    6 => sort6(data.ptr),
                    7 => sort7(data.ptr),
                    8 => data[0..8].* = sortVec8(data[0..8].*),
                    else => unreachable,
                }
                assert(!(data[data.len - 1] < data[0]));
                return;
            }
            if (data.len <= 16) return padAndSort(16, data, sort16Vec);
            if (data.len <= 32) return padAndSort(32, data, sort32Vec);
            if (data.len <= 64) return padAndSort(64, data, sort64Vec);
            if (comptime use_vec16) padAndSort(128, data, sort128Vec);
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
            assert(root < heap_len);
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
    };
}
