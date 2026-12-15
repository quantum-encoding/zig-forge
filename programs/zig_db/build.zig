const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mutation = b.option([]const u8, "mutation", "Build with one deliberate fault (MUTATIONS.md)") orelse "none";

    const options = b.addOptions();
    options.addOption([]const u8, "mutation", mutation);
    const options_mod = options.createModule();

    const is_linux = target.result.os.tag == .linux;
    const mod = b.addModule("zig_db", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = if (is_linux) false else null,
    });
    mod.addImport("zig_db_options", options_mod);

    // Fuzzer as a program: soak runs (`zig build fuzz -- --seeds 500 --ops 50000`).
    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("src/fuzz_main.zig"),
        .target = target,
        .optimize = if (optimize == Optimize.Debug) Optimize.ReleaseSafe else optimize,
        .link_libc = if (is_linux) false else null,
    });
    fuzz_mod.addImport("zig_db_options", options_mod);
    const fuzz_exe = b.addExecutable(.{ .name = "zig-db-fuzz", .root_module = fuzz_mod, .use_llvm = true });
    const fuzz_run = b.addRunArtifact(fuzz_exe);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) fuzz_run.addPassthruArgs() else if (b.args) |a| fuzz_run.addArgs(a);
    b.step("fuzz", "Run the crash-recovery fuzzer (args: --seed N --seeds K --ops M)").dependOn(&fuzz_run.step);

    const test_step = b.step("test", "Run unit, anchor and crash-recovery fuzz tests");
    const tests = b.addTest(.{ .root_module = mod, .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
