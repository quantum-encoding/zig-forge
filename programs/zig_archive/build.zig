const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const root = b.path("src/root.zig");
    const lib = b.addModule("zig_archive", .{ .root_source_file = root, .target = target, .optimize = optimize });
    const linux = target.result.os.tag == .linux;

    const test_step = b.step("test", "Unit and anchor tests; freestanding compile check");
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    const m = b.createModule(.{ .root_source_file = root, .target = target, .optimize = optimize });
    m.addAnonymousImport("vectors", .{ .root_source_file = b.path("vectors/data.zig") });
    m.addAnonymousImport("guard", .{ .root_source_file = b.path("../zig_zstd/tools/guard.zig") });
    const t = b.addTest(.{ .root_module = m, .filters = filters, .use_llvm = true, .use_lld = if (linux) true else null });
    test_step.dependOn(&b.addRunArtifact(t).step);

    // The core has to compile without an operating system: src/freestanding.zig uses all of
    // it, and installing the objects makes sure that code is generated.
    const bare = b.step("freestanding", "Compile the core without an operating system");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        const o = b.addObject(.{ .name = b.fmt("zig_archive-{s}", .{@tagName(arch)}), .root_module = b.createModule(.{
            .root_source_file = b.path("src/freestanding.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
            .optimize = Optimize.ReleaseSmall,
        }) });
        bare.dependOn(&b.addInstallFile(o.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(bare);

    const listing = b.createModule(.{ .root_source_file = b.path("src/listing.zig"), .target = target, .optimize = optimize });
    inline for (.{ .{ "dump", "tools/dump.zig" }, .{ "fuzz", "tools/fuzz.zig" }, .{ "make", "tools/make.zig" } }) |p| {
        const tool = b.createModule(.{ .root_source_file = b.path(p[1]), .target = target, .optimize = optimize });
        if (comptime std.mem.eql(u8, p[0], "dump")) tool.addImport("listing", listing) else tool.addImport("archive", lib);
        if (comptime std.mem.eql(u8, p[0], "fuzz")) tool.addAnonymousImport("guard", .{ .root_source_file = b.path("../zig_zstd/tools/guard.zig") });
        const exe = b.addExecutable(.{ .name = p[0], .root_module = tool, .use_llvm = true, .use_lld = if (linux) true else null });
        b.step(p[0], "Build tools/" ++ p[0]).dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
}
