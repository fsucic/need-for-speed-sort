const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_model = .native },
    });
    const optimize = b.standardOptimizeOption(.{});

    const lib_mod = b.createModule(.{
        .root_source_file = b.path("src/nfss_tiger.zig"),
        .target = target,
        .optimize = optimize,
        .pic = true,
    });

    // Emit object + archive via `ar rcs` for clean macOS & Linux static-archive compatibility,
    // installing `zig-out/lib/libnfss_tiger.a` and `zig-out/include/nfss_tiger.h`.
    const obj = b.addObject(.{
        .name = "nfss_tiger",
        .root_module = lib_mod,
    });
    const ar = b.addSystemCommand(&.{ "ar", "rcs" });
    const archive = ar.addOutputFileArg("libnfss_tiger.a");
    ar.addFileArg(obj.getEmittedBin());

    b.getInstallStep().dependOn(&b.addInstallFileWithDir(archive, .lib, "libnfss_tiger.a").step);
    b.getInstallStep().dependOn(&b.addInstallHeaderFile(b.path("include/nfss_tiger.h"), "nfss_tiger.h").step);

    // ReleaseSafe shared module for test, fuzz, and conformance targets.
    const safe_mod = b.createModule(.{
        .root_source_file = b.path("src/nfss_tiger.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
    });

    // ReleaseSafe adversarial regression suite (`zig build test`).
    const adv_exe = b.addExecutable(.{
        .name = "adversarial",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/adversarial.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .link_libc = true,
            .imports = &.{.{ .name = "nfss_tiger", .module = safe_mod }},
        }),
    });
    b.step("test", "Run ReleaseSafe adversarial suite and comptime Knuth 0-1 proofs")
        .dependOn(&b.addRunArtifact(adv_exe).step);

    // Deterministic VOPR simulation fuzzer (`zig build fuzz`).
    const fuzz_exe = b.addExecutable(.{
        .name = "fuzz_vopr",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fuzz_vopr.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .link_libc = true,
            .imports = &.{.{ .name = "nfss_tiger", .module = safe_mod }},
        }),
    });
    b.step("fuzz", "Run 16-pattern ReleaseSafe deterministic VOPR fuzzer")
        .dependOn(&b.addRunArtifact(fuzz_exe).step);

    // Native Zig 0.16 coverage-guided fuzzer (`zig build fuzz-cov --fuzz=50K`).
    const fuzz_cov_test = b.addTest(.{
        .name = "fuzz_cov",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fuzz_cov.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "nfss_tiger", .module = safe_mod }},
        }),
    });
    b.step("fuzz-cov", "Run coverage-guided Zig fuzzer (pass --fuzz=50K)")
        .dependOn(&b.addRunArtifact(fuzz_cov_test).step);

    // TLA+ real-execution trace generator (`zig build conform-traces`).
    const conform_exe = b.addExecutable(.{
        .name = "conform_traces",
        .root_module = b.createModule(.{
            .root_source_file = b.path("verify/conform_traces.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .link_libc = true,
            .imports = &.{.{ .name = "nfss_tiger", .module = safe_mod }},
        }),
    });
    b.step("conform-traces", "Generate real ReleaseSafe traces for TLA+ conformance")
        .dependOn(&b.addRunArtifact(conform_exe).step);
}
