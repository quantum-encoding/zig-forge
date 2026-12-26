const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const root = b.path("src/root.zig");
    const core = b.addModule("zig_zstd", .{ .root_source_file = root, .target = target, .optimize = optimize });

    const test_step = b.step("test", "Unit and anchor tests; freestanding compile check");
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    // Checks stay on, and the larger files take no time.
    const m = b.createModule(.{ .root_source_file = root, .target = target, .optimize = Optimize.ReleaseSafe });
    m.addAnonymousImport("vectors", .{ .root_source_file = b.path("vectors/data.zig") });
    m.addAnonymousImport("guard", .{ .root_source_file = b.path("tools/guard.zig") });
    const t = b.addTest(.{ .root_module = m, .filters = filters, .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(t).step);

    // The core has to compile without an operating system: src/freestanding.zig uses all
    // of it, and installing the objects makes sure that code is generated.
    const bare = b.step("freestanding", "Compile the core without an operating system");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        const o = b.addObject(.{ .name = b.fmt("zig_zstd-{s}", .{@tagName(arch)}), .root_module = b.createModule(.{
            .root_source_file = b.path("src/freestanding.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
            .optimize = Optimize.ReleaseSmall,
        }) });
        bare.dependOn(&b.addInstallFile(o.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(bare);

    inline for (.{ .{ "corpus", "tools/corpus.zig" }, .{ "bench", "tools/bench.zig" }, .{ "pack", "tools/pack.zig" }, .{ "unxz", "tools/unxz.zig" }, .{ "fuzz", "tools/fuzz.zig" } }) |p| {
        const tool = b.createModule(.{ .root_source_file = b.path(p[1]), .target = target, .optimize = optimize });
        tool.addImport("zstd", core);
        if (comptime std.mem.eql(u8, p[0], "fuzz")) tool.addAnonymousImport("guard", .{ .root_source_file = b.path("tools/guard.zig") });
        const exe = b.addExecutable(.{ .name = p[0], .root_module = tool, .use_llvm = true, .use_lld = if (target.result.os.tag == .linux) true else null });
        b.step(p[0], "Build tools/" ++ p[0]).dependOn(&b.addInstallArtifact(exe, .{}).step);
    }

    // The one thing here that links C: the libraries that the results are compared with.
    const safe = b.createModule(.{ .root_source_file = root, .target = target, .optimize = Optimize.ReleaseSafe });
    const p = b.createModule(.{ .root_source_file = b.path("tools/partners.zig"), .target = target, .optimize = Optimize.ReleaseSafe, .link_libc = true });
    p.addImport("zstd", safe);
    p.linkSystemLibrary("zstd", .{});
    p.linkSystemLibrary("lzma", .{});
    const partners = b.addExecutable(.{ .name = "partners", .root_module = p, .use_llvm = true, .use_lld = if (target.result.os.tag == .linux) true else null });
    b.step("partners", "Build tools/partners, always ReleaseSafe").dependOn(&b.addInstallArtifact(partners, .{}).step);

    const cli = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    cli.addImport("zstd", core);
    const zzstd = b.addExecutable(.{ .name = "zzstd", .root_module = cli, .use_llvm = true, .use_lld = if (target.result.os.tag == .linux) true else null });
    // The program goes by its name.
    inline for (.{ "zzstd", "zunzstd", "zzstdcat" }) |name| {
        b.getInstallStep().dependOn(&b.addInstallBinFile(zzstd.getEmittedBin(), name).step);
    }
}
