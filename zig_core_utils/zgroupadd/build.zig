//! groupadd. What the account tools share is in ../zuseradd. Links no libc on Linux.
const std = @import("std");

const tool = "zgroupadd";
/// Where the modules are that the account tools share.
const shared = "../zuseradd/src/";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Leave out symbols and debug information") orelse false;
    // Not for use: such a program ends in the middle of its work when CRASH_AFTER says so.
    const crash = b.option(bool, "crash-tests", "Build a program that tests can stop at any step") orelse false;

    const p: Parts = .{ .b = b, .target = target, .optimize = optimize, .strip = strip };
    const accounts = p.module(shared ++ "accounts.zig", &.{});
    const core = p.module("../lib/core/core.zig", &.{});
    const options = b.addOptions();
    options.addOption(bool, "possible", crash);
    const store = p.module(shared ++ "store.zig", &.{ .{ .name = "core", .module = core }, .{ .name = "accounts", .module = accounts }, .{ .name = "crash", .module = options.createModule() } });
    const common = p.module(shared ++ "common.zig", &.{ .{ .name = "core", .module = core }, .{ .name = "accounts", .module = accounts }, .{ .name = "store", .module = store } });
    const exe = b.addExecutable(.{
        .name = tool,
        .root_module = p.module("src/main.zig", &.{ .{ .name = "core", .module = core }, .{ .name = "common", .module = common } }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
    b.step("run", "Run " ++ tool).dependOn(&run.step);

    const cli = b.addOptions();
    cli.addOptionPath("exe", exe.getEmittedBin());
    const tests = b.addTest(.{ .root_module = p.module("src/cli_test.zig", &.{.{ .name = "build_options", .module = cli.createModule() }}) });
    b.step("test", "Run the tests that need no rights").dependOn(&b.addRunArtifact(tests).step);
}

const Parts = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: bool,

    fn module(p: Parts, path: []const u8, imports: []const std.Build.Module.Import) *std.Build.Module {
        return p.b.createModule(.{
            .root_source_file = p.b.path(path),
            .target = p.target,
            .optimize = p.optimize,
            // macOS has no stable system call interface, so only there libSystem is used.
            .link_libc = p.target.result.os.tag != .linux,
            .strip = p.strip,
            .imports = imports,
        });
    }
};
