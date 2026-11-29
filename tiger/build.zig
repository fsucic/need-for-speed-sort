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

    // Emit object file + archive via `ar rcs` for clean macOS & Linux static-archive compatibility,
    // installing `zig-out/lib/libnfss_tiger.a` and `zig-out/include/nfss_tiger.h`.
    const obj = b.addObject(.{
        .name = "nfss_tiger",
        .root_module = lib_mod,
    });
    const ar = b.addSystemCommand(&.{ "ar", "rcs" });
    const archive = ar.addOutputFileArg("libnfss_tiger.a");
    ar.addFileArg(obj.getEmittedBin());

    const install_lib = b.addInstallFileWithDir(archive, .lib, "libnfss_tiger.a");
    const install_hdr = b.addInstallHeaderFile(b.path("nfss_tiger.h"), "nfss_tiger.h");
    b.getInstallStep().dependOn(&install_lib.step);
    b.getInstallStep().dependOn(&install_hdr.step);

    // Optional step to also drop `tiger/libnfss_tiger.a` where `bench/CMakeLists.txt` looks by default.
    const install_bench = b.step("bench-lib", "Copy libnfss_tiger.a into tiger/ for bench/CMakeLists.txt");
    const update_local = b.addUpdateSourceFiles();
    update_local.addCopyFileToSource(archive, "libnfss_tiger.a");
    install_bench.dependOn(&update_local.step);

    // ReleaseSafe adversarial regression suite (`zig build test`).
    const adv_mod = b.createModule(.{
        .root_source_file = b.path("src/test_adversarial.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    const adv_exe = b.addExecutable(.{
        .name = "test_adversarial",
        .root_module = adv_mod,
    });
    const run_adv = b.addRunArtifact(adv_exe);
    const test_step = b.step("test", "Run ReleaseSafe adversarial regression suite");
    test_step.dependOn(&run_adv.step);

    // Deterministic VOPR simulation fuzzer (`zig build fuzz`).
    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("src/fuzz_vopr.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    const fuzz_exe = b.addExecutable(.{
        .name = "fuzz_vopr",
        .root_module = fuzz_mod,
    });
    const run_fuzz = b.addRunArtifact(fuzz_exe);
    const fuzz_step = b.step("fuzz", "Run 78K-case 16-pattern ReleaseSafe deterministic VOPR fuzzer");
    fuzz_step.dependOn(&run_fuzz.step);

    // Native Zig 0.16 coverage-guided fuzzer (`zig build fuzz-cov --fuzz=100K`).
    const fuzz_cov_mod = b.createModule(.{
        .root_source_file = b.path("src/test_fuzz_cov.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
    });
    const fuzz_cov_test = b.addTest(.{
        .name = "test_fuzz_cov",
        .root_module = fuzz_cov_mod,
    });
    const run_fuzz_cov = b.addRunArtifact(fuzz_cov_test);
    const fuzz_cov_step = b.step("fuzz-cov", "Run coverage-guided Zig fuzzer (pass --fuzz=100K)");
    fuzz_cov_step.dependOn(&run_fuzz_cov.step);
}
