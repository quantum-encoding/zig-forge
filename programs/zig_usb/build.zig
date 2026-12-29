const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The stack: freestanding-safe, no libc, no OS calls. The embedder supplies DMA memory, a
    // clock and MMIO (src/platform.zig) and an allocator.
    _ = b.addModule("zig_usb", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Vectors, simulated devices and controllers, hostile input; freestanding check");
    const filters = b.option([]const []const u8, "test-filter", "Only tests whose name contains this") orelse &.{};
    // Coverage for `--fuzz` comes from LLVM; the self-hosted backend gives none.
    const llvm = b.option(bool, "llvm", "Build the tests with LLVM (needed for --fuzz)") orelse false;
    // One binary per file, so they run side by side.
    for ([_][]const u8{ "descriptor", "core", "hid", "storage", "net", "xhci", "xhci_disk", "adversary" }) |name| {
        const mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/test_{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
        });
        mod.addAnonymousImport("descriptor_vectors", .{ .root_source_file = b.path("vectors/descriptors.txt") });
        mod.addAnonymousImport("hid_vectors", .{ .root_source_file = b.path("vectors/hid.txt") });
        const tests = b.addTest(.{ .name = name, .root_module = mod, .filters = filters, .use_llvm = if (llvm) true else null });
        const run = b.addRunArtifact(tests);
        test_step.dependOn(&run.step);
        b.step(b.fmt("test-{s}", .{name}), "Only this suite").dependOn(&run.step);
    }

    // Hostile devices for as long as asked: zig build adversary -- SECONDS [FIRST_SEED [LIVES]]
    const adversary = b.addExecutable(.{ .name = "adversary", .use_llvm = true, .root_module = b.createModule(.{
        .root_source_file = b.path("src/adversary_main.zig"),
        .target = target,
        .optimize = Optimize.ReleaseSafe,
        .link_libc = true,
    }) });
    b.step("adversary-bin", "Build the hostile-device run").dependOn(&b.addInstallArtifact(adversary, .{}).step);
    const run_adversary = b.addRunArtifact(adversary);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_adversary.addPassthruArgs() else if (b.args) |a| run_adversary.addArgs(a);
    run_adversary.has_side_effects = true;
    b.step("adversary", "Hostile devices on a second controller model, until the time is up").dependOn(&run_adversary.step);

    // The recordings carry no licence, so they are not in the repository: tools/hid_vectors.py
    // makes the file from a checkout (see vectors/README.md).
    const recordings = b.step("recordings", "Check HID decoding against hid-devices recordings (-Drecordings=FILE)");
    const check = b.addExecutable(.{ .name = "recordings", .root_module = b.createModule(.{
        .root_source_file = b.path("src/check_recordings.zig"),
        .target = target,
        .optimize = Optimize.ReleaseSafe,
    }) });
    const run_check = b.addRunArtifact(check);
    if (b.option([]const u8, "recordings", "File made by tools/hid_vectors.py recordings")) |path| run_check.addArg(path);
    run_check.has_side_effects = true;
    recordings.dependOn(&run_check.step);

    // Compile everything reachable from the public API without an OS under it.
    const fs_step = b.step("freestanding", "Compile the stack for x86_64, aarch64 and riscv64 freestanding");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        const obj = b.addObject(.{
            .name = b.fmt("zig_usb-{s}", .{@tagName(arch)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/freestanding.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none }),
                .optimize = Optimize.ReleaseSmall,
            }),
        });
        fs_step.dependOn(&obj.step);
    }
    test_step.dependOn(fs_step);
    b.getInstallStep().dependOn(fs_step);

    // The images against QEMU's own devices, driven through QMP. Not part of `test`: it needs
    // qemu-system-x86_64, qemu-system-aarch64 and python3.
    const qemu_step = b.step("qemu", "Run the images on QEMU's xHCI controllers and check them through QMP");

    // Bare-metal images that run the stack on QEMU's xHCI controllers (tools/qemu_test.py).
    const image_step = b.step("image", "Build the bare-metal test images for x86_64 and aarch64");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const lib = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = t, .optimize = Optimize.ReleaseSafe, .red_zone = false });
        for ([_]bool{ false, true }) |rndis_first| {
            const options = b.addOptions();
            options.addOption(bool, "rndis_first", rndis_first);
            const image = b.addExecutable(.{
                .name = b.fmt("usb-{s}{s}.elf", .{ @tagName(arch), if (rndis_first) "-rndis" else "" }),
                .root_module = b.createModule(.{
                    .root_source_file = b.path("image/main.zig"),
                    .target = t,
                    .optimize = Optimize.ReleaseSafe,
                    // Interrupts arrive on the running stack.
                    .red_zone = false,
                }),
            });
            image.root_module.addImport("zig_usb", lib);
            image.root_module.addOptions("options", options);
            image.setLinkerScript(b.path(b.fmt("image/{s}.ld", .{@tagName(arch)})));
            image_step.dependOn(&b.addInstallArtifact(image, .{ .dest_dir = .{ .override = .{ .custom = "image" } } }).step);
        }
    }
    const qemu = b.addSystemCommand(&.{ "python3", "-I", "tools/qemu_test.py" });
    qemu.addArg("zig-out/image");
    qemu.setCwd(b.path("."));
    qemu.has_side_effects = true;
    qemu.step.dependOn(image_step);
    qemu_step.dependOn(&qemu.step);
}
