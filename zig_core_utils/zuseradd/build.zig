//! useradd, and the module that reads and changes account files. Links no libc on Linux.
const std = @import("std");

const tool = "zuseradd";
/// Where the modules are that the account tools share.
const shared = "src/";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Leave out symbols and debug information") orelse false;
    // Not for use: such a program ends in the middle of its work when CRASH_AFTER says so.
    const crash = b.option(bool, "crash-tests", "Build a program that tests can stop at any step") orelse false;

    const p: Parts = .{ .b = b, .target = target, .optimize = optimize, .strip = strip };
    // The files as text: no operating system.
    const accounts = b.addModule("accounts", .{ .root_source_file = b.path("src/accounts.zig"), .target = target, .optimize = optimize, .strip = strip });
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

    const step = b.step("test", "Run the tests that need no other program");
    // LLVM, as the fuzzer sees what is reached only in its code.
    const unit = b.addTest(.{ .use_llvm = true, .root_module = p.module("src/accounts.zig", &.{}) });
    step.dependOn(&b.addRunArtifact(unit).step);
    // It must keep building where there is no operating system.
    const free = b.addObject(.{ .name = "accounts-freestanding", .root_module = b.createModule(.{
        .root_source_file = b.path("src/freestanding.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = target.result.cpu.arch, .os_tag = .freestanding }),
        .optimize = std.builtin.OptimizeMode.ReleaseSmall,
    }) });
    step.dependOn(&free.step);

    const anchors = b.step("anchors", "Compare all account tools with shadow-utils, and stop them at every step; needs python3 and user namespaces");
    const c = b.addSystemCommand(&.{ "python3", "-I" });
    c.addFileArg(b.path("test/anchors.py"));
    c.addArg(b.graph.zig_exe);
    c.has_side_effects = true;
    anchors.dependOn(&c.step);

    const whole = b.step("whole", "Stop zuseradd --whole at every step; needs python3");
    const w = b.addSystemCommand(&.{ "python3", "-I" });
    w.addFileArg(b.path("test/whole.py"));
    w.addArg(b.graph.zig_exe);
    w.has_side_effects = true;
    whole.dependOn(&w.step);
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
