const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The codec, validation and session state: freestanding-safe, no libc, allocators passed in.
    // Sockets and fd passing are the embedder's transport (src/transport.zig is the interface).
    const mod = b.addModule("zwp", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Unit, property, fuzz-seed and transport tests; freestanding compile check");

    // Unit tests inside the core's own files.
    const unit = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    // Property, fuzz and end-to-end tests, against the module as a consumer sees it.
    const suite_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    suite_mod.addImport("zwp", mod);
    const suite = b.addTest(.{ .root_module = suite_mod });
    test_step.dependOn(&b.addRunArtifact(suite).step);

    const fs_step = freestandingCheck(b, "zwp", b.path("src/freestanding.zig"), null);
    test_step.dependOn(fs_step);
    b.getInstallStep().dependOn(fs_step);
}

/// Compile the core for x86_64-freestanding and aarch64-freestanding, so an OS call, libc or
/// `std.fs` use in the core fails the build.
pub fn freestandingCheck(
    b: *std.Build,
    name: []const u8,
    root: std.Build.LazyPath,
    imports: ?*const fn (*std.Build, std.Build.ResolvedTarget) []const std.Build.Module.Import,
) *std.Build.Step {
    const step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    const arches = [_]std.Target.Cpu.Arch{ .x86_64, .aarch64 };
    for (arches) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const m = b.createModule(.{
            .root_source_file = root,
            .target = t,
            .optimize = std.builtin.OptimizeMode.ReleaseSmall,
        });
        if (imports) |f| for (f(b, t)) |imp| m.addImport(imp.name, imp.module);
        const obj = b.addObject(.{ .name = b.fmt("{s}-{s}-freestanding", .{ name, @tagName(arch) }), .root_module = m });
        step.dependOn(&obj.step);
    }
    return step;
}
