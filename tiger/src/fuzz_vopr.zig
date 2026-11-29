const std = @import("std");
const assert = std.debug.assert;
const nfss = @import("nfss_tiger.zig");
const KeyOps = @import("keys.zig").KeyOps;
const c = @cImport({
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
});

const Prng = struct {
    state: u64,

    fn next(self: *Prng) u64 {
        self.state +%= 0x9e3779b97f4a7c15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    fn bound(self: *Prng, n: usize) usize {
        return @intCast(self.next() % n);
    }
};

/// Exact sorted raw-bit copy oracle (eliminates any hash-fingerprint collision!).
/// Verifies BOTH:
/// 1. Exact bit-for-bit multiset preservation (every raw bit pattern, including -0.0, +0.0, NaN payloads).
/// 2. Strict numeric non-decreasing order with all NaN values in the suffix.
pub fn verifySortedAndExact(
    comptime T: type,
    before: []const T,
    after: []const T,
    bits_a: []KeyOps(T).Unsigned,
    bits_b: []KeyOps(T).Unsigned,
) void {
    const U = KeyOps(T).Unsigned;
    assert(before.len == after.len);
    assert(bits_a.len >= before.len and bits_b.len >= after.len);

    for (before, 0..) |x, i| bits_a[i] = @bitCast(x);
    for (after, 0..) |x, i| bits_b[i] = @bitCast(x);
    std.mem.sort(U, bits_a[0..before.len], {}, std.sort.asc(U));
    std.mem.sort(U, bits_b[0..after.len], {}, std.sort.asc(U));
    if (!std.mem.eql(U, bits_a[0..before.len], bits_b[0..after.len])) {
        @panic("EXACT RAW-BIT MULTISET MISMATCH");
    }

    if (after.len < 2) return;
    if (comptime @typeInfo(T) == .float) {
        var saw_nan = false;
        var prev_valid: ?T = null;
        for (after) |x| {
            if (std.math.isNan(x)) {
                saw_nan = true;
            } else {
                if (saw_nan) @panic("NON-NAN AFTER NAN");
                if (prev_valid) |p| {
                    if (x < p) @panic("FLOAT ARRAY NOT SORTED");
                }
                prev_valid = x;
            }
        }
    } else {
        for (1..after.len) |i| {
            if (after[i] < after[i - 1]) @panic("INT ARRAY NOT SORTED");
        }
    }
}

fn randNan(rng: *Prng) f64 {
    const sign: u64 = (rng.next() & 1) << 63;
    const payload: u64 = (rng.next() & 0x000F_FFFF_FFFF_FFFF) | 1;
    return @bitCast(sign | 0x7FF0_0000_0000_0000 | payload);
}

fn fillCorePattern(comptime T: type, buf: []T, pattern: u32, rng: *Prng) void {
    const is_f = @typeInfo(T) == .float;
    const is_s = @typeInfo(T) == .int and @typeInfo(T).int.signedness == .signed;
    const U = KeyOps(T).Unsigned;
    if (buf.len == 0) return;

    switch (pattern) {
        0 => { // Uniform random full range
            for (buf) |*x| {
                const r = rng.next();
                x.* = if (comptime is_f) @as(T, @floatFromInt(@as(i64, @bitCast(r)))) / 1e15 else @bitCast(@as(U, @truncate(r)));
            }
        },
        1 => { // All equal
            const v: T = if (comptime is_f) -0.0 else if (comptime is_s) std.math.minInt(T) else std.math.maxInt(T);
            @memset(buf, v);
        },
        2 => { // Extremes + signed zeros + varied quiet/signaling NaN payloads + subnormals + infs
            for (buf) |*x| {
                const k = rng.next() & 7;
                if (comptime is_f) {
                    x.* = switch (k) {
                        0 => -std.math.inf(T),
                        1 => std.math.inf(T),
                        2 => -0.0,
                        3 => 0.0,
                        4 => randNan(rng),
                        5 => -std.math.floatMax(T),
                        6 => std.math.floatMax(T),
                        else => std.math.floatTrueMin(T) * (if ((rng.next() & 1) == 0) @as(T, 1.0) else @as(T, -1.0)),
                    };
                } else {
                    x.* = switch (k) {
                        0 => std.math.minInt(T),
                        1 => std.math.maxInt(T),
                        2 => 0,
                        3 => 1,
                        4 => if (comptime is_s) -1 else std.math.maxInt(T) - 1,
                        else => @bitCast(if (@sizeOf(T) == 8) rng.next() else @as(u32, @truncate(rng.next()))),
                    };
                }
            }
        },
        3 => { // Heavy tail / 1% extreme outliers
            for (buf) |*x| {
                if ((rng.next() % 100) == 0) {
                    x.* = if (comptime is_f) 1e300 else std.math.maxInt(T);
                } else {
                    const small = rng.next() & 0xFFFF;
                    x.* = if (comptime is_f) @floatFromInt(small) else @intCast(small);
                }
            }
        },
        4 => { // Few unique (17 values)
            var vals: [17]T = undefined;
            for (&vals) |*v| {
                const r = rng.next();
                v.* = if (comptime is_f) @floatFromInt(@as(i32, @truncate(@as(i64, @bitCast(r))))) else @bitCast(if (@sizeOf(T) == 8) r else @as(u32, @truncate(r)));
            }
            for (buf) |*x| x.* = vals[rng.bound(17)];
        },
        5 => { // Nearly sorted (2% swaps)
            for (buf, 0..) |*x, idx| x.* = if (comptime is_f) @floatFromInt(idx) else @intCast(idx);
            const swaps = @max(1, buf.len / 50);
            if (buf.len >= 2) {
                for (0..swaps) |_| {
                    const a = rng.bound(buf.len);
                    const b = rng.bound(buf.len);
                    const t = buf[a];
                    buf[a] = buf[b];
                    buf[b] = t;
                }
            }
        },
        6 => { // Reverse sorted + organ pipe
            for (buf, 0..) |*x, idx| {
                const v = if (idx < buf.len / 2) idx else buf.len - idx;
                x.* = if (comptime is_f) @floatFromInt(v) else @intCast(v);
            }
        },
        7 => { // Narrow carry-crossing span (near 0 or 2^(W-1))
            for (buf) |*x| {
                const off = rng.next() & 0x3FF;
                if (comptime is_f) {
                    x.* = @as(T, @floatFromInt(off)) * 1e-10 - 5e-8;
                } else if (comptime is_s) {
                    x.* = @as(T, @intCast(off)) - 512;
                } else {
                    const base: T = (@as(T, 1) << (@bitSizeOf(T) - 1)) - 512;
                    x.* = base +% @as(T, @intCast(off));
                }
            }
        },
        8 => { // Clustered 5 tight clusters + noise
            for (buf) |*x| {
                const cluster = (rng.next() % 5) * 1_000_000_000;
                const noise = rng.next() & 0xFFF;
                x.* = if (comptime is_f) @floatFromInt(cluster + noise) else @bitCast(@as(U, @truncate(cluster + noise)));
            }
        },
        9 => { // Zipfian heavy-hitter (30% hot mode + 20% top-32 + 50% full-range unique tail)
            const mode_r = rng.next();
            const mode_v: T = if (comptime is_f) (if ((mode_r & 1) == 0) -0.0 else 42.25) else @bitCast(@as(U, @truncate(mode_r)));
            var hot: [32]T = undefined;
            for (&hot, 0..) |*h, j| {
                const r = rng.next();
                h.* = if (comptime is_f) @as(T, @floatFromInt(@as(i32, @intCast(j)) - 16)) * 0.5 else @bitCast(@as(U, @truncate(r)));
            }
            for (buf) |*x| {
                const p = rng.next() % 100;
                if (p < 30) {
                    x.* = mode_v;
                } else if (p < 50) {
                    x.* = hot[rng.bound(32)];
                } else {
                    const r = rng.next();
                    x.* = if (comptime is_f) @as(T, @floatFromInt(@as(i64, @bitCast(r)))) / 1e14 else @bitCast(@as(U, @truncate(r)));
                }
            }
        },
        10 => { // Multi-run sawtooth (k = 2..16 ascending & descending runs)
            const runs = 2 + rng.bound(15);
            const run_len = @max(1, (buf.len + runs - 1) / runs);
            const rev_mask = rng.next();
            for (buf, 0..) |*x, idx| {
                const r_id = idx / run_len;
                const pos = idx % run_len;
                const desc = ((rev_mask >> @intCast(r_id & 63)) & 1) == 1;
                const val = if (desc) run_len - pos else pos;
                x.* = if (comptime is_f) @floatFromInt(val) else @intCast(val);
            }
        },
        11 => { // Unbalanced append/prepend (90-99% sorted run + 1-10% random tail/head -> tail1/tail10/head1)
            const tail_pct = 1 + rng.bound(10);
            const unsorted_n = @max(1, (buf.len * tail_pct) / 100);
            const prepend = (rng.next() & 1) == 1;
            const split = if (prepend) unsorted_n else buf.len - unsorted_n;
            for (buf, 0..) |*x, idx| {
                const in_unsorted = if (prepend) idx < split else idx >= split;
                if (in_unsorted) {
                    const r = rng.next();
                    x.* = if (comptime is_f) @as(T, @floatFromInt(@as(i32, @truncate(@as(i64, @bitCast(r)))))) * 0.25 else @bitCast(@as(U, @truncate(r)));
                } else {
                    const v = idx * 4;
                    x.* = if (comptime is_f) @floatFromInt(v) else @intCast(v);
                }
            }
        },
        12 => { // Sparse disjoint bit-planes / Morton Z-order + common MSB (stresses active-bit LSD plans)
            const msb_prefix: u64 = (rng.next() & 0xFFFF_0000_0000_0000);
            for (buf) |*x| {
                const r = rng.next();
                if (comptime is_f) {
                    // Sparse quantized floats with large gaps
                    const band = (r & 0x3F);
                    const sub = ((r >> 8) & 0xFF);
                    x.* = @as(T, @floatFromInt(band)) * 1e6 + @as(T, @floatFromInt(sub)) * 1e-3;
                } else if (comptime @sizeOf(T) == 8) {
                    const v: u64 = msb_prefix | ((r & 0x7F) << 37) | (((r >> 7) & 0x3F) << 19) | ((r >> 13) & 0x1F);
                    x.* = @bitCast(v);
                } else {
                    const v: u32 = (@as(u32, @truncate(msb_prefix >> 32)) & 0xF000_0000) |
                        (@as(u32, @truncate(r & 0x1F)) << 21) |
                        (@as(u32, @truncate((r >> 5) & 0x1F)) << 10) |
                        @as(u32, @truncate((r >> 10) & 0x1F));
                    x.* = @bitCast(v);
                }
            }
        },
        13 => { // High-cardinality f64 (wide-exponent OR linear) + dense -0.0/+0.0/subnormals/infs/NaNs (bypasses DuplicateOps!)
            const wide_exp = (rng.next() & 1) == 1;
            for (buf) |*x| {
                const p = rng.next() % 100;
                if (comptime is_f) {
                    if (p < 5) {
                        x.* = -0.0;
                    } else if (p < 10) {
                        x.* = 0.0;
                    } else if (p < 12) {
                        x.* = randNan(rng);
                    } else if (p < 14) {
                        x.* = if ((rng.next() & 1) == 0) -std.math.inf(T) else std.math.inf(T);
                    } else if (p < 16) {
                        x.* = std.math.floatTrueMin(T) * @as(T, @floatFromInt(@as(i16, @truncate(@as(i64, @bitCast(rng.next()))))));
                    } else if (wide_exp) {
                        const raw = rng.next();
                        const exp: u64 = 1 + (raw % 2046);
                        const mant: u64 = (raw >> 12) & 0x000F_FFFF_FFFF_FFFF;
                        const sign: u64 = (raw >> 63) << 63;
                        x.* = @bitCast(sign | (exp << 52) | mant);
                    } else {
                        const r = @as(i64, @bitCast(rng.next()));
                        x.* = @as(T, @floatFromInt(r)) * 1e-17;
                    }
                } else {
                    if (p < 8) {
                        x.* = std.math.minInt(T);
                    } else if (p < 16) {
                        x.* = std.math.maxInt(T);
                    } else {
                        const r = rng.next();
                        x.* = @bitCast(@as(U, @truncate((r & 0x00FF_FFFF_FFFF_FFFF) | 0x5A00_0000_0000_0000)));
                    }
                }
            }
        },
        else => { // Pattern 14: Ninther / anti-quicksort killer (extreme spikes at 8-stride sample points + noisy organ-pipe)
            const s = @max(1, buf.len / 8);
            for (buf, 0..) |*x, idx| {
                const at_sample = (idx % s == 0) or idx + 1 == buf.len;
                if (at_sample) {
                    const hi_spike = ((idx / s) & 1) == 0;
                    if (comptime is_f) {
                        x.* = if (hi_spike) 1e200 else -1e200;
                    } else {
                        x.* = if (hi_spike) std.math.maxInt(T) else std.math.minInt(T);
                    }
                } else {
                    const base = if (idx < buf.len / 2) idx else buf.len - idx;
                    const jitter = rng.next() & 7;
                    x.* = if (comptime is_f) @floatFromInt(base + jitter) else @intCast(base + jitter);
                }
            }
        },
    }
}

fn fillPattern(comptime T: type, buf: []T, pattern: u32, rng: *Prng) void {
    if (pattern < 15 or buf.len < 8) {
        fillCorePattern(T, buf, pattern % 15, rng);
        return;
    }
    // Pattern 15: Multi-regime splice (2-4 different regimes concatenated into one array)
    const parts = 2 + rng.bound(3);
    var pos: usize = 0;
    for (0..parts) |k| {
        const end = if (k + 1 == parts) buf.len else pos + 1 + rng.bound(@max(1, (buf.len - pos) / (parts - k)));
        const p: u32 = @intCast(rng.bound(15));
        fillCorePattern(T, buf[pos..@min(end, buf.len)], p, rng);
        pos = @min(end, buf.len);
        if (pos >= buf.len) break;
    }
}

fn fuzzType(comptime T: type, comptime geom: nfss.CacheGeometry, cases: usize, max_len: usize, seed: u64, label: [*:0]const u8) void {
    const S = nfss.Sorter(T, geom);
    const U = KeyOps(T).Unsigned;
    const guard_pad: usize = 16;
    const guard_bits: U = if (comptime @sizeOf(U) == 8) 0x7FF0_DEAD_BEEF_CAFE else 0xA5A5_5A5A;
    const guard_val: T = @bitCast(guard_bits);

    const ws_raw = c.aligned_alloc(128, (@sizeOf(S.Workspace) + 127) & ~@as(usize, 127)).?;
    defer c.free(ws_raw);
    const ws: *S.Workspace = @ptrCast(@alignCast(ws_raw));
    ws.initCanaries();

    const alloc_elems = max_len + 2 * guard_pad + 16;
    const max_bytes = ((alloc_elems * @sizeOf(T)) + 127) & ~@as(usize, 127);
    const before_ptr: [*]T = @ptrCast(@alignCast(c.aligned_alloc(128, @max(max_bytes, 128)).?));
    const work_storage: [*]T = @ptrCast(@alignCast(c.aligned_alloc(128, @max(max_bytes, 128)).?));
    const bits_a_ptr: [*]U = @ptrCast(@alignCast(c.aligned_alloc(128, @max(max_bytes, 128)).?));
    const bits_b_ptr: [*]U = @ptrCast(@alignCast(c.aligned_alloc(128, @max(max_bytes, 128)).?));
    defer c.free(before_ptr);
    defer c.free(work_storage);
    defer c.free(bits_a_ptr);
    defer c.free(bits_b_ptr);

    var rng = Prng{ .state = seed };
    const lmax: usize = S.params.leaf_keys_max;
    const boundary_lens = [_]usize{
        0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 15, 16, 17, 31, 32, 33,
        63, 64, 65, 127, 128, 129, 255, 256, 257, 511, 512, 513,
        1023, 1024, 1025, 2047, 2048, 2049, 4095, 4096, 4097, 8192,
        16383, 16384, 16385, 32767, 32768, 32769,
        lmax - 1, lmax, lmax + 1, 131_073, 262_145, 300_000, 524_289,
    };
    const num_patterns: usize = 16;
    var total_runs: usize = 0;

    const runOne = struct {
        fn exec(
            len: usize,
            pat: u32,
            misalign: usize,
            bptr: [*]T,
            wstor: [*]T,
            ba: [*]U,
            bb: [*]U,
            wsp: *S.Workspace,
            r: *Prng,
        ) void {
            const pre = wstor[0..misalign];
            const work = wstor[misalign .. misalign + len];
            const post = wstor[misalign + len .. misalign + len + guard_pad];
            @memset(pre, guard_val);
            @memset(post, guard_val);
            const before = bptr[0..len];
            fillPattern(T, before, pat, r);
            @memcpy(work, before);
            S.sortWithWorkspace(work, wsp);
            for (pre) |g| if (@as(U, @bitCast(g)) != guard_bits) @panic("PRE-BUFFER GUARD CLOBBERED");
            for (post) |g| if (@as(U, @bitCast(g)) != guard_bits) @panic("POST-BUFFER GUARD CLOBBERED");
            verifySortedAndExact(T, before, work, ba[0..len], bb[0..len]);
        }
    }.exec;

    for (boundary_lens) |len| {
        if (len > max_len) continue;
        for (0..num_patterns) |pat| {
            const misalign: usize = 1 + (total_runs % 15);
            runOne(len, @intCast(pat), misalign, before_ptr, work_storage, bits_a_ptr, bits_b_ptr, ws, &rng);
            total_runs += 1;
        }
    }
    for (0..cases) |_| {
        const bucket = rng.next() % 10;
        const len: usize = if (bucket < 5)
            rng.bound(256)
        else if (bucket < 8)
            rng.bound(8192)
        else if (bucket < 9)
            rng.bound(70_000)
        else
            rng.bound(@min(max_len, 280_000));
        const pat: u32 = @intCast(rng.next() % num_patterns);
        const misalign: usize = 1 + (total_runs % 15);
        runOne(len, pat, misalign, before_ptr, work_storage, bits_a_ptr, bits_b_ptr, ws, &rng);
        total_runs += 1;
    }
    _ = c.printf("PASS %-18s %zu cases (16 patterns + misaligned sentinels + >256K + exact raw-bit oracle)\n", label, total_runs);
}

pub fn main() void {
    const scale: usize = blk: {
        const env = c.getenv("VOPR_SCALE");
        if (env != null) break :blk @max(@as(usize, 1), @as(usize, @intCast(c.atoi(env.?))));
        break :blk 1;
    };
    _ = c.printf("=== TigerStyle VOPR Deterministic Simulation Fuzzer (16 patterns, misaligned redzones, scale=%zu) ===\n", scale);
    fuzzType(u64, nfss.CacheGeometry.apple_silicon, 12000 * scale, 524_320, 101, "u64 apple_silicon");
    fuzzType(i64, nfss.CacheGeometry.apple_silicon, 12000 * scale, 524_320, 202, "i64 apple_silicon");
    fuzzType(u32, nfss.CacheGeometry.apple_silicon, 12000 * scale, 524_320, 303, "u32 apple_silicon");
    fuzzType(f64, nfss.CacheGeometry.apple_silicon, 12000 * scale, 524_320, 404, "f64 apple_silicon");
    fuzzType(u64, nfss.CacheGeometry.x86_proxy, 6000 * scale, 524_320, 505, "u64 x86_proxy");
    fuzzType(i64, nfss.CacheGeometry.x86_proxy, 6000 * scale, 524_320, 606, "i64 x86_proxy");
    fuzzType(u32, nfss.CacheGeometry.x86_proxy, 6000 * scale, 524_320, 707, "u32 x86_proxy");
    fuzzType(f64, nfss.CacheGeometry.x86_proxy, 6000 * scale, 524_320, 808, "f64 x86_proxy");
    _ = c.printf("=== ALL 8 VOPR FUZZ SUITES PASSED ===\n");
}
