const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The cores: no I/O, no clock, no libc.
    const mod = b.addModule("zig_dhcp", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    addresses(b, mod);

    // The program. On Linux static and without libc.
    const exe = program(b, "zdhcp", mod, target, optimize);
    b.installArtifact(exe);
    for ([_]std.Target.Query{
        .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .none },
        .{ .cpu_arch = .aarch64, .os_tag = .macos, .os_version_min = .{ .semver = .{ .major = 26, .minor = 0, .patch = 0 } } },
    }) |q| {
        const t = b.resolveTargetQuery(q);
        const m = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = t, .optimize = Optimize.ReleaseSafe });
        addresses(b, m);
        const other = program(b, b.fmt("zdhcp-{s}", .{@tagName(q.os_tag.?)}), m, t, Optimize.ReleaseSafe);
        b.step(b.fmt("aarch64-{s}", .{@tagName(q.os_tag.?)}), "Build the program for another system").dependOn(&b.addInstallArtifact(other, .{}).step);
    }

    const suite_mod = b.createModule(.{ .root_source_file = b.path("tests/tests.zig"), .target = target, .optimize = optimize });
    suite_mod.addImport("zig_dhcp", mod);
    suite_mod.addImport("zig_ipv6", mod.import_table.get("zig_ipv6").?);
    suite_mod.addAnonymousImport("captured.tsv", .{ .root_source_file = b.path("vectors/captured.tsv") });
    suite_mod.addAnonymousImport("captured6.tsv", .{ .root_source_file = b.path("vectors/captured6.tsv") });
    const options = b.addOptions();
    options.addOption(u32, "fuzz", b.option(u32, "fuzz", "Length of the fuzz tests, in multiples of the default") orelse 1);
    options.addOption(u64, "fuzz_seed", b.option(u64, "fuzz-seed", "Seed of the fuzz tests") orelse 0);
    suite_mod.addOptions("options", options);
    const suite = b.addTest(.{
        .root_module = suite_mod,
        .filters = b.option([]const []const u8, "test-filter", "Run only tests whose name contains this") orelse &.{},
    });
    const suite_step = b.step("suite", "The tests alone");
    suite_step.dependOn(&b.addRunArtifact(suite).step);
    const test_step = b.step("test", "The tests; freestanding compile check");
    test_step.dependOn(suite_step);

    const reader = b.addExecutable(.{ .name = "dhcp-read", .root_module = b.createModule(.{ .root_source_file = b.path("tools/read.zig"), .target = target, .optimize = optimize }) });
    reader.root_module.addImport("zig_dhcp", mod);
    b.step("compare", "Build the program that tools/compare.py asks").dependOn(&b.addInstallArtifact(reader, .{}).step);

    const freestanding = b.step("freestanding", "Compile the cores for x86_64- and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const m = b.createModule(.{
            .root_source_file = b.path("src/freestanding.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
            .optimize = Optimize.ReleaseSmall,
        });
        addresses(b, m);
        const obj = b.addObject(.{ .name = b.fmt("zig_dhcp-{s}", .{@tagName(arch)}), .root_module = m });
        freestanding.dependOn(&b.addInstallFile(obj.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(freestanding);
}

/// The IPv6 address type, shared with the IP stack it comes from.
fn addresses(b: *std.Build, m: *std.Build.Module) void {
    m.addImport("zig_ipv6", b.createModule(.{ .root_source_file = b.path("../zig_ipv6/src/root.zig"), .target = m.resolved_target, .optimize = m.optimize }));
}

fn program(b: *std.Build, name: []const u8, core: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: Optimize) *std.Build.Step.Compile {
    const m = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    m.addImport("zig_dhcp", core);
    m.addImport("zig_toml", b.createModule(.{ .root_source_file = b.path("../zig_toml/src/lib.zig"), .target = target, .optimize = optimize }));
    return b.addExecutable(.{ .name = name, .root_module = m });
}
