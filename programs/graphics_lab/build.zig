const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

const pieces = [_]struct { []const u8, []const u8 }{
    .{ "marbles", "A path tracer: CPU with 8 lanes or 1, and GPU" },
    .{ "ink", "A fluid to stir: pigment in water, on the CPU" },
    .{ "island", "A small world drawn by a software rasterizer" },
    .{ "mycelium", "A million agents growing threads, on the GPU" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // These programs exist to be fast, so an unoptimized build has to be asked for.
    const optimize = b.option(Optimize, "optimize", "Optimization mode (fast)") orelse Optimize.ReleaseFast;
    const zraster = b.dependency("zraster", .{ .target = target, .optimize = optimize }).module("zraster");
    const zwin = b.dependency("zwin", .{ .target = target, .optimize = optimize }).module("zwin");

    for (pieces) |p| {
        const exe = b.addExecutable(.{ .name = p[0], .root_module = module(b, b.fmt("src/{s}.zig", .{p[0]}), target, optimize, zraster, zwin) });
        b.installArtifact(exe);
        const run = b.addRunArtifact(exe);
        if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
        b.step(p[0], p[1]).dependOn(&run.step);
    }

    const bench = b.addExecutable(.{ .name = "bench", .root_module = module(b, "src/bench.zig", target, optimize, zraster, zwin) });
    const run_bench = b.addRunArtifact(bench);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_bench.addPassthruArgs() else if (b.args) |a| run_bench.addArgs(a);
    b.step("bench", "Time every piece: one lane and eight, one thread and many, CPU and GPU").dependOn(&run_bench.step);

    // Safety checks on, optimizer on: the pictures are the ones the programs draw.
    const update = b.option(bool, "update-goldens", "Rewrite goldens/ from the current pictures; look at them") orelse false;
    const opts = b.addOptions();
    opts.addOption(bool, "update_goldens", update);
    const suite = module(b, "src/tests.zig", target, Optimize.ReleaseSafe, zraster, zwin);
    suite.addOptions("build_options", opts);
    const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = suite }));
    // The goldens are read from here at run time, so a cached result may be stale.
    run_tests.setCwd(b.path("."));
    run_tests.has_side_effects = true;
    b.step("test", "Unit tests, and headless runs against the golden pictures").dependOn(&run_tests.step);
}

fn module(b: *std.Build, root: []const u8, target: std.Build.ResolvedTarget, optimize: Optimize, zraster: *std.Build.Module, zwin: *std.Build.Module) *std.Build.Module {
    const m = b.createModule(.{ .root_source_file = b.path(root), .target = target, .optimize = optimize, .link_libc = true });
    m.addImport("zraster", zraster);
    m.addImport("zwin", zwin);
    m.addImport("zplay_cpu", b.dependency("zplay", .{ .target = target, .optimize = optimize }).module("zplay_cpu"));
    return m;
}
