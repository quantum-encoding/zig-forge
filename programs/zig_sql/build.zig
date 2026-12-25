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
    slt_run.addPassthruArgs();
    b.step("slt", "Run sqllogictest scripts (args: files)").dependOn(&slt_run.step);

    const test_step = b.step("test", "Unit and anchor tests");
    const unit = b.addTest(.{ .root_module = mod, .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(unit).step);
}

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
