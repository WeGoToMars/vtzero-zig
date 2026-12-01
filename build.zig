const std = @import("std");
const bench_build = @import("benchmark/build_bench.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("vtzero", .{
        .root_source_file = b.path("src/vtzero.zig"),
        .target = target,
        .optimize = optimize,
    });
    bench_build.addSteps(b, target);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("test/test_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addImport("vtzero", mod);

    const test_options: std.Build.TestOptions = .{
        .name = "test",
        .root_module = test_mod,
        .test_runner = .{
            .path = b.path("test/test_runner.zig"),
            .mode = .simple,
        },
    };

    const run_tests = b.addRunArtifact(b.addTest(test_options));

    const test_step = b.step("test", "Run library tests");
    test_step.dependOn(&run_tests.step);

    // Uses the default test runner, which `--fuzz` needs.
    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("test/fuzz.zig"),
        .target = target,
        .optimize = optimize,
    });
    fuzz_mod.addImport("vtzero", mod);
    const fuzz_tests = b.addTest(.{ .name = "fuzz", .root_module = fuzz_mod });
    const fuzz_step = b.step("fuzz", "Run fuzz target on corpus (pass --fuzz to fuzz)");
    fuzz_step.dependOn(&b.addRunArtifact(fuzz_tests).step);

    // kcov's DWARF reader cannot read line tables from Zig's default x86-64 backend.
    var coverage_options = test_options;
    coverage_options.use_llvm = true;
    const coverage_tests = b.addTest(coverage_options);

    const run_kcov = b.addSystemCommand(&.{"kcov"});
    run_kcov.addArg("--clean");
    run_kcov.addPrefixedDirectoryArg("--include-path=", b.path("src"));
    // Coveralls resolves filenames from the repository root.
    run_kcov.addArg("--configure=cobertura-full-paths=1");
    run_kcov.addArg("kcov-out");
    run_kcov.addArtifactArg(coverage_tests);

    const coverage_step = b.step("coverage", "Run tests with kcov");
    coverage_step.dependOn(&run_kcov.step);
}
