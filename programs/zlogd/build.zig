const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

/// Test vectors by file name (vectors/README.md).
const vectors = [_][]const u8{
    "times.txt",
    "senders/logger-default.bin",
    "senders/logger-tag-id.bin",
    "senders/logger-3164.bin",
    "senders/logger-5424.bin",
    "senders/logger-5424-notime.bin",
    "senders/logger-5424-sd.bin",
    "senders/glibc-pid.bin",
    "senders/glibc-newline.bin",
    "senders/glibc-nopid.bin",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The core: freestanding-safe, no libc, no allocation. Storage, clock and randomness come
    // from the caller.
    const mod = b.addModule("zlog", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The programs. zlogd is Linux only; zlog reads a log anywhere std.Io works.
    for ([_][]const u8{ "zlogd", "zlog" }) |name| {
        if (std.mem.eql(u8, name, "zlogd") and target.result.os.tag != .linux) continue;
        const m = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
        });
        m.addImport("zlog", mod);
        b.installArtifact(b.addExecutable(.{ .name = name, .root_module = m }));
    }

    if (target.result.os.tag == .linux) {
        const vm = b.addExecutable(.{ .name = "zlogd-vm-init", .root_module = b.createModule(.{
            .root_source_file = b.path("src/vm_init.zig"),
            .target = target,
            .optimize = optimize,
        }) });
        b.step("vm-init", "PID 1 for tools/vm_test.py").dependOn(&b.addInstallArtifact(vm, .{}).step);
    }

    const test_step = b.step("test", "Unit, vector, crash and fuzz tests; freestanding compile check");
    // One binary per file, so the slow ones run side by side. ReleaseSafe keeps every safety
    // check and makes the crash tests several times faster than Debug.
    // With -Dquick they are Debug from Zig's own backend instead: slower to run, but built in a
    // fraction of the time, for trying one file.
    const quick = b.option(bool, "quick", "Build the tests in Debug without LLVM") orelse false;
    const test_optimize = if (quick) Optimize.Debug else if (optimize == Optimize.Debug) Optimize.ReleaseSafe else optimize;
    const test_core = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    for ([_][]const u8{ "log_test", "crash_test", "crash_unsynced_test", "std_storage_test", "syslog_test", "ingest_test", "render_test", "linux_test" }) |name| {
        if (std.mem.eql(u8, name, "linux_test") and target.result.os.tag != .linux) continue;
        const m = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
            .target = target,
            .optimize = test_optimize,
        });
        m.addImport("zlog", test_core);
        if (std.mem.eql(u8, name, "syslog_test")) for (vectors) |v|
            m.addAnonymousImport(std.fs.path.basename(v), .{ .root_source_file = b.path(b.fmt("vectors/{s}", .{v})) });
        const t = b.addTest(.{ .name = name, .root_module = m, .use_llvm = !quick });
        const run = b.addRunArtifact(t);
        test_step.dependOn(&run.step);
        b.step(name, "Only this test file").dependOn(&run.step);
    }

    // An OS call, libc or std.fs use in the core fails here.
    const fs_step = b.step("freestanding", "Compile the core for x86_64-freestanding and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const obj = b.addObject(.{ .name = b.fmt("zlog-{s}-freestanding", .{@tagName(arch)}), .root_module = b.createModule(.{
            .root_source_file = b.path("src/freestanding.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
            .optimize = Optimize.ReleaseSmall,
        }) });
        fs_step.dependOn(&obj.step);
    }
    test_step.dependOn(fs_step);
}
