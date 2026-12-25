const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const root = b.path("src/root.zig");
    const core = b.addModule("zig_ebpf", .{ .root_source_file = root, .target = target, .optimize = optimize });
    const lld: ?bool = if (target.result.os.tag == .linux) true else null;

    const test_step = b.step("test", "Unit and anchor tests; freestanding compile check");
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    const m = b.createModule(.{ .root_source_file = root, .target = target, .optimize = optimize });
    m.addAnonymousImport("vectors", .{ .root_source_file = b.path("vectors/data.zig") });
    const t = b.addTest(.{ .root_module = m, .filters = filters, .use_llvm = true, .use_lld = lld });
    test_step.dependOn(&b.addRunArtifact(t).step);

    // src/freestanding.zig uses the whole core; installing the objects makes sure that code is
    // generated for it.
    const bare = b.step("freestanding", "Compile the core without an operating system");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        const o = b.addObject(.{ .name = b.fmt("zig_ebpf-{s}", .{@tagName(arch)}), .root_module = b.createModule(.{
            .root_source_file = b.path("src/freestanding.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
            .optimize = Optimize.ReleaseSmall,
        }) });
        bare.dependOn(&b.addInstallFile(o.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(bare);

    if (target.result.os.tag == .linux) {
        const tools = b.step("kernel-tools", "Build tools/verify and tools/live, which ask the running kernel");
        for ([_][]const u8{ "verify", "live", "ask" }) |name| {
            const v = b.createModule(.{ .root_source_file = b.path(b.fmt("tools/{s}.zig", .{name})), .target = target, .optimize = optimize });
            v.addImport("zig_ebpf", core);
            const exe = b.addExecutable(.{ .name = name, .root_module = v, .use_llvm = true, .use_lld = lld });
            tools.dependOn(&b.addInstallArtifact(exe, .{}).step);
        }
    }

    const firewall = b.createModule(.{ .root_source_file = b.path("../zfirewall/src/root.zig"), .target = target, .optimize = optimize });
    const example = b.createModule(.{ .root_source_file = b.path("examples/zfw_xdp.zig"), .target = target, .optimize = optimize });
    const compared = b.createModule(.{ .root_source_file = b.path("examples/comparison.zig"), .target = target, .optimize = optimize });
    for ([_]*std.Build.Module{ example, compared }) |x| {
        x.addImport("zig_ebpf", core);
        x.addImport("zfirewall", firewall);
    }
    const exe = b.addExecutable(.{ .name = "zfw_xdp", .root_module = example, .use_llvm = true, .use_lld = lld });
    b.step("example", "Build zfw_xdp, which makes XDP programs from zfirewall's rules").dependOn(&b.addInstallArtifact(exe, .{}).step);
    const ct = b.addTest(.{ .root_module = compared, .filters = filters, .use_llvm = true, .use_lld = lld });
    test_step.dependOn(&b.addRunArtifact(ct).step);

    const cli = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    cli.addImport("zig_ebpf", core);
    b.installArtifact(b.addExecutable(.{ .name = "zbpf", .root_module = cli, .use_llvm = true, .use_lld = lld }));
}
