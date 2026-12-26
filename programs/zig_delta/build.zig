const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const root = b.path("src/root.zig");
    const lld: ?bool = if (target.result.os.tag == .linux) true else null;
    const zstd = b.dependency("zig_zstd", .{ .target = target, .optimize = optimize }).module("zig_zstd");
    const core = b.addModule("zig_delta", .{ .root_source_file = root, .target = target, .optimize = optimize });
    core.addImport("zstd", zstd);
    core.addImport("zdiff", lines(b, target, optimize));

    const test_step = b.step("test", "Unit and anchor tests; freestanding compile check");
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    // Checks stay on, and the larger files take no time.
    const m = b.createModule(.{ .root_source_file = root, .target = target, .optimize = Optimize.ReleaseSafe });
    m.addImport("zstd", b.dependency("zig_zstd", .{ .target = target, .optimize = Optimize.ReleaseSafe }).module("zig_zstd"));
    m.addImport("zdiff", lines(b, target, Optimize.ReleaseSafe));
    m.addAnonymousImport("vectors", .{ .root_source_file = b.path("vectors/data.zig") });
    m.addAnonymousImport("guard", .{ .root_source_file = b.path("tools/guard.zig") });
    const t = b.addTest(.{ .root_module = m, .filters = filters, .use_llvm = true, .use_lld = lld });
    test_step.dependOn(&b.addRunArtifact(t).step);

    // The core has to compile without an operating system: src/freestanding.zig uses all
    // of it, and installing the objects makes sure that code is generated.
    const bare = b.step("freestanding", "Compile the core without an operating system");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        const none = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const f = b.createModule(.{ .root_source_file = b.path("src/freestanding.zig"), .target = none, .optimize = Optimize.ReleaseSmall });
        f.addImport("zstd", b.dependency("zig_zstd", .{ .target = none, .optimize = Optimize.ReleaseSmall }).module("zig_zstd"));
        f.addImport("zdiff", lines(b, none, Optimize.ReleaseSmall));
        const o = b.addObject(.{ .name = b.fmt("zig_delta-{s}", .{@tagName(arch)}), .root_module = f });
        bare.dependOn(&b.addInstallFile(o.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(bare);

    const fuzz = b.createModule(.{ .root_source_file = b.path("tools/fuzz.zig"), .target = target, .optimize = optimize });
    fuzz.addImport("delta", core);
    fuzz.addAnonymousImport("guard", .{ .root_source_file = b.path("tools/guard.zig") });
    const fuzz_exe = b.addExecutable(.{ .name = "fuzz", .root_module = fuzz, .use_llvm = true, .use_lld = lld });
    b.step("fuzz", "Build tools/fuzz").dependOn(&b.addInstallArtifact(fuzz_exe, .{}).step);

    // Checks stay on: a panic is a finding too.
    const partners = b.createModule(.{ .root_source_file = b.path("tools/partners.zig"), .target = target, .optimize = Optimize.ReleaseSafe, .link_libc = true });
    partners.addImport("delta", m);
    partners.linkSystemLibrary("bz2", .{});
    const partners_exe = b.addExecutable(.{ .name = "partners", .root_module = partners, .use_llvm = true, .use_lld = lld });
    b.step("partners", "Build tools/partners, which needs libbz2").dependOn(&b.addInstallArtifact(partners_exe, .{}).step);

    const cli = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    cli.addImport("delta", core);
    const exe = b.addExecutable(.{ .name = "zdelta", .root_module = cli, .use_llvm = true, .use_lld = lld });
    b.installArtifact(exe);

    // Patches of 512 MiB of zeros, by both formats: the size counts before anything is made.
    const mib: [1 << 20]u8 = @splat(0);
    const files = b.addWriteFiles();
    const old = [_]std.Build.LazyPath{ files.add("mib", &mib), files.add("one", "x") };
    for ([_][]const u8{ "zeros.zdelta", "zeros.bsdiff" }, old) |name, from| for ([_]bool{ false, true }) |hash| {
        const run = b.addRunArtifact(exe);
        run.addArg("apply");
        if (hash) run.addArgs(&.{ "--sha256", "9acca8e8c22201155389f65abbf6bc9723edc7384ead80503839f49dcc56d767" });
        run.addArgs(&.{ "--max-size", "536870911" });
        run.addFileArg(from);
        run.addFileArg(b.path(b.fmt("vectors/{s}", .{name})));
        _ = run.addOutputFileArg("new");
        run.addCheck(.{ .expect_stderr_exact = "zdelta: the patch makes a file of 536870912 bytes, and --max-size is 536870911\n" });
        run.expectExitCode(1);
        test_step.dependOn(&run.step);
    };
    // As large as allowed is allowed.
    for ([_][]const u8{ "sqlite.zdelta", "sqlite.bsdiff" }) |name| {
        const run = b.addRunArtifact(exe);
        run.addArgs(&.{ "apply", "--max-size", "60000", "--sha256", "b96553d7bb9925ddd62cbe9efe7cf3b7e06aae66ccfe14996376c33f3ab64e27" });
        run.addFileArg(b.path("vectors/sqlite.old"));
        run.addFileArg(b.path(b.fmt("vectors/{s}", .{name})));
        _ = run.addOutputFileArg("new");
        run.expectExitCode(0);
        test_step.dependOn(&run.step);
    }
}

/// The comparison of lines.
fn lines(b: *std.Build, target: std.Build.ResolvedTarget, optimize: Optimize) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("../../zig_core_utils/zdiff/src/diff.zig"), .target = target, .optimize = optimize });
}
