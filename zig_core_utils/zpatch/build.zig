//! Links no libc on Linux; see ../GUIDE.md. It follows ../lib/build.zig.in, and adds the
//! module `zpatch` for other programs and the module's own tests.
const std = @import("std");

const tool = "zpatch";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // macOS has no stable system call interface, so only there libSystem is used.
    const libc = target.result.os.tag != .linux;
    const strip = b.option(bool, "strip", "Leave out symbols and debug information") orelse false;

    // Only for its table of lines.
    const lines = b.createModule(.{
        .root_source_file = b.path("../zdiff/src/diff.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    // Reading and applying patches: no operating system, no dependencies.
    const lib = b.addModule(tool, .{
        .root_source_file = b.path("src/patch.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{.{ .name = "zdiff", .module = lines }},
    });
    const core = b.createModule(.{
        .root_source_file = b.path("../lib/core/core.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
        .strip = strip,
    });
    const exe = b.addExecutable(.{
        .name = tool,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = libc,
            .strip = strip,
            .imports = &.{ .{ .name = "core", .module = core }, .{ .name = tool, .module = lib }, .{ .name = "zdiff", .module = lines } },
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
    b.step("run", "Run " ++ tool).dependOn(&run.step);

    const step = b.step("test", "Run the module's tests and compare the program with GNU patch");
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/patch.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = libc,
            .imports = &.{.{ .name = "zdiff", .module = lines }},
        }),
        // The own linker of Zig 0.17 cannot take glibc's start files; see CLAUDE.md.
        .use_llvm = if (target.result.os.tag == .linux) true else null,
        .use_lld = if (target.result.os.tag == .linux) true else null,
    });
    step.dependOn(&b.addRunArtifact(tests).step);
    // Names and links that lead out of the folder; then some seconds next to GNU patch,
    // which passes if there is none. Run the second by hand for longer.
    for ([_][]const []const u8{ &.{"test/safety.py"}, &.{ "test/compare_gnu.py", "--seconds", "4", "--seed", "1" } }) |call| {
        const c = b.addSystemCommand(&.{ "python3", "-I" });
        c.addFileArg(b.path(call[0]));
        c.addArtifactArg(exe);
        c.addArgs(call[1..]);
        c.has_side_effects = true;
        step.dependOn(&c.step);
    }
}
