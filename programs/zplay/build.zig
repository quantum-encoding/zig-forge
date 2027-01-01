const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // A renderer without the optimizer is too slow to look at, so that has to be asked for.
    const optimize = b.option(Optimize, "optimize", "Optimization mode (fast)") orelse Optimize.ReleaseFast;
    const m = module(b, target, optimize, true);
    // The processor's part alone: thread pool, vector lanes and rasterizer.
    _ = b.addModule("zplay_cpu", .{ .root_source_file = b.path("src/cpu.zig"), .target = target, .optimize = optimize, .link_libc = true });

    const demo = b.addExecutable(.{ .name = "zplay-demo", .root_module = b.createModule(.{ .root_source_file = b.path("demo/main.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    demo.root_module.addImport("zplay", m);
    demo.root_module.addImport("zfont_bundled", b.dependency("zfont", .{ .target = target, .optimize = optimize }).module("zfont_bundled"));
    b.installArtifact(demo);
    const run = b.addRunArtifact(demo);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);
    b.step("demo", "Three toys on a board").dependOn(&run.step);

    const look = b.addExecutable(.{ .name = "zplay-view", .root_module = b.createModule(.{ .root_source_file = b.path("demo/view.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    look.root_module.addImport("zplay", m);
    b.installArtifact(look);
    const show = b.addRunArtifact(look);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) show.addPassthruArgs() else if (b.args) |a| show.addArgs(a);
    b.step("view", "Look at a .glb").dependOn(&show.step);

    const crowd = b.addExecutable(.{ .name = "zplay-crowd", .root_module = b.createModule(.{ .root_source_file = b.path("demo/crowd.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    crowd.root_module.addImport("zplay", m);
    b.installArtifact(crowd);

    // The pieces and how they move are the compositor's, which shows them.
    const mark = markOf(b, target, optimize);
    const logo = b.addExecutable(.{ .name = "zplay-logo", .root_module = b.createModule(.{ .root_source_file = b.path("examples/logo/main.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    logo.root_module.addImport("zplay", m);
    logo.root_module.addImport("zraster", b.dependency("zraster", .{ .target = target, .optimize = optimize }).module("zraster"));
    logo.root_module.addImport("zfont_bundled", b.dependency("zfont", .{ .target = target, .optimize = optimize }).module("zfont_bundled"));
    logo.root_module.addImport("mark", mark);
    b.step("logo", "The moving Z of the login screen").dependOn(&b.addInstallArtifact(logo, .{}).step);
    // Needs nothing of the engine, so it can be built for a machine that has no window system.
    const cost = b.addExecutable(.{ .name = "logo-cost", .root_module = b.createModule(.{ .root_source_file = b.path("examples/logo/cost.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    cost.root_module.addImport("zraster", b.dependency("zraster", .{ .target = target, .optimize = optimize }).module("zraster"));
    cost.root_module.addImport("mark", mark);
    b.step("logo-cost", "What drawing it live costs").dependOn(&b.addInstallArtifact(cost, .{}).step);

    // Safety checks on, optimizer on.
    const suite = module(b, target, Optimize.ReleaseSafe, false);
    const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = suite }));
    run_tests.has_side_effects = true;
    run_tests.setCwd(b.path("."));
    const step = b.step("test", "Unit tests, and Metal against the software renderer");
    step.dependOn(&run_tests.step);
    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = markOf(b, target, Optimize.ReleaseSafe) })).step);
}

fn markOf(b: *std.Build, target: std.Build.ResolvedTarget, optimize: Optimize) *std.Build.Module {
    const m = b.createModule(.{ .root_source_file = b.path("../zcomp/src/mark/root.zig"), .target = target, .optimize = optimize });
    m.addImport("zraster", b.dependency("zraster", .{ .target = target, .optimize = optimize }).module("zraster"));
    return m;
}

fn module(b: *std.Build, target: std.Build.ResolvedTarget, optimize: Optimize, public: bool) *std.Build.Module {
    const o = std.Build.Module.CreateOptions{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize, .link_libc = true };
    const m = if (public) b.addModule("zplay", o) else b.createModule(o);
    const zraster = b.dependency("zraster", .{ .target = target, .optimize = optimize }).module("zraster");
    m.addImport("zraster", zraster);
    // The browser's PNG and JPEG decoders, which need only zraster, without its other formats.
    const files = b.addWriteFiles();
    _ = files.addCopyFile(b.path("src/picture/image.zig"), "image.zig");
    inline for (.{ "png.zig", "jpeg.zig" }) |f| _ = files.addCopyFile(b.path("../zbrowse/src/image/" ++ f), f);
    const picture = b.createModule(.{ .root_source_file = files.addCopyFile(b.path("src/picture/picture.zig"), "picture.zig"), .target = target, .optimize = optimize });
    picture.addImport("zraster", zraster);
    picture.addImport("zig_inflate", b.createModule(.{ .root_source_file = b.path("../zig_inflate/src/lib.zig"), .target = target, .optimize = optimize }));
    m.addImport("picture", picture);
    const zfont = b.dependency("zfont", .{ .target = target, .optimize = optimize });
    m.addImport("zfont", zfont.module("zfont"));
    m.addImport("zwin", b.dependency("zwin", .{ .target = target, .optimize = optimize }).module("zwin"));
    if (target.result.os.tag == .macos) m.linkFramework("AudioToolbox", .{});
    if (!public) m.addImport("zfont_bundled", zfont.module("zfont_bundled"));
    return m;
}
