const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // On aarch64 Zig 0.17.0's own backend does not finish compiling zig_js and takes memory until
    // the machine has none left.
    const llvm = true;
    const lld = target.result.ofmt == .elf;
    const zf = b.dependency("zfont", .{ .target = target, .optimize = optimize });
    const zr = b.dependency("zraster", .{ .target = target, .optimize = optimize });
    const fonts = b.createModule(.{ .root_source_file = b.path("fonts/fonts.zig"), .target = target, .optimize = optimize });

    // The page engine: no network, no files, no libc.
    const core = b.addModule("zbrowse_core", .{ .root_source_file = b.path("src/core.zig"), .target = target, .optimize = optimize });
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
    const exe = b.addExecutable(.{ .name = "zbrowse", .root_module = exe_mod, .use_llvm = llvm, .use_lld = lld });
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
