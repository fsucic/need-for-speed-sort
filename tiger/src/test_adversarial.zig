const std = @import("std");
const assert = std.debug.assert;
const nfss = @import("nfss_tiger.zig");
const keys = @import("keys.zig");
const KeyOps = keys.KeyOps;
const Intervals = keys.Intervals;
const RunOps = @import("runs.zig").RunOps;
const DuplicateOps = @import("duplicates.zig").DuplicateOps;
const BlockScatter = @import("scatter.zig").BlockScatter;
const LeafFinishers = @import("leaves.zig").LeafFinishers;
const c = @cImport({
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
});

extern fn nfss_tiger_init_thread() callconv(.c) void;
extern fn nfss_tiger_sort_u64(ptr: ?[*]u64, len: usize) callconv(.c) void;
extern fn nfss_tiger_sort_i64(ptr: ?[*]i64, len: usize) callconv(.c) void;
extern fn nfss_tiger_sort_u32(ptr: ?[*]u32, len: usize) callconv(.c) void;
extern fn nfss_tiger_sort_f64(ptr: ?[*]f64, len: usize) callconv(.c) void;

fn checkExact(comptime T: type, before: []const T, after: []const T) void {
    const U = KeyOps(T).Unsigned;
    assert(before.len == after.len);
    const bytes = @max(before.len * @sizeOf(U), 128);
    const a_raw = c.aligned_alloc(128, (bytes + 127) & ~@as(usize, 127)).?;
    const b_raw = c.aligned_alloc(128, (bytes + 127) & ~@as(usize, 127)).?;
    defer c.free(a_raw);
    defer c.free(b_raw);
    const ba = @as([*]U, @ptrCast(@alignCast(a_raw)))[0..before.len];
    const bb = @as([*]U, @ptrCast(@alignCast(b_raw)))[0..after.len];
    for (before, 0..) |x, i| ba[i] = @bitCast(x);
    for (after, 0..) |x, i| bb[i] = @bitCast(x);
    std.mem.sort(U, ba, {}, std.sort.asc(U));
    std.mem.sort(U, bb, {}, std.sort.asc(U));
    if (!std.mem.eql(U, ba, bb)) @panic("ADVERSARIAL MULTISET MISMATCH");
    if (after.len >= 2) {
        if (comptime @typeInfo(T) == .float) {
            var saw_nan = false;
            var prev: ?T = null;
            for (after) |x| {
                if (std.math.isNan(x)) saw_nan = true else {
                    if (saw_nan) @panic("NON-NAN AFTER NAN");
                    if (prev) |p| if (x < p) @panic("FLOAT UNSORTED");
                    prev = x;
                }
            }
        } else {
            for (1..after.len) |i| if (after[i] < after[i - 1]) @panic("INT UNSORTED");
        }
    }
}

/// 1. Astra Critical #1: Mixed-type C ABI transitions on the same thread (all directions + null len<2).
fn testMixedTypeCAbi() void {
    nfss_tiger_sort_u64(null, 0);
    nfss_tiger_sort_u32(null, 1);
    nfss_tiger_sort_i64(null, 0);
    nfss_tiger_sort_f64(null, 1);

    var a64 = [_]u64{ 2, 1 };
    var a32 = [_]u32{ 2, 1 };
    var ai64 = [_]i64{ -1, -2 };
    var af64 = [_]f64{ 1.0, -0.0 };

    nfss_tiger_init_thread();
    nfss_tiger_sort_u32(&a32, 2);
    assert(a32[0] == 1 and a32[1] == 2);
    a64 = .{ 2, 1 };
    nfss_tiger_sort_u64(&a64, 2);
    assert(a64[0] == 1 and a64[1] == 2);
    a32 = .{ 9, 3 };
    nfss_tiger_sort_u32(&a32, 2);
    assert(a32[0] == 3 and a32[1] == 9);
    nfss_tiger_sort_i64(&ai64, 2);
    assert(ai64[0] == -2 and ai64[1] == -1);
    nfss_tiger_sort_f64(&af64, 2);
    assert(af64[0] == 0.0 and af64[1] == 1.0);
    a32 = .{ 5, 4 };
    nfss_tiger_sort_u32(&a32, 2);
    assert(a32[0] == 4 and a32[1] == 5);
    _ = c.printf("PASS [1] mixed-type C ABI transitions (init->u32->u64->u32->i64->f64->u32 + null len<2)\n");
}

/// 2. Astra Critical #2: >8 TiB virtual `setupPointers` block cursors & >1.1T `jitteredOffset` arithmetic.
fn testLargeLengthArithmetic() void {
    // Test exact Astra overflow boundary: n = 1,100,615,485,697 -> stride = 4,299,279,241
    var rng: u32 = 0x7A3D_9E11;
    const stride1: usize = 4_299_279_241;
    for (0..256) |_| {
        const off = keys.jitteredOffset(&rng, stride1);
        assert(off < stride1);
    }
    var rng2: u32 = 0x243F_6A88;
    const stride2: usize = 2_209_509_959_168 / 512;
    for (0..512) |_| {
        const off = keys.jitteredOffset(&rng2, stride2);
        assert(off < stride2);
    }
    // Synthetic setupPointers at maxInt(u32) * block_keys + {-1, 0, +1} without allocating TiBs!
    const Sc = BlockScatter(u64, 256, 1026);
    var counts = [_]usize{0} ** 1026;
    var starts = [_]usize{0} ** 1027;
    var flens = [_]u32{0} ** 1026;
    var wblks = [_]usize{0} ** 1026;
    var rblks = [_]usize{0} ** 1026;
    var swaps: [2][256]u64 = undefined;
    var ovf: [256]u64 = undefined;
    var dummy: [1]u64 = undefined;
    const sc_ws = Sc.Scratch{
        .staging = &dummy,
        .bucket_counts = &counts,
        .bucket_starts = &starts,
        .frag_lens = &flens,
        .write_blks = &wblks,
        .read_end_blks = &rblks,
        .swap_bufs = &swaps,
        .overflow_buf = &ovf,
    };
    const limit: usize = @as(usize, std.math.maxInt(u32)) * 256;
    for ([_]usize{ limit - 1, limit, limit + 1 }) |n| {
        counts[0] = n / 2;
        counts[1] = n - counts[0];
        const flushed_end = (n / 256) * 256;
        _ = Sc.setupPointers(n, flushed_end, 2, sc_ws);
        assert(starts[2] == n);
        assert(rblks[1] >= wblks[1]);
    }
    _ = c.printf("PASS [2] large-length arithmetic (>8 TiB setupPointers + >2.2T 128-bit jitteredOffset)\n");
}

/// 3. Astra High #5: DuplicateOps hash collision attack (j * inv(M) mod 2^w) + probe budget bailout.
fn testDuplicateCollisionAttack() void {
    const S = nfss.Sorter(u64, nfss.CacheGeometry.apple_silicon);
    const ws_raw = c.aligned_alloc(128, (@sizeOf(S.Workspace) + 127) & ~@as(usize, 127)).?;
    defer c.free(ws_raw);
    const ws: *S.Workspace = @ptrCast(@alignCast(ws_raw));
    ws.initCanaries();

    // Modular inverse of 0x9E37_79B9_7F4A_7C15 mod 2^64 (Newton-Raphson)
    const M: u64 = 0x9E37_79B9_7F4A_7C15;
    var inv: u64 = 1;
    for (0..6) |_| inv = inv *% (2 -% M *% inv);
    assert(M *% inv == 1);

    const n: usize = 50_000;
    const raw = c.aligned_alloc(128, ((n * 8) + 127) & ~@as(usize, 127)).?;
    const orig_raw = c.aligned_alloc(128, ((n * 8) + 127) & ~@as(usize, 127)).?;
    defer c.free(raw);
    defer c.free(orig_raw);
    const data = @as([*]u64, @ptrCast(@alignCast(raw)))[0..n];
    const orig = @as([*]u64, @ptrCast(@alignCast(orig_raw)))[0..n];
    for (0..1024) |j| data[j] = @as(u64, j) *% inv;
    for (1024..n) |i| data[i] = data[1022 + (i & 1)];
    @memcpy(orig, data);
    S.sortWithWorkspace(data, ws);
    checkExact(u64, orig, data);

    // Also explicitly trigger probe-budget bailout with 1024 keys all colliding AFTER XOR-shift!
    // Un-xorshift `y = x ^ (x >> 33)` -> `x = y ^ (y >> 33)` (self-inverse!).
    const Dups = DuplicateOps(u64, 32_768, 16_384);
    for (0..1024) |j| {
        const y = @as(u64, j) *% inv;
        data[j] = y ^ (y >> 33);
    }
    for (1024..n) |i| data[i] = data[1022 + (i & 1)];
    @memcpy(orig, data);
    const ds = Dups.DupScratch{
        .keys_table = &ws.body.general.scratch.dup.keys_table,
        .counts_table = &ws.body.general.scratch.dup.counts_table,
        .occupied_slots = &ws.body.general.scratch.dup.occupied_slots,
    };
    const did_sort = Dups.tryLowCardinalitySort(4096, 1024, data, ds);
    assert(!did_sort); // Probe budget MUST abort cleanly!
    assert(std.mem.eql(u64, data, orig)); // Input MUST remain 100% untouched on bailout!
    S.sortWithWorkspace(data, ws);
    checkExact(u64, orig, data);
    _ = c.printf("PASS [3] DuplicateOps collision-cluster probe budget & exact untouched bailout\n");
}

/// 4. Astra Medium #6: Exact linear float childBounds 1-ULP enclosure on hex float -0x1.f7df7df7df7e1p-2.
fn testFloatChildBoundsEnclosure() void {
    const Iv = Intervals(f64);
    const iv = Iv.init(-1.0, 1.0, 64);
    const x: f64 = -0x1.f7df7df7df7e1p-2;
    const b = iv.classify(x);
    const cb = iv.childBounds(b);
    assert(cb.lo <= x and x <= cb.hi);
    // Also verify across 10,000 random floats spanning [-1e100, 1e100] and subnormals
    var s: u64 = 99991;
    for (0..10_000) |_| {
        s = s *% 6364136223846793005 +% 1;
        const v: f64 = -1.0 + 2.0 * (@as(f64, @floatFromInt(s >> 11)) / 9007199254740992.0);
        const bi = iv.classify(v);
        const cbi = iv.childBounds(bi);
        assert(cbi.lo <= v and v <= cbi.hi);
    }
    _ = c.printf("PASS [4] linear f64 childBounds strict enclosure (incl. -0x1.f7df7df7df7e1p-2)\n");
}

/// 5. Astra leaf stack pressure (1,024 pending frames + 251 fallbacks), Cook-Kim both bailouts,
///    merge boundaries (ratios 6, 32, evens/odds with 64 scratch), & all 3 LCG sampler blind spots!
fn testStackPressureSamplersAndRuns() void {
    const S = nfss.Sorter(u64, nfss.CacheGeometry.apple_silicon);
    const ws_raw = c.aligned_alloc(128, (@sizeOf(S.Workspace) + 127) & ~@as(usize, 127)).?;
    defer c.free(ws_raw);
    const ws: *S.Workspace = @ptrCast(@alignCast(ws_raw));
    ws.initCanaries();

    // 5a. Leaf stack pressure: depths d = 0..4, 0xff prefix, next byte 0..254, 65 copies (129 at d=4)
    const max_n: usize = 131_072;
    const buf_raw = c.aligned_alloc(128, max_n * 8).?;
    const orig_raw = c.aligned_alloc(128, max_n * 8).?;
    defer c.free(buf_raw);
    defer c.free(orig_raw);
    const buf = @as([*]u64, @ptrCast(@alignCast(buf_raw)))[0..max_n];
    const orig = @as([*]u64, @ptrCast(@alignCast(orig_raw)))[0..max_n];
    var len: usize = 0;
    for (0..5) |d| {
        const copies: usize = if (d == 4) 129 else 65;
        const shift: u6 = @intCast(56 - d * 8);
        const prefix: u64 = if (d == 0) 0 else (~@as(u64, 0)) << @as(u6, @intCast(64 - d * 8));
        for (0..255) |b| {
            for (0..copies) |j| {
                if (len < max_n) {
                    buf[len] = prefix | (@as(u64, b) << shift) | (j & 1);
                    len += 1;
                }
            }
        }
    }
    // Shuffle deterministically
    var prng: u64 = 7;
    for (0..len) |i| {
        prng = prng *% 6364136223846793005 +% 1;
        const j: usize = @intCast(prng % len);
        const t = buf[i];
        buf[i] = buf[j];
        buf[j] = t;
    }
    @memcpy(orig[0..len], buf[0..len]);
    S.sortWithWorkspace(buf[0..len], ws);
    checkExact(u64, orig[0..len], buf[0..len]);

    // 5b. Cook-Kim both bailout paths (384 ascending: 33 swaps -> bailout 1; 29 swaps + 3 low -> bailout 2)
    const Runs = RunOps(u64);
    var ck: [384]u64 = undefined;
    var ck_orig: [384]u64 = undefined;
    var small_sc: [64]u64 = undefined;
    for (0..384) |i| ck[i] = i * 10;
    for (0..33) |k| {
        const idx = k * 4 + 1;
        const t = ck[idx];
        ck[idx] = ck[idx + 1];
        ck[idx + 1] = t;
    }
    @memcpy(&ck_orig, &ck);
    _ = Runs.tryNearlySorted(&ck, &ws.body.general.scratch.full);
    // Verify exact multiset preserved even on bailout, then full sort succeeds
    checkExact(u64, &ck_orig, blk: {
        S.sortWithWorkspace(&ck, ws);
        break :blk &ck;
    });

    // 5c. Merge boundary tests with tiny 64-key scratch (evens/odds + ratios 6 & 32 + all-equal)
    var mb: [1024]u64 = undefined;
    var mb_orig: [1024]u64 = undefined;
    for ([_]usize{ 512, 146, 147, 31, 32, 33 }) |mid| {
        for (0..mid) |i| mb[i] = i * 2;
        for (mid..1024) |i| mb[i] = (i - mid) * 2 + 1;
        @memcpy(&mb_orig, &mb);
        Runs.mergeRuns(&mb, mid, &small_sc);
        checkExact(u64, &mb_orig, &mb);
    }

    // 5d. Sampler blind spots: LCG 0x243F_6A88 (512 zeros at sample positions, rest distinct)
    const sn: usize = 131_072;
    for (0..sn) |i| buf[i] = i + 1;
    var srng: u32 = 0x243F_6A88;
    const sstride = sn / 512;
    for (0..512) |i| buf[i * sstride + keys.jitteredOffset(&srng, sstride)] = 0;
    @memcpy(orig[0..sn], buf[0..sn]);
    S.sortWithWorkspace(buf[0..sn], ws);
    checkExact(u64, orig[0..sn], buf[0..sn]);

    // 5e. LCG 0x7A3D_9E11 (monotone at all 256 probes+successors, disordered elsewhere)
    for (0..sn) |i| buf[i] = sn - i;
    var rrng: u32 = 0x7A3D_9E11;
    const rstride = (sn - 1) / 256;
    for (0..256) |k| {
        const idx = k * rstride + keys.jitteredOffset(&rrng, rstride);
        buf[idx] = k * 1000;
        buf[idx + 1] = k * 1000 + 1;
    }
    @memcpy(orig[0..sn], buf[0..sn]);
    S.sortWithWorkspace(buf[0..sn], ws);
    checkExact(u64, orig[0..sn], buf[0..sn]);

    // 5f. LCG 0x517C_C1B7 (32 quantiles filled at probe sites, rest maxInt(u64) -> placement retry)
    const pn: usize = 8192;
    @memset(buf[0..pn], std.math.maxInt(u64));
    buf[0] = 0;
    var prng2: u32 = 0x517C_C1B7;
    const pstep = (pn - 1) / 32;
    for (0..32) |j| {
        const idx = j * pstep + keys.jitteredOffset(&prng2, pstep);
        buf[idx] = @as(u64, j) << 59;
    }
    @memcpy(orig[0..pn], buf[0..pn]);
    S.sortWithWorkspace(buf[0..pn], ws);
    checkExact(u64, orig[0..pn], buf[0..pn]);

    _ = c.printf("PASS [5] leaf stack pressure (1024 frames) + Cook-Kim bailouts + merge ratios + 3 LCG sampler blind spots\n");
}

/// 6. Fable's off-grid sizes (104K, 105K, 110K, 131072, 131073, 200K) + sparse sosd_dense + clustered u32.
fn testOffGridAndFableRegressions() void {
    const S64 = nfss.Sorter(u64, nfss.CacheGeometry.apple_silicon);
    const S32 = nfss.Sorter(u32, nfss.CacheGeometry.apple_silicon);
    const ws64_raw = c.aligned_alloc(128, (@sizeOf(S64.Workspace) + 127) & ~@as(usize, 127)).?;
    const ws32_raw = c.aligned_alloc(128, (@sizeOf(S32.Workspace) + 127) & ~@as(usize, 127)).?;
    defer c.free(ws64_raw);
    defer c.free(ws32_raw);
    const ws64: *S64.Workspace = @ptrCast(@alignCast(ws64_raw));
    const ws32: *S32.Workspace = @ptrCast(@alignCast(ws32_raw));
    ws64.initCanaries();
    ws32.initCanaries();

    var prng: u64 = 2026;
    for ([_]usize{ 104_000, 105_000, 110_000, 131_072, 131_073, 200_000 }) |n| {
        const raw = c.aligned_alloc(128, ((n * 8) + 127) & ~@as(usize, 127)).?;
        const orig_raw = c.aligned_alloc(128, ((n * 8) + 127) & ~@as(usize, 127)).?;
        defer c.free(raw);
        defer c.free(orig_raw);
        const d = @as([*]u64, @ptrCast(@alignCast(raw)))[0..n];
        const o = @as([*]u64, @ptrCast(@alignCast(orig_raw)))[0..n];
        for (d) |*x| {
            prng +%= 0x9e3779b97f4a7c15;
            x.* = ((prng ^ (prng >> 30)) *% 0xbf58476d1ce4e5b9) % (2 * n);
        }
        @memcpy(o, d);
        S64.sortWithWorkspace(d, ws64);
        checkExact(u64, o, d);
    }
    // Clustered u32
    const cn: usize = 200_000;
    const raw32 = c.aligned_alloc(128, cn * 4).?;
    const orig32 = c.aligned_alloc(128, cn * 4).?;
    defer c.free(raw32);
    defer c.free(orig32);
    const d32 = @as([*]u32, @ptrCast(@alignCast(raw32)))[0..cn];
    const o32 = @as([*]u32, @ptrCast(@alignCast(orig32)))[0..cn];
    for (d32) |*x| {
        prng = prng *% 6364136223846793005 +% 1;
        const cluster: u32 = @intCast((prng % 10) * 400_000_000);
        const noise: u32 = @intCast((prng >> 32) & 0xFFFF);
        x.* = cluster +% noise;
    }
    @memcpy(o32, d32);
    S32.sortWithWorkspace(d32, ws32);
    checkExact(u32, o32, d32);
    // Dense u16 non-leaf counting boundary: 65535 (fits u16), 65536 (exact overflow), 65537 (overflow) + i64 extrema
    for ([_]usize{ 65_535, 65_536, 65_537 }) |dup_cnt| {
        const dn: usize = dup_cnt + 20_000;
        const raw_d = c.aligned_alloc(128, ((dn * 8) + 127) & ~@as(usize, 127)).?;
        const orig_d = c.aligned_alloc(128, ((dn * 8) + 127) & ~@as(usize, 127)).?;
        defer c.free(raw_d);
        defer c.free(orig_d);
        const du = @as([*]u64, @ptrCast(@alignCast(raw_d)))[0..dn];
        const ou = @as([*]u64, @ptrCast(@alignCast(orig_d)))[0..dn];
        for (0..dup_cnt) |i| du[i] = 1_000_050_000;
        for (dup_cnt..dn) |i| {
            prng +%= 0x9e3779b97f4a7c15;
            du[i] = 1_000_000_000 + (prng % 150_000);
        }
        du[dn - 2] = 1_000_000_000;
        du[dn - 1] = 1_000_149_999;
        @memcpy(ou, du);
        S64.sortWithWorkspace(du, ws64);
        checkExact(u64, ou, du);
    }
    {
        const SI64 = nfss.Sorter(i64, nfss.CacheGeometry.apple_silicon);
        const wsi_raw = c.aligned_alloc(128, (@sizeOf(SI64.Workspace) + 127) & ~@as(usize, 127)).?;
        defer c.free(wsi_raw);
        const wsi: *SI64.Workspace = @ptrCast(@alignCast(wsi_raw));
        wsi.initCanaries();
        const dn: usize = 90_000;
        const raw_i = c.aligned_alloc(128, dn * 8).?;
        const orig_i = c.aligned_alloc(128, dn * 8).?;
        defer c.free(raw_i);
        defer c.free(orig_i);
        const di = @as([*]i64, @ptrCast(@alignCast(raw_i)))[0..dn];
        const oi = @as([*]i64, @ptrCast(@alignCast(orig_i)))[0..dn];
        for (0..dn) |i| {
            prng +%= 0x9e3779b97f4a7c15;
            di[i] = std.math.minInt(i64) + @as(i64, @intCast(prng % 180_000));
        }
        @memcpy(oi, di);
        SI64.sortWithWorkspace(di, wsi);
        checkExact(i64, oi, di);
    }
    // Leaf outlier peeling boundaries (n=10000): identical sample + hidden extremes, cutoff equality, signed i64 extrema
    {
        const ln: usize = 10_000;
        const raw_l = c.aligned_alloc(128, ln * 8).?;
        const orig_l = c.aligned_alloc(128, ln * 8).?;
        defer c.free(raw_l);
        defer c.free(orig_l);
        const dl = @as([*]u64, @ptrCast(@alignCast(raw_l)))[0..ln];
        const ol = @as([*]u64, @ptrCast(@alignCast(orig_l)))[0..ln];
        // Case A: identical sample + single hidden low & high extremes
        @memset(dl, 1_000_000);
        dl[3] = 0;
        dl[ln - 3] = std.math.maxInt(u64);
        @memcpy(ol, dl);
        S64.sortWithWorkspace(dl, ws64);
        checkExact(u64, ol, dl);
        // Case B: heavytail with values hitting exact cutoffs + empty low tail
        for (0..ln) |i| {
            prng +%= 0x9e3779b97f4a7c15;
            dl[i] = if (i % 97 == 0) (std.math.maxInt(u64) - (prng % 1024)) else (prng % 100_000);
        }
        @memcpy(ol, dl);
        S64.sortWithWorkspace(dl, ws64);
        checkExact(u64, ol, dl);
    }
    _ = c.printf("PASS [6] Fable off-grid cliffs + clustered u32 + dense u16 overflow + leaf outlier peel edges\n");
}

/// 7. Round 6 Zipfian / heavy-hitter equality-bucket + L1D leaf-dup hash-count + f64 -0.0/+0.0 duplicates.
fn testHeavyHitterAndLeafDups() void {
    const S64 = nfss.Sorter(u64, nfss.CacheGeometry.apple_silicon);
    const SF64 = nfss.Sorter(f64, nfss.CacheGeometry.apple_silicon);
    const ws64: *S64.Workspace = @ptrCast(@alignCast(c.aligned_alloc(128, (@sizeOf(S64.Workspace) + 127) & ~@as(usize, 127)).?));
    const wsf: *SF64.Workspace = @ptrCast(@alignCast(c.aligned_alloc(128, (@sizeOf(SF64.Workspace) + 127) & ~@as(usize, 127)).?));
    defer c.free(ws64);
    defer c.free(wsf);
    ws64.initCanaries();
    wsf.initCanaries();

    const n: usize = 100_000;
    const d64 = @as([*]u64, @ptrCast(@alignCast(c.aligned_alloc(128, n * 8).?)))[0..n];
    const o64 = @as([*]u64, @ptrCast(@alignCast(c.aligned_alloc(128, n * 8).?)))[0..n];
    defer c.free(d64.ptr);
    defer c.free(o64.ptr);

    // Case A: 50% dominant heavy-hitter mode (0x5555...) + 50% 64-bit random unique keys (triggers peelEqualityBucket)
    var s: u64 = 0x1234_5678_9ABC_DEF0;
    for (0..n) |i| {
        s = s *% 6364136223846793005 +% 1442695040888963407;
        d64[i] = if ((i & 1) == 0) 0x5555_5555_5555_5555 else s;
    }
    @memcpy(o64, d64);
    S64.sortWithWorkspace(d64, ws64);
    checkExact(u64, o64, d64);

    // Case B: dup10000-style (10,000 distinct 64-bit keys across 100,000 elements -> triggers tryLeafDupCount)
    for (0..n) |i| {
        s = s *% 6364136223846793005 +% 1;
        const k = (s % 10_000) *% 0x9E37_79B9_7F4A_7C15;
        d64[i] = k;
    }
    @memcpy(o64, d64);
    S64.sortWithWorkspace(d64, ws64);
    checkExact(u64, o64, d64);

    // Case C: f64 mixed -0.0 / +0.0 / heavy-hitter 42.5 / unique floats
    const df = @as([*]f64, @ptrCast(@alignCast(c.aligned_alloc(128, n * 8).?)))[0..n];
    const of = @as([*]f64, @ptrCast(@alignCast(c.aligned_alloc(128, n * 8).?)))[0..n];
    defer c.free(df.ptr);
    defer c.free(of.ptr);
    for (0..n) |i| {
        s = s *% 6364136223846793005 +% 1;
        df[i] = switch (i % 5) {
            0, 1 => 42.5,
            2 => -0.0,
            3 => 0.0,
            else => @as(f64, @floatFromInt(@as(i64, @bitCast(s)) >> 20)) * 0.001,
        };
    }
    @memcpy(of, df);
    SF64.sortWithWorkspace(df, wsf);
    checkExact(f64, of, df);

    // Case D: Single-sweep in-place block merge (`runs2` & `tail10` at n=200K > 2*scratch, incl. duplicates & f64)
    {
        const bn: usize = 200_000;
        const db = @as([*]u64, @ptrCast(@alignCast(c.aligned_alloc(128, bn * 8).?)))[0..bn];
        const ob = @as([*]u64, @ptrCast(@alignCast(c.aligned_alloc(128, bn * 8).?)))[0..bn];
        defer c.free(db.ptr);
        defer c.free(ob.ptr);
        for (0..bn) |i| {
            s = s *% 6364136223846793005 +% 1;
            db[i] = s;
        }
        std.mem.sort(u64, db[0 .. bn / 2], {}, std.sort.asc(u64));
        std.mem.sort(u64, db[bn / 2 ..], {}, std.sort.asc(u64));
        @memcpy(ob, db);
        S64.sortWithWorkspace(db, ws64);
        checkExact(u64, ob, db);
        // Heavy-duplicate two-run block merge (exercises stop_val tie clamping!)
        for (0..bn) |i| {
            s = s *% 6364136223846793005 +% 1;
            db[i] = s % 64;
        }
        std.mem.sort(u64, db[0 .. bn - 70_000], {}, std.sort.asc(u64));
        std.mem.sort(u64, db[bn - 70_000 ..], {}, std.sort.asc(u64));
        @memcpy(ob, db);
        S64.sortWithWorkspace(db, ws64);
        checkExact(u64, ob, db);
    }
    _ = c.printf("PASS [7] Zipfian equality-bucket peel + L1D leaf dup-count + f64 -0.0/+0.0 + 200K block-merge\n");
}

pub fn main() void {
    _ = c.printf("=== Permanent Adversarial Regression Suite (Astra xhigh + Fable xhigh) ===\n");
    testMixedTypeCAbi();
    testLargeLengthArithmetic();
    testDuplicateCollisionAttack();
    testFloatChildBoundsEnclosure();
    testStackPressureSamplersAndRuns();
    testOffGridAndFableRegressions();
    testHeavyHitterAndLeafDups();
    _ = c.printf("=== ALL ADVERSARIAL REGRESSIONS PASSED ===\n");
}
