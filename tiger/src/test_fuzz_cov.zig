const std = @import("std");
const nfss = @import("nfss_tiger.zig");
const KeyOps = @import("keys.zig").KeyOps;

const S64 = nfss.Sorter(u64, nfss.CacheGeometry.apple_silicon);
const SI64 = nfss.Sorter(i64, nfss.CacheGeometry.apple_silicon);
const S32 = nfss.Sorter(u32, nfss.CacheGeometry.apple_silicon);
const SF64 = nfss.Sorter(f64, nfss.CacheGeometry.apple_silicon);

const FuzzState = struct {
    ws64: S64.Workspace align(128) = .{},
    wsi64: SI64.Workspace align(128) = .{},
    ws32: S32.Workspace align(128) = .{},
    wsf64: SF64.Workspace align(128) = .{},
    before_bytes: [65536]u8 align(128) = undefined,
    work_bytes: [65536 + 256]u8 align(128) = undefined,
    bits_a: [16384]u64 align(64) = undefined,
    bits_b: [16384]u64 align(64) = undefined,
};

fn checkExact(comptime T: type, before: []const T, after: []const T, ba_all: *[16384]u64, bb_all: *[16384]u64) !void {
    @disableInstrumentation();
    const U = KeyOps(T).Unsigned;
    const n = before.len;
    try std.testing.expectEqual(n, after.len);
    const ba = ba_all[0..n];
    const bb = bb_all[0..n];
    for (before, 0..) |x, i| ba[i] = @as(U, @bitCast(x));
    for (after, 0..) |x, i| bb[i] = @as(U, @bitCast(x));
    std.mem.sort(u64, ba, {}, std.sort.asc(u64));
    std.mem.sort(u64, bb, {}, std.sort.asc(u64));
    try std.testing.expectEqualSlices(u64, ba, bb);

    if (n < 2) return;
    if (comptime @typeInfo(T) == .float) {
        var saw_nan = false;
        var prev: ?T = null;
        for (after) |x| {
            if (std.math.isNan(x)) {
                saw_nan = true;
            } else {
                try std.testing.expect(!saw_nan);
                if (prev) |p| try std.testing.expect(!(x < p));
                prev = x;
            }
        }
    } else {
        for (1..n) |i| try std.testing.expect(!(after[i] < after[i - 1]));
    }
}

fn runTyped(
    comptime T: type,
    comptime S: type,
    ws: *S.Workspace,
    state: *FuzzState,
    smith: *std.testing.Smith,
) !void {
    @disableInstrumentation();
    const U = KeyOps(T).Unsigned;
    const guard_pad: usize = 16;
    const guard_bits: U = if (comptime @sizeOf(U) == 8) 0x7FF0_DEAD_BEEF_CAFE else 0xA5A5_5A5A;
    const guard_val: T = @bitCast(guard_bits);

    const max_elems: usize = @min(@as(usize, 8192), state.before_bytes.len / @sizeOf(T));
    const misalign: usize = smith.valueRangeAtMost(u8, 1, 15);
    const raw_n_bytes = smith.slice(state.before_bytes[0 .. max_elems * @sizeOf(T)]);
    const n: usize = raw_n_bytes / @sizeOf(T);

    const before_all: [*]T = @ptrCast(@alignCast(&state.before_bytes));
    const work_all: [*]T = @ptrCast(@alignCast(&state.work_bytes));
    const before = before_all[0..n];
    const pre = work_all[0..misalign];
    const work = work_all[misalign .. misalign + n];
    const post = work_all[misalign + n .. misalign + n + guard_pad];

    // Optional structured mutations (splat duplicates, sorted runs, -0.0/+0.0/NaN injection)
    // driven by coverage feedback so Smith reaches deep duplicate/run/float/scatter edges.
    const mode = smith.value(enum(u2) { raw_bytes, inject_dups, inject_runs, inject_specials });
    if (n > 0) switch (mode) {
        .raw_bytes => {},
        .inject_dups => {
            const hot = before[0];
            for (before, 0..) |*x, i| {
                if ((i & 3) == 0) x.* = hot;
            }
        },
        .inject_runs => {
            const asc = smith.value(bool);
            const cut: usize = smith.valueRangeAtMost(u16, 0, @intCast(n));
            for (0..cut) |i| {
                const v = if (asc) i else (cut - i);
                before[i] = if (comptime @typeInfo(T) == .float) @floatFromInt(v) else @intCast(v);
            }
        },
        .inject_specials => {
            for (before, 0..) |*x, i| {
                if ((i % 7) == 0) {
                    if (comptime @typeInfo(T) == .float) {
                        x.* = switch ((i / 7) & 3) {
                            0 => -0.0,
                            1 => 0.0,
                            2 => -std.math.inf(T),
                            else => std.math.nan(T),
                        };
                    } else {
                        x.* = if (((i / 7) & 1) == 0) std.math.minInt(T) else std.math.maxInt(T);
                    }
                }
            }
        },
    };

    @memset(pre, guard_val);
    @memset(post, guard_val);
    @memcpy(work, before);

    S.sortWithWorkspace(work, ws);

    for (pre) |g| try std.testing.expectEqual(guard_bits, @as(U, @bitCast(g)));
    for (post) |g| try std.testing.expectEqual(guard_bits, @as(U, @bitCast(g)));
    try checkExact(T, before, work, &state.bits_a, &state.bits_b);
}

fn fuzzOne(state: *FuzzState, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    switch (smith.value(enum(u2) { t_u64, t_i64, t_u32, t_f64 })) {
        .t_u64 => try runTyped(u64, S64, &state.ws64, state, smith),
        .t_i64 => try runTyped(i64, SI64, &state.wsi64, state, smith),
        .t_u32 => try runTyped(u32, S32, &state.ws32, state, smith),
        .t_f64 => try runTyped(f64, SF64, &state.wsf64, state, smith),
    }
}

test "coverage-guided fuzz all types with misaligned sentinels and exact bit oracle" {
    const state = try std.testing.allocator.create(FuzzState);
    defer std.testing.allocator.destroy(state);
    state.ws64.initCanaries();
    state.wsi64.initCanaries();
    state.ws32.initCanaries();
    state.wsf64.initCanaries();
    try std.testing.fuzz(state, fuzzOne, .{});
}
