const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // On Linux nothing here needs a C library, so it also runs where there is none.
    const libc = target.result.os.tag != .linux;
    const tui = b.createModule(.{ .root_source_file = b.path("../zig_tui/src/lib.zig"), .target = target, .optimize = optimize, .link_libc = libc });
    const imports = [_]std.Build.Module.Import{
        .{ .name = "zig_tui", .module = tui },
        // Parsers, rates and orders of the window: both show the same numbers.
        .{ .name = "zmonitor_data", .module = b.createModule(.{ .root_source_file = b.path("../zmonitor_ui/src/data.zig"), .target = target, .optimize = optimize }) },
        .{ .name = "names", .module = b.createModule(.{ .root_source_file = b.path("../zfiles_ui/src/names.zig"), .target = target, .optimize = optimize }) },
    };
    const exe = b.addExecutable(.{ .name = "zigix-monitor", .root_module = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize, .link_libc = libc, .imports = &imports }) });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    b.step("run", "Run the monitor").dependOn(&run.step);

    const screen = b.addRunArtifact(b.addExecutable(.{ .name = "screen", .root_module = b.createModule(.{ .root_source_file = b.path("src/screen.zig"), .target = target, .optimize = optimize, .link_libc = libc, .imports = &imports }) }));
    screen.has_side_effects = true;
    screen.stdio = .inherit;
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) screen.addPassthruArgs() else if (b.args) |args| screen.addArgs(args);
    b.step("screen", "A page with made-up numbers, once: -- PAGE CPUS COLUMNS ROWS").dependOn(&screen.step);

    const tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize, .link_libc = libc, .imports = &imports }) });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
