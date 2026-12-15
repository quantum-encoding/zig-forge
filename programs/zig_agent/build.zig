const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const os_tag = target.result.os.tag;
    // libSystem on Apple targets; the Linux builds are static with no libc.
    const link_libc = os_tag.isDarwin();
    // Debug builds that link libc go through LLD (glibc >= 2.44 .sframe relocations).
    const use_lld = os_tag == .linux;

    const hs = b.createModule(.{
        .root_source_file = b.path("../http_sentinel/src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    const toml = b.createModule(.{
        .root_source_file = b.path("../zig_toml/src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });

    const agent = b.addModule("zig_agent", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = link_libc,
    });
    agent.addImport("http_sentinel", hs);

    // C ABI: libzig_agent.a + include/zig_agent.h.
    const ffi_mod = b.createModule(.{
        .root_source_file = b.path("src/ffi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = link_libc,
    });
    ffi_mod.addImport("zig_agent", agent);
    const lib = b.addLibrary(.{ .name = "zig_agent", .linkage = .static, .root_module = ffi_mod });
    b.installArtifact(lib);
    b.installFile("include/zig_agent.h", "include/zig_agent.h");

    const cli = exe(b, "zig-agent", "cli/main.zig", target, optimize, link_libc, use_lld, &.{.{ "zig_agent", agent }});
    const os_mod = b.createModule(.{ .root_source_file = b.path("src/os.zig"), .target = target, .optimize = optimize, .link_libc = link_libc });
    const replay = exe(b, "zig-agent-replay", "conformance/replay.zig", target, optimize, link_libc, use_lld, &.{ .{ "zig_toml", toml }, .{ "agent_os", os_mod } });
    const ffi_driver = exe(b, "zig-agent-ffi-driver", "conformance/ffi_driver.zig", target, optimize, link_libc, use_lld, &.{.{ "zig_agent_ffi", ffi_mod }});
    const selftest = exe(b, "zig-agent-selftest", "selftest/main.zig", target, optimize, link_libc, use_lld, &.{ .{ "zig_agent", agent }, .{ "zig_agent_ffi", ffi_mod } });
    _ = selftest;

    // zig build conformance: replay every recorded scenario against the CLI
    // and the C ABI, behind the loopback-only guard.
    const run = b.addRunArtifact(replay);
    run.addArg("--scenarios");
    run.addDirectoryArg(b.path("conformance/scenarios"));
    run.addArg("--cli");
    run.addArtifactArg(cli);
    run.addArg("--ffi-driver");
    run.addArtifactArg(ffi_driver);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
    run.has_side_effects = true;
    b.step("conformance", "Replay the 37 recorded scenarios against zig-agent").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = agent, .use_llvm = if (use_lld) true else null, .use_lld = if (use_lld) true else null });
    const replay_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("conformance/replay.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = link_libc,
        .imports = &.{ .{ .name = "zig_toml", .module = toml }, .{ .name = "agent_os", .module = os_mod } },
    }), .use_llvm = if (use_lld) true else null, .use_lld = if (use_lld) true else null });
    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(replay_tests).step);
}

fn exe(
    b: *std.Build,
    name: []const u8,
    root: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    link_libc: bool,
    use_lld: bool,
    imports: []const struct { []const u8, *std.Build.Module },
) *std.Build.Step.Compile {
    const m = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
        .link_libc = link_libc,
    });
    for (imports) |imp| m.addImport(imp[0], imp[1]);
    const e = b.addExecutable(.{
        .name = name,
        .root_module = m,
        .use_llvm = if (use_lld) true else null,
        .use_lld = if (use_lld) true else null,
    });
    b.installArtifact(e);
    return e;
}
