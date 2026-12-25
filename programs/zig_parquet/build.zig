const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const linux = target.result.os.tag == .linux;

    const module = struct {
        /// The library for a target, with those of the forge that it is built on.
        fn add(o: *std.Build, name: ?[]const u8, t: std.Build.ResolvedTarget, mode: Optimize, root: []const u8) *std.Build.Module {
            const options: std.Build.Module.CreateOptions = .{ .root_source_file = o.path(root), .target = t, .optimize = mode };
            const m = if (name) |n| o.addModule(n, options) else o.createModule(options);
            m.addImport("zstd", o.createModule(.{ .root_source_file = o.path("../zig_zstd/src/root.zig"), .target = t, .optimize = mode }));
            m.addImport("inflate", o.createModule(.{ .root_source_file = o.path("../zig_inflate/src/lib.zig"), .target = t, .optimize = mode }));
            return m;
        }
    }.add;
    const core = module(b, "zig_parquet", target, optimize, "src/root.zig");

    const cli = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    cli.addImport("parquet", core);
    const tool = b.addExecutable(.{ .name = "zparquet", .root_module = cli, .use_llvm = true, .use_lld = if (linux) true else null });
    b.installArtifact(tool);

    const test_step = b.step("test", "Unit and anchor tests; freestanding compile check");
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    // Checks stay on, and the files take no time. For tools/mutate.py it is compiling that has
    // to take none.
    const quick = b.option(bool, "quick-tests", "Compile the tests without LLVM") orelse false;
    const mode = if (quick) Optimize.Debug else Optimize.ReleaseSafe;
    const checked = module(b, null, target, mode, "src/root.zig");
    checked.addAnonymousImport("bloom_filter", .{ .root_source_file = b.path("vectors/data/bloom_filter.xxhash") });
    const guard = b.createModule(.{ .root_source_file = b.path("../zig_zstd/tools/guard.zig"), .target = target, .optimize = mode });
    const files = b.createModule(.{ .root_source_file = b.path("src/corpus_tests.zig"), .target = target, .optimize = mode });
    files.addImport("parquet", checked);
    files.addImport("exercise", exercise(b, checked, target, mode));
    files.addImport("guard", guard);
    files.addAnonymousImport("vectors", .{ .root_source_file = b.path("vectors/data.zig") });
    const written = b.createModule(.{ .root_source_file = b.path("src/writer_tests.zig"), .target = target, .optimize = mode });
    written.addImport("parquet", checked);
    written.addImport("exercise", exercise(b, checked, target, mode));
    written.addAnonymousImport("vectors", .{ .root_source_file = b.path("vectors/data.zig") });
    const arrow = b.createModule(.{ .root_source_file = b.path("src/arrow_tests.zig"), .target = target, .optimize = mode });
    arrow.addImport("parquet", checked);
    arrow.addImport("exercise", exercise(b, checked, target, mode));
    arrow.addImport("guard", guard);
    arrow.addAnonymousImport("arrow_vectors", .{ .root_source_file = b.path("vectors/arrow.zig") });
    for ([_]*std.Build.Module{ checked, files, written, arrow }, [_][]const u8{ "unit", "files", "written", "arrow" }) |m, name| {
        const t = b.addTest(.{ .name = name, .root_module = m, .filters = filters, .use_llvm = !quick, .use_lld = if (linux) !quick else null });
        const step = b.step(name, "Only these tests");
        step.dependOn(&b.addRunArtifact(t).step);
        test_step.dependOn(step);
    }

    // The tool itself, where it can run.
    const streams = b.addSystemCommand(&.{"/bin/sh"});
    streams.addFileArg(b.path("tools/streams.sh"));
    streams.addArtifactArg(tool);
    streams.addFileArg(b.path("vectors/data/int32_with_null_pages.parquet"));
    streams.addFileArg(b.path("vectors/arrow/2.0.0-compression/generated_lz4.stream"));
    const streams_step = b.step("streams", "What the tool writes to files that are open already");
    streams_step.dependOn(&streams.step);
    test_step.dependOn(streams_step);

    // Installing the objects makes sure that code is generated.
    const bare = b.step("freestanding", "Compile the library without an operating system");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const o = b.addObject(.{ .name = b.fmt("zig_parquet-{s}", .{@tagName(arch)}), .root_module = module(b, null, t, Optimize.ReleaseSmall, "src/freestanding.zig") });
        bare.dependOn(&b.addInstallFile(o.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(bare);

    inline for (.{ "fuzz", "pick", "bench" }) |name| {
        const m = b.createModule(.{ .root_source_file = b.path("tools/" ++ name ++ ".zig"), .target = target, .optimize = optimize });
        m.addImport("parquet", core);
        m.addImport("exercise", exercise(b, core, target, optimize));
        m.addImport("guard", guard);
        const exe = b.addExecutable(.{ .name = name, .root_module = m, .use_llvm = true, .use_lld = if (linux) true else null });
        b.step(name, "Build tools/" ++ name).dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
}

fn exercise(b: *std.Build, parquet: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: Optimize) *std.Build.Module {
    const m = b.createModule(.{ .root_source_file = b.path("src/exercise.zig"), .target = target, .optimize = optimize });
    m.addImport("parquet", parquet);
    return m;
}
