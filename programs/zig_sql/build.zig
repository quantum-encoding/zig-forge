const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = engine(b, target, optimize);
    b.modules.put(b.graph.arena, "zig_sql", mod) catch @panic("OOM");

    // The shell: `zig build` installs zig-out/bin/zig-sql.
    const shell = program(b, "zig-sql", "src/shell.zig", target, optimize, mod);
    b.installArtifact(shell);

    // The sqllogictest runner: `zig build slt -- FILE...`, always optimised.
    const fast = engine(b, target, Optimize.ReleaseFast);
    const slt = program(b, "zig-sql-slt", "src/slt.zig", target, Optimize.ReleaseFast, fast);
    b.step("slt-tool", "Install zig-sql-slt, the sqllogictest runner").dependOn(&b.addInstallArtifact(slt, .{}).step);
    const slt_run = b.addRunArtifact(slt);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) slt_run.addPassthruArgs() else if (b.args) |a| slt_run.addArgs(a);
    b.step("slt", "Run sqllogictest scripts (args: files)").dependOn(&slt_run.step);

    const test_options = b.addOptions();
    test_options.addOption(bool, "soak", b.option(bool, "soak", "Tests run the long fuzz and crash loops") orelse false);
    test_options.addOption(u64, "seed", b.option(u64, "seed", "First seed of the fuzz and crash loops") orelse 1);
    mod.addImport("test_options", test_options.createModule());

    const test_step = b.step("test", "Unit, golden, crash and hostile-input tests, sqllogictest scripts, freestanding check");
    const unit = b.addTest(.{ .root_module = mod, .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    // sqllogictest scripts kept in the tree (src/testdata/SOURCES.md). All records must pass.
    const checked = b.addRunArtifact(program(b, "zig-sql-slt-check", "src/slt.zig", target, optimize, mod));
    for (scripts) |s| checked.addFileArg(b.path(b.fmt("src/testdata/slt/{s}.test", .{s})));
    checked.expectStdErrEqual("TOTAL scripts 8 clean 8 passed 1372 failed 0 skipped 3\n");
    test_step.dependOn(&checked.step);

    // The shell finds the ends of statements itself. sqlite3 3.55.0 prints the same.
    const typed = b.addRunArtifact(shell);
    typed.setStdIn(.{ .bytes = @embedFile("src/testdata/shell.sql") });
    typed.expectStdOutEqual("1\n3\n3\n5\n6\n8|a--b;|1\n");
    typed.expectExitCode(1);
    test_step.dependOn(&typed.step);

    // The core must compile without an operating system.
    const bare_step = b.step("freestanding", "Compile the core for x86_64- and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const m = b.createModule(.{ .root_source_file = b.path("src/freestanding.zig"), .target = t, .optimize = Optimize.ReleaseSmall });
        m.addImport("zig_sql", engine(b, t, Optimize.ReleaseSmall));
        bare_step.dependOn(&b.addObject(.{ .name = b.fmt("zig_sql-{t}", .{arch}), .root_module = m }).step);
    }
    test_step.dependOn(bare_step);
}

const scripts = [_][]const u8{ "select1", "in1", "in2", "slt_lang_update", "slt_lang_replace", "slt_lang_dropindex", "slt_lang_droptable", "slt_lang_dropview" };

fn engine(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const m = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    m.addImport("zig_db", b.dependency("zig_db", .{ .target = target, .optimize = optimize }).module("zig_db"));
    return m;
}

fn program(b: *std.Build, name: []const u8, root: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, mod: *std.Build.Module) *std.Build.Step.Compile {
    const m = b.createModule(.{ .root_source_file = b.path(root), .target = target, .optimize = optimize });
    m.addImport("zig_sql", mod);
    return b.addExecutable(.{ .name = name, .root_module = m, .use_llvm = true });
}
