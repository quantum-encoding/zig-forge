//! Like what ../lib/convert-build.sh writes, with the HTTP client added.
//! Links no libc on Linux; see ../GUIDE.md.
const std = @import("std");

const tool = "zcurl";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // macOS has no stable system call interface, so only there libSystem is used.
    const libc = target.result.os.tag != .linux;
    const strip = b.option(bool, "strip", "Leave out symbols and debug information") orelse false;

    const core = b.createModule(.{
        .root_source_file = b.path("../lib/core/core.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
        .strip = strip,
    });
    const http = b.createModule(.{
        .root_source_file = b.path("../../programs/http_sentinel/src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
        .strip = strip,
    });
    http.addAnonymousImport("zig_inflate", .{ .root_source_file = b.path("../../programs/zig_inflate/src/lib.zig") });
    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
        .strip = strip,
        .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "http-sentinel", .module = http } },
    });
    const exe = b.addExecutable(.{ .name = tool, .root_module = root });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
    b.step("run", "Run " ++ tool).dependOn(&run.step);

    const step = b.step("test", "Run the unit tests and the comparison with curl");
    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = root })).step);
    // The comparison runs the built program next to curl.
    const options = b.addOptions();
    options.addOptionPath("zcurl_exe", exe.getEmittedBin());
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/gnu_parity_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    tests.root_module.addOptions("build_options", options);
    step.dependOn(&b.addRunArtifact(tests).step);
    const strict = b.addSystemCommand(&.{"bash"});
    strict.addFileArg(b.path("test/strict.sh"));
    strict.addArtifactArg(exe);
    strict.addArg(@import("builtin").zig_version_string);
    step.dependOn(&strict.step);
}
