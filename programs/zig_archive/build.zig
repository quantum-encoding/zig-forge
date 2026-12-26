const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const root = b.path("src/root.zig");
    const lib = b.addModule("zig_archive", .{ .root_source_file = root, .target = target, .optimize = optimize });
    const inflate = b.createModule(.{ .root_source_file = b.path("../zig_inflate/src/lib.zig") });
    const zstd = b.createModule(.{ .root_source_file = b.path("../zig_zstd/src/root.zig") });
    compression(lib, inflate, zstd);
    command(b, target, optimize, lib, inflate, zstd);
    const linux = target.result.os.tag == .linux;

    const test_step = b.step("test", "Unit and anchor tests; freestanding compile check");
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    const m = b.createModule(.{ .root_source_file = root, .target = target, .optimize = optimize });
    compression(m, inflate, zstd);
    m.addAnonymousImport("vectors", .{ .root_source_file = b.path("vectors/data.zig") });
    m.addAnonymousImport("guard", .{ .root_source_file = b.path("../zig_zstd/tools/guard.zig") });
    const t = b.addTest(.{ .root_module = m, .filters = filters, .use_llvm = true, .use_lld = if (linux) true else null });
    test_step.dependOn(&b.addRunArtifact(t).step);

    // The core has to compile without an operating system: src/freestanding.zig uses all of
    // it, and installing the objects makes sure that code is generated.
    const bare = b.step("freestanding", "Compile the core without an operating system");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        const free = b.createModule(.{
            .root_source_file = b.path("src/freestanding.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
            .optimize = Optimize.ReleaseSmall,
        });
        compression(free, inflate, zstd);
        const o = b.addObject(.{ .name = b.fmt("zig_archive-{s}", .{@tagName(arch)}), .root_module = free });
        bare.dependOn(&b.addInstallFile(o.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(bare);

    const listing = b.createModule(.{ .root_source_file = b.path("src/listing.zig"), .target = target, .optimize = optimize });
    compression(listing, inflate, zstd);
    inline for (.{ .{ "dump", "tools/dump.zig" }, .{ "fuzz", "tools/fuzz.zig" }, .{ "make", "tools/make.zig" } }) |p| {
        const tool = b.createModule(.{ .root_source_file = b.path(p[1]), .target = target, .optimize = optimize });
        if (comptime std.mem.eql(u8, p[0], "dump")) tool.addImport("listing", listing) else tool.addImport("archive", lib);
        if (comptime std.mem.eql(u8, p[0], "fuzz")) tool.addAnonymousImport("guard", .{ .root_source_file = b.path("../zig_zstd/tools/guard.zig") });
        const exe = b.addExecutable(.{ .name = p[0], .root_module = tool, .use_llvm = true, .use_lld = if (linux) true else null });
        b.step(p[0], "Build tools/" ++ p[0]).dependOn(&b.addInstallArtifact(exe, .{}).step);
    }

    // Checks stay on: a panic is a finding too.
    const partners = b.createModule(.{ .root_source_file = b.path("tools/partners.zig"), .target = target, .optimize = Optimize.ReleaseSafe, .link_libc = true });
    partners.addImport("listing", listing);
    partners.linkSystemLibrary("archive", .{});
    const partners_exe = b.addExecutable(.{ .name = "partners", .root_module = partners, .use_llvm = true, .use_lld = if (linux) true else null });
    b.step("partners", "Build tools/partners, which needs libarchive").dependOn(&b.addInstallArtifact(partners_exe, .{}).step);
}

/// The command line tool.
fn command(b: *std.Build, target: std.Build.ResolvedTarget, optimize: Optimize, lib: *std.Build.Module, inflate: *std.Build.Module, zstd: *std.Build.Module) void {
    const m = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    m.addImport("zig_archive", lib);
    compression(m, inflate, zstd);
    const exe = b.addExecutable(.{ .name = "zarchive", .root_module = m, .use_llvm = true, .use_lld = if (target.result.os.tag == .linux) true else null });
    b.installArtifact(exe);
}

fn compression(m: *std.Build.Module, inflate: *std.Build.Module, zstd: *std.Build.Module) void {
    m.addImport("zig_inflate", inflate);
    m.addImport("zig_zstd", zstd);
}
