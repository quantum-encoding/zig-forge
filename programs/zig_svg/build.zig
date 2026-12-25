const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The XML reader alone, for others to use: it needs only std.
    _ = b.addModule("zig_xml_reader", .{ .root_source_file = b.path("src/xml.zig"), .target = target, .optimize = optimize });
    // Freestanding-safe, allocators passed in, no I/O.
    const mod = b.addModule("zig_svg", library(b, "src/root.zig", target, optimize));

    const exe = b.addExecutable(.{ .name = "zsvg", .root_module = consumer(b, "src/main.zig", mod, target, optimize) });
    b.installArtifact(exe);

    const test_step = b.step("test", "Anchors, damaged input and limits; freestanding compile check");
    const filter = b.option([]const u8, "filter", "Run only the tests whose name contains this");
    // Every safety check stays on, and the suite finishes in seconds.
    const quick = b.option(bool, "debug-tests", "Build the tests in Debug: faster to build, slower to run") orelse false;
    const tests = b.addTest(.{
        .root_module = b.createModule(library(b, "src/root.zig", target, if (quick) Optimize.Debug else Optimize.ReleaseSafe)),
        .filters = if (filter) |f| b.dupeStrings(&.{f}) else &.{},
    });
    const run_tests = b.addRunArtifact(tests);
    run_tests.setCwd(b.path(".")); // the tests open testdata/
    test_step.dependOn(&run_tests.step);
    b.step("unit", "The tests alone").dependOn(&run_tests.step);

    const safe = b.createModule(library(b, "src/root.zig", target, Optimize.ReleaseSafe));
    for ([_][2][]const u8{
        .{ "resvg-suite", "Compare with resvg's pictures: zig-out/bin/resvg-suite DIRECTORY" },
        .{ "xml-suite", "Run the W3C XML conformance tests: zig-out/bin/xml-suite DIRECTORY" },
        .{ "stack", "Measure the stack that drawing takes: zig-out/bin/stack FONT.ttf" },
        .{ "fuzz", "Draw damaged copies of files: zig-out/bin/fuzz SECONDS SEED DIRECTORY..." },
    }) |t| {
        const root = b.fmt("tools/{s}.zig", .{t[0]});
        // Stack frames depend on the mode, so that one is the caller's.
        const own = std.mem.eql(u8, t[0], "stack");
        const tool = b.addExecutable(.{ .name = t[0], .root_module = consumer(b, root, if (own) mod else safe, target, if (own) optimize else Optimize.ReleaseSafe) });
        b.step(t[0], t[1]).dependOn(&b.addInstallArtifact(tool, .{}).step);
    }

    // An OS call, libc or std.fs use in the core fails here.
    const bare = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const obj = b.addObject(.{
            .name = b.fmt("zig_svg-{s}-freestanding", .{@tagName(arch)}),
            .root_module = b.createModule(library(b, "src/freestanding.zig", t, Optimize.ReleaseSmall)),
        });
        // Installed, so that code is generated and not only checked.
        bare.dependOn(&b.addInstallArtifact(obj, .{ .dest_dir = .{ .override = .{ .custom = "freestanding" } } }).step);
    }
    test_step.dependOn(bare);
}

fn library(b: *std.Build, root: []const u8, target: std.Build.ResolvedTarget, optimize: Optimize) std.Build.Module.CreateOptions {
    const imports = b.allocator.alloc(std.Build.Module.Import, 6) catch @panic("OOM");
    for (imports[0..2], [_][]const u8{ "zraster", "zig_image" }) |*i, name| {
        i.* = .{ .name = name, .module = b.dependency(name, .{ .target = target, .optimize = optimize }).module(name) };
    }
    // The same module that zig_image uses: a file cannot belong to two.
    imports[2] = .{ .name = "zig_inflate", .module = imports[1].module.import_table.get("zig_inflate").? };
    imports[3] = .{ .name = "differences", .module = b.createModule(.{ .root_source_file = b.path("testdata/differences.txt") }) };
    for (imports[4..], [_][]const u8{ "zfont", "zig_shape" }) |*i, name| {
        i.* = .{ .name = name, .module = b.dependency(name, .{ .target = target, .optimize = optimize }).module(name) };
    }
    return .{ .root_source_file = b.path(root), .target = target, .optimize = optimize, .imports = imports };
}

fn consumer(b: *std.Build, root: []const u8, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: Optimize) *std.Build.Module {
    const o: @TypeOf(.{ .target = target, .optimize = optimize }) = .{ .target = target, .optimize = optimize };
    const m = b.createModule(.{ .root_source_file = b.path(root), .target = target, .optimize = optimize });
    m.addImport("zig_svg", mod);
    m.addImport("zraster", b.dependency("zraster", o).module("zraster"));
    m.addImport("zig_image", b.dependency("zig_image", o).module("zig_image"));
    return m;
}
