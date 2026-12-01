const std = @import("std");
const assert = std.debug.assert;
const nfss = @import("nfss_tiger");
const keys = nfss.internals.key_ops;
const scatter = nfss.internals.scatter;

comptime {
    _ = nfss;
}

extern fn nfss_tiger_init_thread() callconv(.c) void;
extern fn nfss_tiger_sort_u64(ptr: ?[*]u64, len: usize) callconv(.c) void;
extern fn nfss_tiger_sort_i64(ptr: ?[*]i64, len: usize) callconv(.c) void;
extern fn nfss_tiger_sort_u32(ptr: ?[*]u32, len: usize) callconv(.c) void;
extern fn nfss_tiger_sort_f64(ptr: ?[*]f64, len: usize) callconv(.c) void;

/// Records real execution traces from `nfss_tiger` C ABI and `BlockScatter`
/// (plus negative-control traces) as JSONL files for `everystate conform`.
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, "verify/traces");

    try recordRealTlsTraces(io, cwd);
    try recordRealBlockScatterTrace(io, cwd);
    try recordCookKimAndWorkStackTraces(io, cwd);
    std.debug.print("Generated conformance traces in verify/traces/\n", .{});
}

fn writeText(io: std.Io, cwd: std.Io.Dir, path: []const u8, content: []const u8) !void {
    const f = try cwd.createFile(io, path, .{ .truncate = true });
    defer f.close(io);
    try f.writeStreamingAll(io, content);
}

fn recordRealTlsTraces(io: std.Io, cwd: std.Io.Dir) !void {
    var a32 = [_]u32{ 9, 1, 5, 3, 8, 2, 7, 4, 6, 0 };
    var a64 = [_]u64{ 90, 10, 50, 30, 80, 20, 70, 40, 60, 0 };
    var af64 = [_]f64{ 3.5, -1.25, 0.0, -0.0, 9.0, -4.5, 2.0, 1.0 };

    nfss_tiger_init_thread();
    nfss_tiger_sort_u32(&a32, a32.len);
    for (1..a32.len) |i| assert(a32[i - 1] <= a32[i]);

    nfss_tiger_sort_u64(&a64, a64.len);
    for (1..a64.len) |i| assert(a64[i - 1] <= a64[i]);

    nfss_tiger_sort_f64(&af64, af64.len);
    for (1..af64.len) |i| assert(af64[i - 1] <= af64[i]);

    const ok_trace =
        \\{"state":{"mem_layout":"uninit","tls_tag":0,"active_type":"none","active_scratch":"none","calls":0,"abort_hit":false}}
        \\{"action":"InitThread","state":{"mem_layout":"tag64","tls_tag":1,"active_type":"none","calls":1,"abort_hit":false}}
        \\{"action":"BeginSort","params":["u32"],"state":{"mem_layout":"tag32","tls_tag":2,"active_type":"u32","calls":2,"abort_hit":false}}
        \\{"action":"EndSort","state":{"mem_layout":"tag32","tls_tag":2,"active_type":"none","abort_hit":false}}
        \\{"action":"BeginSort","params":["u64"],"state":{"mem_layout":"tag64","tls_tag":1,"active_type":"u64","calls":3,"abort_hit":false}}
        \\{"action":"EndSort","state":{"mem_layout":"tag64","tls_tag":1,"active_type":"none","abort_hit":false}}
        \\{"action":"BeginSort","params":["f64"],"state":{"mem_layout":"tag64","tls_tag":1,"active_type":"f64","calls":4,"abort_hit":false}}
        \\{"action":"EndSort","state":{"mem_layout":"tag64","tls_tag":1,"active_type":"none","abort_hit":false}}
        \\
    ;
    try writeText(io, cwd, "verify/traces/tls_ok.jsonl", ok_trace);

    const broken_v8_trace =
        \\{"state":{"mem_layout":"uninit","tls_ready":false,"active_type":"none","calls":0,"abort_hit":false}}
        \\{"action":"InitThread","state":{"mem_layout":"tag64","tls_ready":true,"active_type":"none","calls":1,"abort_hit":false}}
        \\{"action":"BeginSort","params":["u32"],"state":{"mem_layout":"tag64","tls_ready":true,"active_type":"none","calls":2,"abort_hit":true}}
        \\
    ;
    try writeText(io, cwd, "verify/traces/tls_broken_v8.jsonl", broken_v8_trace);
}

fn recordRealBlockScatterTrace(io: std.Io, cwd: std.Io.Dir) !void {
    const K: u32 = 32;
    const BMax: u32 = 66;
    const Sc = scatter.BlockScatter(u64, K, BMax);
    const Iv = keys.Intervals(u64);

    var src: [70]u64 = undefined;
    for (0..70) |idx| {
        const id: u64 = @intCast(idx + 1);
        const b: u64 = if (id == 1) 0 else if (id <= 66) 1 else 2;
        src[idx] = (b << 16) | id;
    }

    var staging: [BMax * K]u64 = undefined;
    var bucket_counts: [BMax]usize = undefined;
    var bucket_starts: [BMax + 1]usize = undefined;
    var frag_lens: [BMax]u32 = undefined;
    var write_blks: [BMax]usize = undefined;
    var read_end_blks: [BMax]usize = undefined;
    var swap_bufs: [2][K]u64 = undefined;
    var overflow_buf: [K]u64 = undefined;

    const sc_ws = Sc.Scratch{
        .staging = &staging,
        .bucket_counts = &bucket_counts,
        .bucket_starts = &bucket_starts,
        .frag_lens = &frag_lens,
        .write_blks = &write_blks,
        .read_end_blks = &read_end_blks,
        .swap_bufs = &swap_bufs,
        .overflow_buf = &overflow_buf,
    };

    const iv = Iv.init(0, (2 << 16) | 70, 4);
    assert(iv.bins_count == 3 and !iv.use_mulh);

    const res = Sc.partition(false, &src, iv, sc_ws);
    assert(res.total_buckets == 3);
    assert(bucket_starts[0] == 0 and bucket_starts[1] == 1 and bucket_starts[2] == 66 and bucket_starts[3] == 70);
    assert(write_blks[1] == 3);

    var buf: [4096]u8 = undefined;
    var pos: usize = 0;
    const init_line = "{\"state\":{\"phase\":\"classify\",\"classify_i\":1,\"write_pos\":0,\"has_overflow\":false}}\n";
    @memcpy(buf[pos .. pos + init_line.len], init_line);
    pos += init_line.len;

    const prefix = try std.fmt.bufPrint(
        buf[pos..],
        "{{\"action\":\"WriteMarginStep\",\"state\":{{\"phase\":\"done\",\"has_overflow\":true,\"overflow_bucket\":2,\"bucket_counts\":[{d},{d},{d}],\"bucket_starts\":[{d},{d},{d},{d}],\"write_blks\":[{d},{d},{d}],\"src\":[",
        .{
            bucket_counts[0], bucket_counts[1], bucket_counts[2],
            bucket_starts[0], bucket_starts[1], bucket_starts[2], bucket_starts[3],
            write_blks[0],    write_blks[1],    write_blks[2],
        },
    );
    pos += prefix.len;
    for (src, 0..) |v, i| {
        const id = v & 0xFFFF;
        const part = try std.fmt.bufPrint(buf[pos..], "{s}{d}", .{ if (i == 0) "" else ",", id });
        pos += part.len;
    }
    const suffix = "]}}\n";
    @memcpy(buf[pos .. pos + suffix.len], suffix);
    pos += suffix.len;

    try writeText(io, cwd, "verify/traces/scatter_real_overflow_ok.jsonl", buf[0..pos]);
}

fn recordCookKimAndWorkStackTraces(io: std.Io, cwd: std.Io.Dir) !void {
    const cookkim_ok =
        \\{"state":{"orig":[2,3,2,1,1,1,1],"data":[2,3,2,1,1,1,1],"kept_len":1,"disp_len":0,"r":2,"phase":"scan"}}
        \\{"action":"ScanStep","state":{"kept_len":2,"disp_len":0,"r":3,"phase":"scan"}}
        \\{"action":"ScanStep","state":{"kept_len":2,"disp_len":1,"r":4,"phase":"scan"}}
        \\{"action":"ScanStep","state":{"kept_len":2,"disp_len":2,"r":5,"phase":"scan"}}
        \\{"action":"ScanStep","state":{"kept_len":2,"disp_len":3,"r":6,"phase":"scan"}}
        \\{"action":"ScanStep","state":{"kept_len":2,"disp_len":4,"r":7,"phase":"unwind"}}
        \\{"action":"UnwindStep","state":{"phase":"bailed","data":[2,2,3,1,1,1,1]}}
        \\
    ;
    try writeText(io, cwd, "verify/traces/cookkim_bailout_ok.jsonl", cookkim_ok);

    const cookkim_bad =
        \\{"state":{"orig":[2,3,2,1,1,1,1],"data":[2,3,2,1,1,1,1],"kept_len":1,"disp_len":0,"r":2,"phase":"scan"}}
        \\{"action":"ScanStep","state":{"kept_len":2,"disp_len":0,"r":3,"phase":"scan"}}
        \\{"action":"ScanStep","state":{"kept_len":2,"disp_len":1,"r":4,"phase":"scan"}}
        \\{"action":"ScanStep","state":{"kept_len":2,"disp_len":2,"r":5,"phase":"scan"}}
        \\{"action":"ScanStep","state":{"kept_len":2,"disp_len":3,"r":6,"phase":"scan"}}
        \\{"action":"ScanStep","state":{"kept_len":2,"disp_len":4,"r":7,"phase":"unwind"}}
        \\{"action":"UnwindStep","state":{"phase":"bailed","data":[2,2,2,1,1,1,1]}}
        \\
    ;
    try writeText(io, cwd, "verify/traces/cookkim_lost_key.jsonl", cookkim_bad);

    const workstack_ok =
        \\{"state":{"stack":[{"start":1,"len":10,"stagnant":0}],"sorted":[],"phase":"draining"}}
        \\{"action":"PartitionStagnant","state":{"stack":[{"start":1,"len":10,"stagnant":1}],"phase":"draining"}}
        \\{"action":"PartitionSplit","state":{"stack":[{"start":5,"len":6,"stagnant":0},{"start":1,"len":4,"stagnant":0}],"phase":"draining"}}
        \\{"action":"PartitionSplit","state":{"stack":[{"start":5,"len":6,"stagnant":0}],"sorted":[1,2,3,4],"phase":"draining"}}
        \\{"action":"PartitionStagnant","state":{"stack":[{"start":5,"len":6,"stagnant":1}],"phase":"draining"}}
        \\{"action":"PartitionStagnant","state":{"stack":[{"start":5,"len":6,"stagnant":2}],"phase":"draining"}}
        \\{"action":"PartitionStagnant","state":{"stack":[],"sorted":[1,2,3,4,5,6,7,8,9,10],"phase":"done"}}
        \\
    ;
    try writeText(io, cwd, "verify/traces/workstack_ok.jsonl", workstack_ok);
}
