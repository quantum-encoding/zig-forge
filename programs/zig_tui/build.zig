const std = @import("std");

/// Conformance recordings from programs/zig_agent used as realistic agent input: the
/// ScriptedAgent replays them in the test suite and in `zigix_agent --demo`.
const scenario_files = [_][]const u8{
    "plain_text/events.jsonl",
    "thinking/events.jsonl",
    "tool_call_one/events.jsonl",
    "tool_calls_parallel/events.jsonl",
    "tool_error/events.jsonl",
    "builtins_tour/events.jsonl",
    "approval_allow/events.1.jsonl",
    "approval_allow/events.2.jsonl",
    "approval_deny/events.1.jsonl",
    "approval_deny/events.2.jsonl",
    "tier_change_mid_turn/events.1.jsonl",
    "tier_change_mid_turn/events.2.jsonl",
    "usage_cache/events.jsonl",
    "ffi_cancel/events.jsonl",
    "ffi_steer_mid_turn/events.jsonl",
    "ffi_steer_queued/events.jsonl",
    "session_resume/events.1.jsonl",
    "session_resume/events.2.jsonl",
    "provider_error/events.jsonl",
    "provider_retry/events.jsonl",
    "max_tokens/events.jsonl",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Linux builds use raw syscalls (src/platform/platform.zig) and need no libc, so a
    // `*-linux-none` target is a static binary; macOS links libSystem.
    const libc: ?bool = if (target.result.os.tag == .linux) null else true;

    const zig_agent_lib = b.option([]const u8, "zig-agent-lib", "Link this libzig_agent.a instead of building the runtime from ../zig_agent");
    const zig_db_dir = b.option([]const u8, "zig-db", "Path to programs/zig_db: build the zig_db storage adapter (zigix_agent --history FILE)");
    const golden_dump = b.option(bool, "golden-dump", "Print every golden screen the suite renders (tools/update_goldens.py)") orelse false;

    // Main library module — exposed as a consumable module for other
    // in-tree projects (`@import("zig_tui")`).
    const lib_mod = b.addModule("zig_tui", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    });

    const scenarios = scenarioModule(b);

    const options = b.addOptions();
    options.addOption(bool, "zig_db", zig_db_dir != null);
    options.addOption(bool, "golden_dump", golden_dump);

    // Demo application
    const demo = b.addExecutable(.{
        .name = "tui-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/demo.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    demo.root_module.addImport("zig_tui", lib_mod);
    b.installArtifact(demo);

    // The agent terminal frontend.
    const zig_db = if (zig_db_dir) |dir| zigDbModule(b, dir, target, optimize) else null;
    const exe = addTuiExe(b, target, optimize, libc, scenarios, options, zig_agent_lib);
    if (zig_db) |m| exe.root_module.addImport("zig_db", m);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_cmd.addPassthruArgs() else if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run zigix_agent (pass --demo for the scripted agent)");
    run_step.dependOn(&run_cmd.step);

    const demo_run = b.addRunArtifact(demo);
    const demo_step = b.step("run-demo", "Run the widget demo application");
    demo_step.dependOn(&demo_run.step);

    // `zig build cross`: zigix_agent for the three supported targets, under zig-out/cross/.
    const cross_step = b.step("cross", "Build zigix_agent for aarch64-macos, x86_64-linux-none and aarch64-linux-none");
    const v26: std.Target.Query.OsVersion = .{ .semver = .{ .major = 26, .minor = 0, .patch = 0 } };
    const cross_targets = [_]struct { name: []const u8, query: std.Target.Query }{
        .{ .name = "aarch64-macos.26.0", .query = .{ .cpu_arch = .aarch64, .os_tag = .macos, .os_version_min = v26 } },
        .{ .name = "x86_64-linux-none", .query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .none } },
        .{ .name = "aarch64-linux-none", .query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .none } },
    };
    for (cross_targets) |ct| {
        const triple = ct.name;
        const t = b.resolveTargetQuery(ct.query);
        const t_libc: ?bool = if (t.result.os.tag == .linux) null else true;
        const cross_exe = addTuiExe(b, t, optimize, t_libc, scenarioModule(b), options, null);
        if (zig_db_dir) |dir| cross_exe.root_module.addImport("zig_db", zigDbModule(b, dir, t, optimize));
        const install = b.addInstallArtifact(cross_exe, .{ .dest_dir = .{ .override = .{ .custom = b.fmt("cross/{s}", .{triple}) } } });
        cross_step.dependOn(&install.step);
    }

    // Tests: the framework, the agent host, the headless golden suite, the renderer
    // property (against the in-tree VT and against zterm_plex's emulator).
    const zterm = b.createModule(.{
        .root_source_file = b.path("../zterm_plex/src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addImport("scenarios", scenarios);
    test_mod.addImport("zterm_vt", zterm);
    test_mod.addImport("z_mark", zMark(b));
    test_mod.addOptions("build_options", options);
    if (zig_db) |m| test_mod.addImport("zig_db", m);
    const lib_tests = b.addTest(.{ .root_module = test_mod });
    const run_lib_tests = b.addRunArtifact(lib_tests);
    const test_step = b.step("test", "Run unit tests, the golden suite and the renderer property");
    test_step.dependOn(&run_lib_tests.step);
}

fn addTuiExe(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    libc: ?bool,
    scenarios: *std.Build.Module,
    options: *std.Build.Step.Options,
    zig_agent_lib: ?[]const u8,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    });
    mod.addImport("scenarios", scenarios);
    mod.addImport("z_mark", zMark(b));
    mod.addOptions("build_options", options);
    if (zig_agent_lib) |path| {
        mod.addObjectFile(.{ .cwd_relative = path });
    } else {
        mod.linkLibrary(b.dependency("zig_agent", .{ .target = target, .optimize = optimize }).artifact("zig_agent"));
    }
    return b.addExecutable(.{ .name = "zigix_agent", .root_module = mod });
}

/// The shape of the Zigix Z, which the desktop's toolkit draws from the same file.
fn zMark(b: *std.Build) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("../zui/src/z_mark.zig") });
}

/// zig_db as a module, from its source directory (`-Dzig-db=../zig_db`).
fn zigDbModule(b: *std.Build, dir: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const opts = b.addOptions();
    opts.addOption([]const u8, "mutation", "none");
    const m = b.createModule(.{
        .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ dir, "src", "root.zig" }) },
        .target = target,
        .optimize = optimize,
        .link_libc = if (target.result.os.tag == .linux) false else null,
    });
    m.addImport("zig_db_options", opts.createModule());
    return m;
}

/// A module embedding the conformance recordings: `scenarios.get("thinking/events.jsonl")`.
fn scenarioModule(b: *std.Build) *std.Build.Module {
    const wf = b.addWriteFiles();
    var src: std.ArrayListUnmanaged(u8) = .empty;
    src.appendSlice(b.allocator, "pub const files = [_]struct { name: []const u8, bytes: []const u8 }{\n") catch @panic("OOM");
    for (scenario_files) |name| {
        _ = wf.addCopyFile(b.path(b.fmt("../zig_agent/conformance/scenarios/{s}", .{name})), name);
        src.appendSlice(b.allocator, b.fmt("    .{{ .name = \"{s}\", .bytes = @embedFile(\"{s}\") }},\n", .{ name, name })) catch @panic("OOM");
    }
    src.appendSlice(b.allocator,
        \\};
        \\
        \\pub fn get(name: []const u8) []const u8 {
        \\    for (files) |f| {
        \\        if (@import("std").mem.eql(u8, f.name, name)) return f.bytes;
        \\    }
        \\    @panic("scenario not embedded; add it to build.zig scenario_files");
        \\}
        \\
    ) catch @panic("OOM");
    const root = wf.add("scenarios.zig", src.items);
    return b.createModule(.{ .root_source_file = root });
}
