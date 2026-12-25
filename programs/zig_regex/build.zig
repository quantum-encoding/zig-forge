const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const lld: ?bool = if (target.result.os.tag == .linux) true else null;
    const core = b.addModule("zig_regex", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });

    const test_step = b.step("test", "Unit and anchor tests");
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    const m = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = Optimize.ReleaseSafe });
    m.addAnonymousImport("guard", .{ .root_source_file = b.path("tools/guard.zig") });
    m.addAnonymousImport("vectors", .{ .root_source_file = b.path("vectors/data.zig") });
    m.addAnonymousImport("zig_toml", .{ .root_source_file = b.path("../zig_toml/src/lib.zig") });
    const t = b.addTest(.{ .root_module = m, .filters = filters, .use_llvm = true, .use_lld = lld });
    test_step.dependOn(&b.addRunArtifact(t).step);

    // The library has to compile without an operating system, and with vectors switched off as
    // in a kernel. Installing the objects makes sure that code is generated.
    const bare = b.step("freestanding", "Compile the library without an operating system");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        var query: std.Target.Query = .{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none };
        if (arch == .x86_64) {
            query.cpu_features_sub = std.Target.x86.featureSet(&.{ .mmx, .sse, .sse2 });
            query.cpu_features_add = std.Target.x86.featureSet(&.{.soft_float});
        }
        const o = b.addObject(.{ .name = b.fmt("zig_regex-{s}", .{@tagName(arch)}), .use_llvm = true, .root_module = b.createModule(.{
            .root_source_file = b.path("src/freestanding.zig"),
            .target = b.resolveTargetQuery(query),
            .optimize = Optimize.ReleaseSmall,
        }) });
        bare.dependOn(&b.addInstallFile(o.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    if (filters.len == 0) test_step.dependOn(bare);

    // RE2's exhaustive tests, on all processors.
    const x = b.createModule(.{ .root_source_file = b.path("tools/exhaustive.zig"), .target = target, .optimize = Optimize.ReleaseSafe });
    const checked = b.createModule(.{ .root_source_file = b.path("src/check.zig"), .target = target, .optimize = Optimize.ReleaseSafe });
    x.addImport("check", checked);
    x.addAnonymousImport("vectors", .{ .root_source_file = b.path("vectors/data.zig") });
    const exhaustive = b.addRunArtifact(b.addExecutable(.{ .name = "exhaustive", .root_module = x, .use_llvm = true, .use_lld = lld }));
    b.step("exhaustive", "RE2's exhaustive tests").dependOn(&exhaustive.step);
    if (filters.len == 0) test_step.dependOn(&exhaustive.step);

    const speed = b.createModule(.{ .root_source_file = b.path("tools/bench.zig"), .target = target, .optimize = Optimize.ReleaseFast, .link_libc = true });
    const fast = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = Optimize.ReleaseFast });
    speed.addImport("zig_regex", fast);
    const bench = b.addExecutable(.{ .name = "bench", .root_module = speed, .use_llvm = true, .use_lld = lld });
    b.step("bench", "Build tools/bench").dependOn(&b.addInstallArtifact(bench, .{}).step);

    const f = b.createModule(.{ .root_source_file = b.path("tools/fuzz.zig"), .target = target, .optimize = optimize });
    f.addImport("check", b.createModule(.{ .root_source_file = b.path("src/check.zig"), .target = target, .optimize = optimize }));
    f.addAnonymousImport("guard", .{ .root_source_file = b.path("tools/guard.zig") });
    const fuzz = b.addExecutable(.{ .name = "fuzz", .root_module = f, .use_llvm = true, .use_lld = lld });
    const some = b.createModule(.{ .root_source_file = b.path("tools/fuzz.zig"), .target = target, .optimize = Optimize.ReleaseSafe });
    some.addImport("check", checked);
    some.addAnonymousImport("guard", .{ .root_source_file = b.path("tools/guard.zig") });
    const seeds = b.addRunArtifact(b.addExecutable(.{ .name = "fuzz-some", .root_module = some, .use_llvm = true, .use_lld = lld }));
    seeds.addArgs(&.{ "4000", "1", "count" });
    b.step("fuzz-some", "Compare the engines on 4000 random patterns").dependOn(&seeds.step);
    if (filters.len == 0) test_step.dependOn(&seeds.step);
    b.step("fuzz", "Build tools/fuzz").dependOn(&b.addInstallArtifact(fuzz, .{}).step);

    const cli = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    cli.addImport("zig_regex", core);
    b.installArtifact(b.addExecutable(.{ .name = "zrx", .root_module = cli, .use_llvm = true, .use_lld = lld }));
}
