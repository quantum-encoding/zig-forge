const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const linux = target.result.os.tag == .linux;

    // The core: no operating system, no libc.
    const core = b.addModule("zig_bittorrent", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{ .name = "zbt", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    }), .use_llvm = true, .use_lld = if (linux) true else null });
    exe.root_module.addImport("zig_bittorrent", core);
    const noise = b.dependency("zig_noise", .{ .target = target, .optimize = optimize }).module("zig_noise");
    exe.root_module.addImport("zig_noise", noise);
    const sentinel = b.dependency("http_sentinel", .{ .target = target, .optimize = optimize }).module("http-sentinel");
    exe.root_module.addImport("http-sentinel", sentinel);
    b.installArtifact(exe);

    const test_step = b.step("test", "Vectors, hostile input, stored files; freestanding compile check");
    const suite = b.step("suite", "Only the tests, without the compile checks (tools/mutate.py)");
    test_step.dependOn(suite);
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    const config = b.addOptions();
    config.addOption(u32, "rounds", b.option(u32, "rounds", "Random exchanges in swarm_tests (250)") orelse 250);
    for ([_][]const u8{ "core_tests", "swarm_tests", "tracker_tests", "announce_tests", "utp_tests", "dht_tests", "channel_tests", "store_tests" }) |name| {
        const m = b.createModule(.{ .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})), .target = target, .optimize = optimize });
        m.addImport("zig_bittorrent", core);
        m.addImport("zig_noise", noise);
        m.addOptions("config", config);
        if (std.mem.eql(u8, name, "announce_tests")) m.addImport("http-sentinel", sentinel);
        m.addAnonymousImport("vectors", .{ .root_source_file = b.path("vectors/vectors.zig") });
        const t = b.addTest(.{ .name = name, .root_module = m, .filters = filters, .use_llvm = true, .use_lld = if (linux) true else null });
        suite.dependOn(&b.addRunArtifact(t).step);
    }

    const attack = b.step("attack", "Build the programs that attack the library: tools/attack_*.zig");
    for ([_][]const u8{ "cost", "swarm", "udp" }) |name| {
        const m = b.createModule(.{ .root_source_file = b.path(b.fmt("tools/attack_{s}.zig", .{name})), .target = target, .optimize = optimize, .link_libc = true });
        m.addImport("zig_bittorrent", core);
        const x = b.addExecutable(.{ .name = b.fmt("attack-{s}", .{name}), .root_module = m, .use_llvm = true, .use_lld = if (linux) true else null });
        attack.dependOn(&b.addInstallArtifact(x, .{}).step);
    }

    const freestanding = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const m = b.createModule(.{ .root_source_file = b.path("src/freestanding.zig"), .target = t, .optimize = Optimize.ReleaseSmall });
        m.addImport("zig_bittorrent", b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = t, .optimize = Optimize.ReleaseSmall }));
        const obj = b.addObject(.{ .name = b.fmt("zig_bittorrent-{t}-freestanding", .{arch}), .root_module = m });
        // Installed, so that code is generated and not only analysed.
        freestanding.dependOn(&b.addInstallFile(obj.getEmittedBin(), b.fmt("check/zig_bittorrent-{t}.o", .{arch})).step);
    }
    test_step.dependOn(freestanding);
}
