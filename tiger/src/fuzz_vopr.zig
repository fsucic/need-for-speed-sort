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

fn fillPattern(comptime T: type, buf: []T, pattern: u32, rng: *Prng) void {
    const is_f = @typeInfo(T) == .float;
    const is_s = @typeInfo(T) == .int and @typeInfo(T).int.signedness == .signed;
    const U = KeyOps(T).Unsigned;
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
                        4 => blk: {
                            // Varied positive/negative quiet and signaling NaN bit payloads
                            const sign: u64 = (rng.next() & 1) << 63;
                            const payload: u64 = (rng.next() & 0x000F_FFFF_FFFF_FFFF) | 1;
                            break :blk @bitCast(sign | 0x7FF0_0000_0000_0000 | payload);
                        },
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
        3 => { // Heavy tail / single huge sentinel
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
            for (buf, 0..) |*x, idx| {
                x.* = if (comptime is_f) @floatFromInt(idx) else @intCast(idx);
            }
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
        7 => { // Narrow carry-crossing span (e.g. near 0 or 2^63)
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
        else => { // Clustered 5 tight clusters + noise
            for (buf) |*x| {
                const cluster = (rng.next() % 5) * 1_000_000_000;
                const noise = rng.next() & 0xFFF;
                x.* = if (comptime is_f) @floatFromInt(cluster + noise) else @bitCast(@as(U, @truncate(cluster + noise)));
            }
        },
    }
}

fn fuzzType(comptime T: type, comptime geom: nfss.CacheGeometry, cases: usize, max_len: usize, seed: u64, label: [*:0]const u8) void {
    const S = nfss.Sorter(T, geom);
    const U = KeyOps(T).Unsigned;
    const ws_raw = c.aligned_alloc(128, (@sizeOf(S.Workspace) + 127) & ~@as(usize, 127)).?;
    defer c.free(ws_raw);
    const ws: *S.Workspace = @ptrCast(@alignCast(ws_raw));
    ws.initCanaries();

    const max_bytes = ((max_len * @sizeOf(T)) + 127) & ~@as(usize, 127);
    const before_ptr: [*]T = @ptrCast(@alignCast(c.aligned_alloc(128, @max(max_bytes, 128)).?));
    const work_ptr: [*]T = @ptrCast(@alignCast(c.aligned_alloc(128, @max(max_bytes, 128)).?));
    const bits_a_ptr: [*]U = @ptrCast(@alignCast(c.aligned_alloc(128, @max(max_bytes, 128)).?));
    const bits_b_ptr: [*]U = @ptrCast(@alignCast(c.aligned_alloc(128, @max(max_bytes, 128)).?));
    defer c.free(before_ptr);
    defer c.free(work_ptr);
    defer c.free(bits_a_ptr);
    defer c.free(bits_b_ptr);

    var rng = Prng{ .state = seed };
    const lmax: usize = S.params.leaf_keys_max;
    const boundary_lens = [_]usize{
        0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 15, 16, 17, 31, 32, 33,
        63, 64, 65, 127, 128, 129, 255, 256, 257, 511, 512, 513,
        1023, 1024, 1025, 2047, 2048, 2049, 4096, 8192, 16383, 16384, 16385,
        32767, 32768, 32769, lmax - 1, lmax, lmax + 1, 200_000,
    };
    var total_runs: usize = 0;
    for (boundary_lens) |len| {
        if (len > max_len) continue;
        for (0..9) |pat| {
            const before = before_ptr[0..len];
            const work = work_ptr[0..len];
            fillPattern(T, before, @intCast(pat), &rng);
            @memcpy(work, before);
            S.sortWithWorkspace(work, ws);
            verifySortedAndExact(T, before, work, bits_a_ptr[0..len], bits_b_ptr[0..len]);
            total_runs += 1;
        }
    }
    for (0..cases) |_| {
        const bucket = rng.next() % 10;
        const len: usize = if (bucket < 6)
            rng.bound(256)
        else if (bucket < 9)
            rng.bound(8192)
        else
            rng.bound(@min(max_len, 220_000));
        const pat: u32 = @intCast(rng.next() % 9);
        const before = before_ptr[0..len];
        const work = work_ptr[0..len];
        fillPattern(T, before, pat, &rng);
        @memcpy(work, before);
        S.sortWithWorkspace(work, ws);
        verifySortedAndExact(T, before, work, bits_a_ptr[0..len], bits_b_ptr[0..len]);
        total_runs += 1;
    }
    _ = c.printf("PASS %-18s %zu cases (ReleaseSafe asserts + canaries + exact sorted raw-bit oracle)\n", label, total_runs);
}

pub fn main() void {
    const scale: usize = blk: {
        const env = c.getenv("VOPR_SCALE");
        if (env != null) break :blk @max(@as(usize, 1), @as(usize, @intCast(c.atoi(env.?))));
        break :blk 1;
    };
    _ = c.printf("=== TigerStyle VOPR Deterministic Simulation Fuzzer (exact raw-bit oracle, scale=%zu) ===\n", scale);
    fuzzType(u64, nfss.CacheGeometry.apple_silicon, 12000 * scale, 220_000, 101, "u64 apple_silicon");
    fuzzType(i64, nfss.CacheGeometry.apple_silicon, 12000 * scale, 220_000, 202, "i64 apple_silicon");
    fuzzType(u32, nfss.CacheGeometry.apple_silicon, 12000 * scale, 220_000, 303, "u32 apple_silicon");
    fuzzType(f64, nfss.CacheGeometry.apple_silicon, 12000 * scale, 220_000, 404, "f64 apple_silicon");
    fuzzType(u64, nfss.CacheGeometry.x86_proxy, 6000 * scale, 220_000, 505, "u64 x86_proxy");
    fuzzType(i64, nfss.CacheGeometry.x86_proxy, 6000 * scale, 220_000, 606, "i64 x86_proxy");
    fuzzType(u32, nfss.CacheGeometry.x86_proxy, 6000 * scale, 220_000, 707, "u32 x86_proxy");
    fuzzType(f64, nfss.CacheGeometry.x86_proxy, 6000 * scale, 220_000, 808, "f64 x86_proxy");
    _ = c.printf("=== ALL 8 VOPR FUZZ SUITES PASSED ===\n");
}
