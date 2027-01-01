const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const update_goldens = b.option(bool, "update-goldens", "Rewrite goldens/ (PNG and manifest) from the current renderer") orelse false;
    const quick = b.option(bool, "quick", "Fewer random seeds, no scale 2 session, no freestanding check (for tools/mutate.py)") orelse false;

    const deps = Deps.get(b, target, optimize);
    // For the process in zigix-os (`userspace/zcomp`): the core, and what its clients use.
    const mod = b.addModule("zcomp", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    deps.wire(mod);
    const client = b.addModule("zcomp_client", .{ .root_source_file = b.path("src/client.zig"), .target = target, .optimize = optimize });
    deps.wire(client);
    const demo = b.addModule("zcomp_demo", .{ .root_source_file = b.path("src/demo.zig"), .target = target, .optimize = optimize });
    deps.wire(demo);
    demo.addImport("zcomp_client", client);
    const login = b.addModule("zcomp_login", .{ .root_source_file = b.path("src/login.zig"), .target = target, .optimize = optimize });
    deps.wire(login);
    login.addImport("zcomp_client", client);
    login.addImport("accounts", accountFiles(b, target, optimize));

    const panel = b.addModule("zcomp_panel", .{ .root_source_file = b.path("src/panel.zig"), .target = target, .optimize = optimize });
    deps.wire(panel);
    panel.addImport("zcomp_client", client);

    const test_step = b.step("test", "Unit, rule, property and golden tests; freestanding compile check");

    const unit_mod = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    deps.wire(unit_mod);
    const unit = b.addTest(.{ .root_module = unit_mod });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    const opts = b.addOptions();
    opts.addOption(bool, "update_goldens", update_goldens);
    opts.addOption(bool, "quick", quick);
    const suite_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    deps.wire(suite_mod);
    suite_mod.addImport("zcomp", mod);
    suite_mod.addImport("zcomp_client", client);
    suite_mod.addImport("zcomp_demo", demo);
    suite_mod.addImport("zcomp_login", login);
    suite_mod.addImport("accounts", login.import_table.get("accounts").?);
    suite_mod.addImport("zcomp_panel", panel);
    suite_mod.addImport("zraster_testing", deps.zraster_testing.?);
    suite_mod.addImport("goldens", goldenFiles(b));
    suite_mod.addOptions("build_options", opts);
    const suite = b.addTest(.{ .root_module = suite_mod });
    const run_suite = b.addRunArtifact(suite);
    run_suite.setCwd(b.path("."));
    if (update_goldens) run_suite.has_side_effects = true;
    test_step.dependOn(&run_suite.step);

    const bench_mod = b.createModule(.{ .root_source_file = b.path("src/testing/bench.zig"), .target = target, .optimize = optimize, .link_libc = true });
    deps.wire(bench_mod);
    for (suite_mod.import_table.keys(), suite_mod.import_table.values()) |name, m| if (bench_mod.import_table.get(name) == null) bench_mod.addImport(name, m);
    const bench = b.addRunArtifact(b.addTest(.{ .root_module = bench_mod }));
    bench.has_side_effects = true;
    b.step("bench", "Time a dragged window, a window drawn whole, and the menu (with -Doptimize=ReleaseFast)").dependOn(&bench.step);

    const fs_step = freestandingCheck(b);
    if (!quick) test_step.dependOn(fs_step);
    b.getInstallStep().dependOn(fs_step);
}

/// What may be in the account files, by the code that writes them.
fn accountFiles(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("../../zig_core_utils/zuseradd/src/accounts.zig"), .target = target, .optimize = optimize });
}

/// The Layer 3 libraries, for one target. zui brings the zraster and zfont it was built with,
/// so there is one instance of each type.
const Deps = struct {
    zraster: *std.Build.Module,
    zraster_testing: ?*std.Build.Module,
    zfont: *std.Build.Module,
    bundled: *std.Build.Module,
    zwp: *std.Build.Module,
    zui: *std.Build.Module,

    fn get(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) Deps {
        const zr = b.dependency("zraster", .{ .target = target, .optimize = optimize });
        const zf = b.dependency("zfont", .{ .target = target, .optimize = optimize });
        return .{
            .zraster = zr.module("zraster"),
            .zraster_testing = if (target.result.os.tag == .freestanding) null else zr.module("zraster_testing"),
            .zfont = zf.module("zfont"),
            .bundled = zf.module("zfont_bundled"),
            .zwp = b.dependency("zwp", .{ .target = target, .optimize = optimize }).module("zwp"),
            .zui = b.dependency("zui", .{ .target = target, .optimize = optimize }).module("zui"),
        };
    }

    fn wire(d: Deps, m: *std.Build.Module) void {
        m.addImport("zraster", d.zraster);
        m.addImport("zfont", d.zfont);
        m.addImport("zfont_bundled", d.bundled);
        m.addImport("zwp", d.zwp);
        m.addImport("zui", d.zui);
    }
};

/// The golden manifest and the session script, embedded at compile time, so a change to either
/// changes the test binary.
fn goldenFiles(b: *std.Build) *std.Build.Module {
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(b.path("goldens/manifest.txt"), "manifest.txt");
    _ = wf.addCopyFile(b.path("goldens/shown.txt"), "shown.txt");
    _ = wf.addCopyFile(b.path("goldens/session.txt"), "session.txt");
    _ = wf.addCopyFile(b.path("goldens/login.txt"), "login.txt");
    const root = wf.add("goldens.zig",
        \\pub const manifest = @embedFile("manifest.txt");
        \\pub const shown = @embedFile("shown.txt");
        \\pub const session = @embedFile("session.txt");
        \\pub const login = @embedFile("login.txt");
        \\
    );
    return b.createModule(.{ .root_source_file = root });
}

/// Generate the core, the client and the demos for x86_64-freestanding and
/// aarch64-freestanding, so an OS call, libc or `std.fs` use in them fails the build.
fn freestandingCheck(b: *std.Build) *std.Build.Step {
    const step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    const small = std.builtin.OptimizeMode.ReleaseSmall;
    const arches = [_]std.Target.Cpu.Arch{ .x86_64, .aarch64 };
    for (arches) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const d = Deps.get(b, t, small);
        const core = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = t, .optimize = small });
        const client = b.createModule(.{ .root_source_file = b.path("src/client.zig"), .target = t, .optimize = small });
        const demo = b.createModule(.{ .root_source_file = b.path("src/demo.zig"), .target = t, .optimize = small });
        const login = b.createModule(.{ .root_source_file = b.path("src/login.zig"), .target = t, .optimize = small });
        const panel = b.createModule(.{ .root_source_file = b.path("src/panel.zig"), .target = t, .optimize = small });
        const m = b.createModule(.{ .root_source_file = b.path("src/freestanding.zig"), .target = t, .optimize = small });
        for ([_]*std.Build.Module{ core, client, demo, login, panel, m }) |x| d.wire(x);
        demo.addImport("zcomp_client", client);
        login.addImport("zcomp_client", client);
        login.addImport("accounts", accountFiles(b, t, small));
        panel.addImport("zcomp_client", client);
        m.addImport("zcomp_panel", panel);
        m.addImport("zcomp_login", login);
        m.addImport("zcomp", core);
        m.addImport("zcomp_client", client);
        m.addImport("zcomp_demo", demo);
        const obj = b.addObject(.{ .name = b.fmt("zcomp-{s}-freestanding", .{@tagName(arch)}), .root_module = m });
        const install = b.addInstallArtifact(obj, .{ .dest_dir = .{ .override = .{ .custom = "freestanding" } } });
        step.dependOn(&install.step);
    }
    return step;
}
