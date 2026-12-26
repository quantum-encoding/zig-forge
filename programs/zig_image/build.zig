const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Decoders and encoders: freestanding-safe, allocators passed in, no I/O.
    const mod = b.addModule("zig_image", library(b, "src/root.zig", target, optimize));

    const exe = b.addExecutable(.{ .name = "zimg", .root_module = consumer(b, "src/main.zig", mod, target, optimize) });
    b.installArtifact(exe);

    const test_step = b.step("test", "Anchors, damaged input and limits; freestanding compile check");
    const filter = b.option([]const u8, "filter", "Run only the tests whose name contains this");

    // Every safety check stays on, and the suite finishes in seconds.
    const tests = b.addTest(.{
        .root_module = b.createModule(library(b, "src/root.zig", target, Optimize.ReleaseSafe)),
        .filters = if (filter) |f| b.dupeStrings(&.{f}) else &.{},
    });
    const run_tests = b.addRunArtifact(tests);
    run_tests.setCwd(b.path(".")); // the tests open testdata/
    test_step.dependOn(&run_tests.step);

    const safe = b.createModule(library(b, "src/root.zig", target, Optimize.ReleaseSafe));
    const fuzz = b.addExecutable(.{ .name = "fuzz", .root_module = consumer(b, "src/fuzz.zig", safe, target, Optimize.ReleaseSafe) });
    b.step("fuzz", "Install the fuzzer (always ReleaseSafe): zig-out/bin/fuzz SECONDS SEED DIR...").dependOn(&b.addInstallArtifact(fuzz, .{}).step);

    // The one thing here that links C: the libraries that the results are compared with.
    const p = consumer(b, "tools/partners.zig", safe, target, Optimize.ReleaseSafe);
    p.link_libc = true;
    for ([_][]const u8{ "png", "turbojpeg", "webp", "gif" }) |name| p.linkSystemLibrary(name, .{});
    const partners = b.addExecutable(.{ .name = "partners", .root_module = p, .use_llvm = true, .use_lld = if (target.result.os.tag == .linux) true else null });
    b.step("partners", "Install tools/partners.zig (always ReleaseSafe)").dependOn(&b.addInstallArtifact(partners, .{}).step);

    // An OS call, libc or std.fs use in the core fails here.
    const bare = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const obj = b.addObject(.{
            .name = b.fmt("zig_image-{s}-freestanding", .{@tagName(arch)}),
            .root_module = b.createModule(library(b, "src/freestanding.zig", t, Optimize.ReleaseSmall)),
        });
        // Installed, so that code is generated and not only checked.
        bare.dependOn(&b.addInstallArtifact(obj, .{ .dest_dir = .{ .override = .{ .custom = "freestanding" } } }).step);
    }
    test_step.dependOn(bare);
}

fn library(b: *std.Build, root: []const u8, target: std.Build.ResolvedTarget, optimize: Optimize) std.Build.Module.CreateOptions {
    const imports = b.allocator.alloc(std.Build.Module.Import, 2) catch @panic("OOM");
    imports[0] = .{ .name = "zig_inflate", .module = b.createModule(.{ .root_source_file = b.path("../zig_inflate/src/lib.zig"), .target = target, .optimize = optimize }) };
    imports[1] = .{ .name = "zig_video", .module = b.createModule(.{ .root_source_file = b.path("../zig_video/src/root.zig"), .target = target, .optimize = optimize }) };
    return .{ .root_source_file = b.path(root), .target = target, .optimize = optimize, .imports = imports };
}

fn consumer(b: *std.Build, root: []const u8, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: Optimize) *std.Build.Module {
    const m = b.createModule(.{ .root_source_file = b.path(root), .target = target, .optimize = optimize });
    m.addImport("zig_image", mod);
    return m;
}
