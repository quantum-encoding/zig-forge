const std = @import("std");

// On aarch64 Zig 0.17.0's own backend does not finish compiling zig_js and takes memory until
// the machine has none left.
const llvm = true;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const lld = target.result.ofmt == .elf;
    const p = parts(b, target, optimize, "zbrowse_core");
    const core, const exe, const http, const zr, const zw = .{ p.core, p.exe, p.http, p.zr, p.zw };
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
    b.step("run", "Open the browser").dependOn(&run.step);

    const filter = b.option([]const u8, "filter", "Run only the tests whose name contains this");
    const test_step = b.step("test", "Conformance, unit, hostile-input and golden tests");
    const opts = b.addOptions();
    opts.addOption(usize, "rounds", b.option(usize, "rounds", "Damaged pages to try (default 300)") orelse 300);
    opts.addOption(u64, "seed", b.option(u64, "seed", "Seed for the damaged pages and for scripts that misuse the page") orelse 1);
    opts.addOption(bool, "trace", b.option(bool, "trace", "Name what a script misuses before it does") orelse false);
    const options = opts.createModule();
    core.addImport("build_options", options);
    const unit = b.addTest(.{ .root_module = core, .use_llvm = llvm, .use_lld = lld, .filters = if (filter) |f| b.dupeStrings(&.{f}) else &.{} });
    const run_unit = b.addRunArtifact(unit);
    run_unit.setCwd(b.path("."));
    test_step.dependOn(&run_unit.step);
    const pick = b.addTest(.{ .name = "pick", .root_module = core, .use_llvm = llvm, .use_lld = lld, .test_runner = .{ .path = b.path("tools/pick_runner.zig"), .mode = .simple } });
    const run_pick = b.addRunArtifact(pick);
    run_pick.setCwd(b.path("."));
    run_pick.has_side_effects = true;
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_pick.addPassthruArgs() else if (b.args) |a| run_pick.addArgs(a);
    b.step("pick", "Run the unit tests whose names contain one of the arguments").dependOn(&run_pick.step);

    const update = b.option(bool, "update-goldens", "Rewrite goldens/ from the current renderer; look at the PNGs") orelse false;
    opts.addOption(bool, "update_goldens", update);
    const suite_mod = b.createModule(.{ .root_source_file = b.path("src/tests.zig"), .target = target, .optimize = optimize, .link_libc = true });
    suite_mod.addImport("zbrowse_core", core);
    suite_mod.addImport("zraster", zr.module("zraster"));
    suite_mod.addImport("zraster_testing", zr.module("zraster_testing"));
    suite_mod.addImport("zwin", zw.module("zwin"));
    suite_mod.addImport("http-sentinel", http.module("http-sentinel"));
    suite_mod.addImport("build_options", options);
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(b.path("goldens/manifest.txt"), "manifest.txt");
    suite_mod.addImport("goldens", b.createModule(.{ .root_source_file = wf.add("goldens.zig", "pub const manifest = @embedFile(\"manifest.txt\");\n") }));
    const suite = b.addTest(.{ .root_module = suite_mod, .use_llvm = llvm, .use_lld = lld, .filters = if (filter) |f| b.dupeStrings(&.{f}) else &.{} });
    const run_suite = b.addRunArtifact(suite);
    run_suite.setCwd(b.path("."));
    if (update) run_suite.has_side_effects = true;
    test_step.dependOn(&run_suite.step);

    // In an optimised browser, whatever the rest is built as: there are thousands of pages.
    const wpt_step = b.step("wpt", "Run the web-platform-tests of testdata/wpt");
    const safe = std.builtin.OptimizeMode.ReleaseSafe;
    const wpt = b.addExecutable(.{
        .name = "wpt",
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/wpt.zig"), .target = target, .optimize = optimize }),
        .use_llvm = llvm,
        .use_lld = lld,
    });
    const run_wpt = b.addRunArtifact(wpt);
    // No part of the browser: it lets a page ask other ports of this computer.
    const quick = if (optimize == safe) p else parts(b, target, safe, null);
    const wpt_page = b.createModule(.{ .root_source_file = b.path("src/wpt_page.zig"), .target = target, .optimize = safe });
    wpt_page.addImport("zbrowse_core", quick.core);
    wpt_page.addImport("zraster", quick.zr.module("zraster"));
    wpt_page.addImport("http-sentinel", quick.http.module("http-sentinel"));
    const wpt_page_exe = b.addExecutable(.{ .name = "wpt-page", .root_module = wpt_page, .use_llvm = llvm, .use_lld = lld });
    run_wpt.addArtifactArg(wpt_page_exe);
    const wpt_tools = b.step("wpt-tools", "Install what runs the web-platform-tests into zig-out/wpt, to look at one by hand");
    for ([_]*std.Build.Step.Compile{ wpt, wpt_page_exe }) |x| wpt_tools.dependOn(&b.addInstallArtifact(x, .{ .dest_dir = .{ .override = .{ .custom = "wpt" } } }).step);
    run_wpt.addDirectoryArg(b.path("testdata/wpt"));
    run_wpt.has_side_effects = true;
    if (b.option(bool, "update-wpt", "Rewrite testdata/wpt/results.txt; new failures need a reason") orelse false) run_wpt.addArg("--update");
    if (b.option([]const u8, "wpt", "Only the web-platform-tests whose path contains this")) |x| run_wpt.addArg(b.fmt("--only={s}", .{x}));
    wpt_step.dependOn(&run_wpt.step);
    if (filter == null) test_step.dependOn(wpt_step);
    const wpt_test = b.addTest(.{ .root_module = wpt.root_module, .use_llvm = llvm, .use_lld = lld, .filters = if (filter) |f| b.dupeStrings(&.{f}) else &.{} });
    test_step.dependOn(&b.addRunArtifact(wpt_test).step);

    const bare_step = b.step("freestanding", "Compile the page engine for targets without an operating system");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const small = std.builtin.OptimizeMode.ReleaseSmall;
        const bf = b.dependency("zfont", .{ .target = t, .optimize = small });
        const br = b.dependency("zraster", .{ .target = t, .optimize = small });
        const bc = b.createModule(.{ .root_source_file = b.path("src/core.zig"), .target = t, .optimize = small });
        bc.addImport("zfont", bf.module("zfont"));
        bc.addImport("zfont_bundled", bf.module("zfont_bundled"));
        bc.addImport("zraster", br.module("zraster"));
        bc.addImport("zig_js", b.dependency("zig_js", .{ .target = t, .optimize = small }).module("zig_js"));
        bc.addImport("zig_inflate", b.createModule(.{ .root_source_file = b.path("../zig_inflate/src/lib.zig"), .target = t, .optimize = small }));
        bc.addImport("fonts", b.createModule(.{ .root_source_file = b.path("fonts/fonts.zig"), .target = t, .optimize = small }));
        const m = b.createModule(.{ .root_source_file = b.path("src/freestanding.zig"), .target = t, .optimize = small });
        m.addImport("zbrowse_core", bc);
        m.addImport("zraster", br.module("zraster"));
        const obj = b.addObject(.{ .name = b.fmt("zbrowse-{s}-freestanding", .{@tagName(arch)}), .root_module = m, .use_llvm = llvm });
        bare_step.dependOn(&b.addInstallArtifact(obj, .{ .dest_dir = .{ .override = .{ .custom = "freestanding" } } }).step);
    }
    test_step.dependOn(bare_step);
}

const Parts = struct { core: *std.Build.Module, exe: *std.Build.Step.Compile, http: *std.Build.Dependency, zr: *std.Build.Dependency, zw: *std.Build.Dependency };

/// The browser and what it is made of. `public`: the name other packages find the page engine by.
fn parts(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, public: ?[]const u8) Parts {
    const zf = b.dependency("zfont", .{ .target = target, .optimize = optimize });
    const zr = b.dependency("zraster", .{ .target = target, .optimize = optimize });
    const fonts = b.createModule(.{ .root_source_file = b.path("fonts/fonts.zig"), .target = target, .optimize = optimize });

    const core_options: std.Build.Module.CreateOptions = .{ .root_source_file = b.path("src/core.zig"), .target = target, .optimize = optimize };
    if (public != null) _ = b.addModule("zbrowse_reader", .{ .root_source_file = b.path("src/reader.zig"), .target = target, .optimize = optimize });
    // The page engine: no network, no files, no libc.
    const core = if (public) |name| b.addModule(name, core_options) else b.createModule(core_options);
    core.addImport("zfont", zf.module("zfont"));
    core.addImport("zfont_bundled", zf.module("zfont_bundled"));
    core.addImport("zraster", zr.module("zraster"));
    core.addImport("fonts", fonts);
    core.addImport("zig_js", b.dependency("zig_js", .{ .target = target, .optimize = optimize }).module("zig_js"));

    const http = b.dependency("http_sentinel", .{ .target = target, .optimize = optimize });
    // One file may be the root of one module only, so this is the module the HTTP client uses.
    core.addImport("zig_inflate", http.module("http-sentinel").import_table.get("zig_inflate").?);

    const zw = b.dependency("zwin", .{ .target = target, .optimize = optimize });
    const exe_mod = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    exe_mod.addImport("zbrowse_core", core);
    exe_mod.addImport("zraster", zr.module("zraster"));
    exe_mod.addImport("zwin", zw.module("zwin"));
    exe_mod.addImport("http-sentinel", http.module("http-sentinel"));
    const exe = b.addExecutable(.{ .name = "zbrowse", .root_module = exe_mod, .use_llvm = llvm, .use_lld = target.result.ofmt == .elf });
    return .{ .core = core, .exe = exe, .http = http, .zr = zr, .zw = zw };
}
