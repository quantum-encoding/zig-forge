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

    // Mutation tests (MUTATIONS.md): each deliberate fault must turn the fuzzer red.
    const mutants_step = b.step("mutants", "Build the fuzzer with each deliberate fault; every one must fail");
    const mutant_bins = b.step("mutant-bins", "Install the mutant fuzzers to zig-out/mutants");
    const mutants = [_][]const u8{ "skip_fsync", "meta_after_fsync", "skip_checksum", "reuse_reader_pages", "same_meta_slot", "no_txn_burn" };
    for (mutants) |m| {
        const mo = b.addOptions();
        mo.addOption([]const u8, "mutation", m);
        const mm = b.createModule(.{
            .root_source_file = b.path("src/fuzz_main.zig"),
            .target = target,
            .optimize = Optimize.ReleaseSafe,
            .link_libc = if (is_linux) false else null,
        });
        mm.addImport("zig_db_options", mo.createModule());
        const exe = b.addExecutable(.{ .name = b.fmt("zig-db-fuzz-{s}", .{m}), .root_module = mm, .use_llvm = true });
        const run = b.addRunArtifact(exe);
        run.addArgs(&.{ "--seed", "1", "--seeds", "200", "--ops", "20000" });
        run.expectExitCode(1);
        mutants_step.dependOn(&run.step);
        mutant_bins.dependOn(&b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = .{ .custom = "mutants" } } }).step);
    }

    const test_step = b.step("test", "Run unit, anchor and crash-recovery fuzz tests");
    const tests = b.addTest(.{ .root_module = mod, .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
