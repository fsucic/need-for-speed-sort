const std = @import("std");
const builtin = @import("builtin");
const c = @cImport({
    @cInclude("time.h");
    if (builtin.os.tag == .macos) @cInclude("pthread/qos.h");
    @cInclude("stdlib.h");
    @cInclude("string.h");
    @cInclude("stdio.h");
});

fn nowNs() u64 {
    var ts: c.struct_timespec = undefined;
    const clk = if (builtin.os.tag == .macos) c.CLOCK_UPTIME_RAW else c.CLOCK_MONOTONIC;
    _ = c.clock_gettime(clk, &ts);
    return @as(u64, @intCast(ts.tv_sec)) * 1_000_000_000 + @as(u64, @intCast(ts.tv_nsec));
}

fn fillRandom(buf: []u64, seed: u64) void {
    var s: u64 = seed;
    for (buf) |*x| {
        s +%= 0x9e3779b97f4a7c15;
        var z = s;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        x.* = z ^ (z >> 31);
    }
}

fn benchStreamCopy(n: usize, reps: usize, label: [*:0]const u8) void {
    const a_ptr: [*]u64 = @ptrCast(@alignCast(c.aligned_alloc(128, n * @sizeOf(u64)).?));
    const b_ptr: [*]u64 = @ptrCast(@alignCast(c.aligned_alloc(128, n * @sizeOf(u64)).?));
    defer c.free(a_ptr);
    defer c.free(b_ptr);
    const a = a_ptr[0..n];
    const b = b_ptr[0..n];
    fillRandom(a, 42);
    @memcpy(b, a);

    var best_ns: u64 = std.math.maxInt(u64);
    for (0..reps) |_| {
        const t0 = nowNs();
        @memcpy(b, a);
        std.mem.doNotOptimizeAway(b[0]);
        const dt = nowNs() - t0;
        if (dt < best_ns) best_ns = dt;
    }
    const bytes: f64 = @as(f64, @floatFromInt(n * @sizeOf(u64) * 2));
    const gbps = bytes / @as(f64, @floatFromInt(best_ns));
    const ns_per_key = @as(f64, @floatFromInt(best_ns)) / @as(f64, @floatFromInt(n));
    _ = c.printf("STREAM_COPY %-14s n=%10zu  %.3f ns/key  %.1f GB/s (R+W)\n", label, n, ns_per_key, gbps);
}

fn benchReadSum(n: usize, reps: usize, label: [*:0]const u8) void {
    const a_ptr: [*]u64 = @ptrCast(@alignCast(c.aligned_alloc(128, n * @sizeOf(u64)).?));
    defer c.free(a_ptr);
    const a = a_ptr[0..n];
    fillRandom(a, 73);

    var best_ns: u64 = std.math.maxInt(u64);
    for (0..reps) |_| {
        const t0 = nowNs();
        var s0: u64 = 0;
        var s1: u64 = 0;
        var s2: u64 = 0;
        var s3: u64 = 0;
        var i: usize = 0;
        while (i + 4 <= n) : (i += 4) {
            s0 +%= a[i];
            s1 +%= a[i + 1];
            s2 +%= a[i + 2];
            s3 +%= a[i + 3];
        }
        std.mem.doNotOptimizeAway(s0 +% s1 +% s2 +% s3);
        const dt = nowNs() - t0;
        if (dt < best_ns) best_ns = dt;
    }
    const bytes: f64 = @as(f64, @floatFromInt(n * @sizeOf(u64)));
    const gbps = bytes / @as(f64, @floatFromInt(best_ns));
    const ns_per_key = @as(f64, @floatFromInt(best_ns)) / @as(f64, @floatFromInt(n));
    _ = c.printf("STREAM_READ %-14s n=%10zu  %.3f ns/key  %.1f GB/s (R)\n", label, n, ns_per_key, gbps);
}

fn alignedAlloc(comptime T: type, count: usize) [*]T {
    const raw_bytes = count * @sizeOf(T);
    const bytes = (raw_bytes + 127) & ~@as(usize, 127);
    return @ptrCast(@alignCast(c.aligned_alloc(128, @max(bytes, 128)).?));
}

fn benchBlockPermute(comptime block_keys: usize, n_keys: usize) void {
    const num_blocks = n_keys / block_keys;
    const n = num_blocks * block_keys;
    const buf_ptr = alignedAlloc(u64, n);
    const perm_ptr = alignedAlloc(u32, num_blocks);
    defer c.free(buf_ptr);
    defer c.free(perm_ptr);
    const buf = buf_ptr[0..n];
    const perm = perm_ptr[0..num_blocks];

    // Create a single random cyclic permutation (worst-case random access).
    for (0..num_blocks) |i| perm[i] = @intCast(i);
    var s: u64 = 1234567;
    var i: usize = num_blocks - 1;
    while (i > 0) : (i -= 1) {
        s = s *% 6364136223846793005 +% 1442695040888963407;
        const j: usize = @intCast((s >> 33) % (i + 1));
        const t = perm[i];
        perm[i] = perm[j];
        perm[j] = t;
    }

    var tmp: [block_keys]u64 align(128) = undefined;

    // 1. 3-way swap_fragment (Filip's current approach)
    fillRandom(buf, 1);
    const t0 = nowNs();
    for (0..num_blocks) |b| {
        const dst = perm[b];
        const a_off = b * block_keys;
        const b_off = @as(usize, dst) * block_keys;
        @memcpy(&tmp, buf[a_off .. a_off + block_keys]);
        @memcpy(buf[a_off .. a_off + block_keys], buf[b_off .. b_off + block_keys]);
        @memcpy(buf[b_off .. b_off + block_keys], &tmp);
    }
    const dt_swap = nowNs() - t0;
    std.mem.doNotOptimizeAway(buf[0]);

    // 2. Single-buffer cycle-leader block move (IPS4o / Logistics cross-docking)
    fillRandom(buf, 1);
    const visited_ptr = alignedAlloc(u8, num_blocks);
    defer c.free(visited_ptr);
    @memset(visited_ptr[0..num_blocks], 0);
    const t1 = nowNs();
    for (0..num_blocks) |start| {
        if (visited_ptr[start] != 0) continue;
        visited_ptr[start] = 1;
        var cur = start;
        var next = @as(usize, perm[cur]);
        if (next == start) continue;
        @memcpy(&tmp, buf[start * block_keys .. start * block_keys + block_keys]);
        while (next != start) {
            visited_ptr[next] = 1;
            @memcpy(buf[cur * block_keys .. cur * block_keys + block_keys], buf[next * block_keys .. next * block_keys + block_keys]);
            cur = next;
            next = @as(usize, perm[cur]);
        }
        @memcpy(buf[cur * block_keys .. cur * block_keys + block_keys], &tmp);
    }
    const dt_cycle = nowNs() - t1;
    std.mem.doNotOptimizeAway(buf[0]);

    const swap_ns = @as(f64, @floatFromInt(dt_swap)) / @as(f64, @floatFromInt(n));
    const cycle_ns = @as(f64, @floatFromInt(dt_cycle)) / @as(f64, @floatFromInt(n));
    _ = c.printf(
        "PERMUTE block=%3zu keys (%4zuB): 3-way=%.3f ns/key  cycle=%.3f ns/key  speedup=%.2fx\n",
        block_keys,
        block_keys * 8,
        swap_ns,
        cycle_ns,
        swap_ns / cycle_ns,
    );
}

fn benchScatter(comptime buckets: usize, comptime frag_keys: usize, comptime unroll: usize, comptime prefetch: bool, n: usize) void {
    const src_ptr: [*]u64 = @ptrCast(@alignCast(c.aligned_alloc(128, n * @sizeOf(u64)).?));
    const dst_ptr: [*]u64 = @ptrCast(@alignCast(c.aligned_alloc(128, n * @sizeOf(u64)).?));
    const staging_ptr: [*]u64 = @ptrCast(@alignCast(c.aligned_alloc(128, buckets * frag_keys * @sizeOf(u64)).?));
    defer c.free(src_ptr);
    defer c.free(dst_ptr);
    defer c.free(staging_ptr);

    const src = src_ptr[0..n];
    const dst = dst_ptr[0..n];
    const staging = staging_ptr[0 .. buckets * frag_keys];
    fillRandom(src, 99);

    var counts: [buckets]u32 align(128) = @splat(0);
    var write_pos: usize = 0;

    const shift: u6 = @intCast(@as(usize, 64) - @as(usize, std.math.log2_int(usize, buckets)));
    const t0 = nowNs();
    var i: usize = 0;
    if (unroll == 1) {
        while (i < n) : (i += 1) {
            const x = src[i];
            const b: usize = @intCast(x >> shift);
            const k = counts[b];
            staging[b * frag_keys + k] = x;
            const next_k = k + 1;
            if (next_k == frag_keys) {
                @memcpy(dst[write_pos .. write_pos + frag_keys], staging[b * frag_keys .. b * frag_keys + frag_keys]);
                write_pos += frag_keys;
                counts[b] = 0;
            } else {
                counts[b] = next_k;
            }
        }
    } else {
        while (i + 4 <= n) : (i += 4) {
            const x0 = src[i];
            const x1 = src[i + 1];
            const x2 = src[i + 2];
            const x3 = src[i + 3];
            const b0: usize = @intCast(x0 >> shift);
            const b1: usize = @intCast(x1 >> shift);
            const b2: usize = @intCast(x2 >> shift);
            const b3: usize = @intCast(x3 >> shift);
            if (prefetch) {
                @prefetch(&staging[b0 * frag_keys], .{ .rw = .write, .locality = 3, .cache = .data });
                @prefetch(&staging[b1 * frag_keys], .{ .rw = .write, .locality = 3, .cache = .data });
                @prefetch(&staging[b2 * frag_keys], .{ .rw = .write, .locality = 3, .cache = .data });
                @prefetch(&staging[b3 * frag_keys], .{ .rw = .write, .locality = 3, .cache = .data });
            }
            inline for (.{ .{ x0, b0 }, .{ x1, b1 }, .{ x2, b2 }, .{ x3, b3 } }) |pair| {
                const x = pair[0];
                const b = pair[1];
                const k = counts[b];
                staging[b * frag_keys + k] = x;
                const next_k = k + 1;
                if (next_k == frag_keys) {
                    @memcpy(dst[write_pos .. write_pos + frag_keys], staging[b * frag_keys .. b * frag_keys + frag_keys]);
                    write_pos += frag_keys;
                    counts[b] = 0;
                } else {
                    counts[b] = next_k;
                }
            }
        }
    }
    const dt = nowNs() - t0;
    std.mem.doNotOptimizeAway(write_pos);
    std.mem.doNotOptimizeAway(dst[0]);
    const ns_per_key = @as(f64, @floatFromInt(dt)) / @as(f64, @floatFromInt(n));
    _ = c.printf(
        "SCATTER B=%4zu F=%3zu (%4zuB) unroll=%zu pf=%d: %.3f ns/key\n",
        buckets,
        frag_keys,
        frag_keys * 8,
        unroll,
        @as(c_int, if (prefetch) 1 else 0),
        ns_per_key,
    );
}

pub fn main() void {
    if (comptime builtin.os.tag == .macos) {
        _ = c.pthread_set_qos_class_self_np(c.QOS_CLASS_USER_INTERACTIVE, 0);
    }
    _ = c.printf("=== Single-Core Hardware Roofline ===\n");
    benchReadSum(8 * 1024, 200, "L1D (64KiB)");
    benchReadSum(512 * 1024, 50, "L2 (4MiB)");
    benchReadSum(100_000_000, 3, "DRAM (800MB)");
    benchStreamCopy(4 * 1024, 200, "L1D (64KiB)");
    benchStreamCopy(256 * 1024, 50, "L2 (4MiB)");
    benchStreamCopy(100_000_000, 3, "DRAM (1.6GB)");
    _ = c.printf("\n=== Defragmentation Traffic: 3-Way Swap vs Cycle-Leader (100M u64) ===\n");
    benchBlockPermute(64, 100_000_000);
    benchBlockPermute(128, 100_000_000);
    benchBlockPermute(256, 100_000_000);
    _ = c.printf("\n=== Fragment Scatter Kernel Matrix (100M u64) ===\n");
    benchScatter(256, 128, 1, false, 100_000_000);
    benchScatter(256, 128, 4, false, 100_000_000);
    benchScatter(256, 128, 4, true, 100_000_000);
    benchScatter(1024, 128, 1, false, 100_000_000);
    benchScatter(1024, 128, 4, false, 100_000_000);
    benchScatter(2048, 64, 1, false, 100_000_000);
    benchScatter(2048, 64, 4, false, 100_000_000);
    benchScatter(2048, 128, 4, false, 100_000_000);
    benchScatter(4096, 128, 4, false, 100_000_000);
}
