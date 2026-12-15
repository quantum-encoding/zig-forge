const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Consumable library module (golden-rule check 3): re-exports the packet
    // subsystems from src/lib.zig so other in-tree projects can @import the
    // stack. Purely additive — the executable targets below are unchanged.
    _ = b.addModule("zig_dpdk", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // Main executable
    const exe_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const exe = b.addExecutable(.{
        .name = "zig-dpdk",
        .root_module = exe_module,
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_cmd.addPassthruArgs() else if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_cmd.addPassthruArgs() else if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run zig-dpdk");
    run_step.dependOn(&run_cmd.step);

    // Unit tests (root module imports all sub-modules, so all inline tests are discovered)
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const tests = b.addTest(.{
        .root_module = test_module,
    });

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // Hardware integration test (standalone executable, not part of `zig build test`).
    // Lives in src/ so relative @imports resolve to the same module tree as main.zig.
    const hw_test_module = b.createModule(.{
        .root_source_file = b.path("src/hw_test_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const hw_test_exe = b.addExecutable(.{
        .name = "zig-dpdk-hw-test",
        .root_module = hw_test_module,
    });

    b.installArtifact(hw_test_exe);

    const hw_step = b.step("hw-test", "Build VFIO hardware integration test");
    hw_step.dependOn(&b.addInstallArtifact(hw_test_exe, .{}).step);

    // AF_XDP echo test and its traffic sources (Linux targets; built only by
    // their own steps, so a plain `zig build` on another OS is unaffected).
    const net_tools = [_]struct { name: []const u8, root: []const u8, step: []const u8, desc: []const u8 }{
        .{ .name = "zig-dpdk-xdp-echo", .root = "src/xdp_echo_main.zig", .step = "xdp-echo", .desc = "Build the AF_XDP UDP echo test (run on the machine under test)" },
        .{ .name = "zig-dpdk-udp-probe", .root = "src/udp_probe_main.zig", .step = "udp-probe", .desc = "Build the UDP probe that sends to an echo and measures what returns" },
        .{ .name = "zig-dpdk-xdp-blast", .root = "src/xdp_blast_main.zig", .step = "xdp-blast", .desc = "Build the AF_XDP traffic generator (sends through the driver, measures what an echo returns)" },
    };
    for (net_tools) |tool| {
        const tool_exe = b.addExecutable(.{
            .name = tool.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(tool.root),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        b.step(tool.step, tool.desc).dependOn(&b.addInstallArtifact(tool_exe, .{}).step);
    }
}
