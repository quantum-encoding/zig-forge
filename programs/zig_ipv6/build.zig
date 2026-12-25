const std = @import("std");

const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The core: freestanding-safe, no libc, no allocator. The caller supplies frames, the
    // time and a random seed.
    const mod = b.addModule("zig_ipv6", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Anchor, state machine and fuzz-seed tests; freestanding compile check");
    const suite_mod = b.createModule(.{
        .root_source_file = b.path("tests/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    suite_mod.addImport("zig_ipv6", mod);
    addVectors(b, suite_mod);
    const options = b.addOptions();
    options.addOption(u32, "fuzz", b.option(u32, "fuzz", "Length of the fuzz tests, in multiples of the default") orelse 1);
    options.addOption(u64, "fuzz_seed", b.option(u64, "fuzz-seed", "Seed of the fuzz tests") orelse 0);
    suite_mod.addOptions("options", options);
    const suite = b.addTest(.{
        .root_module = suite_mod,
        .filters = b.option([]const []const u8, "test-filter", "Run only tests whose name contains this") orelse &.{},
    });
    // `suite` is `test` without the freestanding compiles; the mutation runner uses it.
    const suite_step = b.step("suite", "The tests alone");
    suite_step.dependOn(&b.addRunArtifact(suite).step);
    test_step.dependOn(suite_step);

    const freestanding = b.step("freestanding", "Compile the core for x86_64- and aarch64-freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const obj = b.addObject(.{
            .name = b.fmt("zig_ipv6-{s}-freestanding", .{@tagName(arch)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/freestanding.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
                .optimize = Optimize.ReleaseSmall,
            }),
        });
        _ = obj.getEmittedBin(); // without a user of the object, no code is generated
        freestanding.dependOn(&obj.step);
    }
    // The TAP demonstration: Linux only, run by tools/demo.py.
    if (target.result.os.tag == .linux) {
        const demo_mod = b.createModule(.{
            .root_source_file = b.path("demo/tap.zig"),
            .target = target,
            .optimize = optimize,
        });
        demo_mod.addImport("zig_ipv6", mod);
        const demo = b.addExecutable(.{ .name = "zig-ipv6-tap", .root_module = demo_mod });
        b.step("demo", "Build the TAP demonstration").dependOn(&b.addInstallArtifact(demo, .{}).step);
        test_step.dependOn(&demo.step);

        // The host as a filter, for tools/linux_diff.py.
        const answers_mod = b.createModule(.{
            .root_source_file = b.path("demo/answers.zig"),
            .target = target,
            .optimize = optimize,
        });
        answers_mod.addImport("zig_ipv6", mod);
        const answers = b.addExecutable(.{ .name = "zig-ipv6-answers", .root_module = answers_mod });
        b.step("answers", "Build the filter tools/linux_diff.py compares with Linux").dependOn(&b.addInstallArtifact(answers, .{}).step);
        test_step.dependOn(&answers.step);
    }
    test_step.dependOn(freestanding);
    b.getInstallStep().dependOn(freestanding);
}

/// Every file in vectors/ is embedded under its own name.
fn addVectors(b: *std.Build, m: *std.Build.Module) void {
    for ([_][]const u8{ "addresses.tsv", "packets.tsv", "linux_answers.tsv", "linux_startup.tsv", "linux_source.tsv", "messages.tsv" }) |name| {
        m.addAnonymousImport(name, .{ .root_source_file = b.path(b.fmt("vectors/{s}", .{name})) });
    }
}
