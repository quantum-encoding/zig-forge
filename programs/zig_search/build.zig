const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

const Setup = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,

    /// The library and what it is built on, all in one mode.
    fn core(s: Setup, optimize: std.builtin.OptimizeMode) struct { search: *std.Build.Module, db: *std.Build.Module } {
        const b = s.b;
        const db = b.createModule(.{ .root_source_file = b.path("../zig_db/src/root.zig"), .target = s.target, .optimize = optimize, .link_libc = if (s.target.result.os.tag == .linux) false else null });
        const options = b.addOptions();
        options.addOption([]const u8, "mutation", "none");
        db.addImport("zig_db_options", options.createModule());
        const shape = b.createModule(.{ .root_source_file = b.path("../zig_shape/src/root.zig"), .target = s.target, .optimize = optimize });
        const search = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = s.target, .optimize = optimize });
        search.addImport("zig_db", db);
        search.addImport("zig_shape", shape);
        return .{ .search = search, .db = db };
    }

    fn user(s: Setup, root: []const u8, optimize: std.builtin.OptimizeMode) *std.Build.Module {
        const c = s.core(optimize);
        const m = s.b.createModule(.{ .root_source_file = s.b.path(root), .target = s.target, .optimize = optimize });
        m.addImport("zig_search", c.search);
        m.addImport("zig_db", c.db);
        return m;
    }
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const s: Setup = .{ .b = b, .target = target };
    const linux = target.result.os.tag == .linux;

    const core = s.core(optimize);
    b.modules.put(b.graph.arena, "zig_search", core.search) catch @panic("OOM");
    b.modules.put(b.graph.arena, "zig_db", core.db) catch @panic("OOM");

    const exe = b.addExecutable(.{ .name = "zsearch", .root_module = s.user("src/main.zig", optimize), .use_llvm = true, .use_lld = if (linux) true else null });
    b.installArtifact(exe);

    const test_step = b.step("test", "All tests");
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};
    const unit = b.addTest(.{ .name = "unit", .root_module = s.core(Optimize.ReleaseSafe).search, .filters = filters, .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(unit).step);
    const cli = b.addTest(.{ .name = "cli", .root_module = s.user("src/main.zig", Optimize.ReleaseSafe), .filters = filters, .use_llvm = true });
    const run_cli = b.addRunArtifact(cli);
    test_step.dependOn(&run_cli.step);
    b.step("test-cli", "Only the tests in src/main.zig").dependOn(&run_cli.step);
    for ([_][]const u8{ "unicode", "oracle", "model", "crash", "hostile", "syntax", "vectors" }) |name| {
        const m = s.user(b.fmt("tests/{s}.zig", .{name}), Optimize.ReleaseSafe);
        const t = b.addTest(.{ .name = name, .root_module = m, .filters = filters, .use_llvm = true });
        const run = b.addRunArtifact(t);
        test_step.dependOn(&run.step);
        b.step(b.fmt("test-{s}", .{name}), b.fmt("Only tests/{s}.zig", .{name})).dependOn(&run.step);
    }

    // Everything in one program: for tools/mutate.py, which builds it many times.
    const all = b.addTest(.{ .name = "all", .root_module = s.user("tests/all.zig", Optimize.ReleaseSafe), .filters = filters, .use_llvm = true });
    const all_step = b.step("test-all", "The suites in tests/ as one program, and those of the command line tool");
    all_step.dependOn(&b.addRunArtifact(all).step);
    all_step.dependOn(&run_cli.step);

    const fuzz = b.addExecutable(.{ .name = "zig-search-fuzz", .root_module = s.user("tests/fuzz.zig", Optimize.ReleaseSafe), .use_llvm = true });
    const run_fuzz = b.addRunArtifact(fuzz);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_fuzz.addPassthruArgs();
    b.step("fuzz", "Damaged records without end: -- SECONDS [SEED]").dependOn(&run_fuzz.step);

    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const free: Setup = .{ .b = b, .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }) };
        const obj = b.addObject(.{ .name = b.fmt("zig-search-{t}-freestanding", .{arch}), .root_module = free.user("tests/freestanding.zig", Optimize.ReleaseSmall) });
        // Installed, so that code is generated and not only analysed.
        test_step.dependOn(&b.addInstallFile(obj.getEmittedBin(), b.fmt("check/zig-search-{t}.o", .{arch})).step);
    }
}
