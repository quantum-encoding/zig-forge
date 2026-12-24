const std = @import("std");

// Guardian Shield v9 build.
//
// Steps:
//   1. Generate bpf/vmlinux.h from the running kernel BTF (if bpftool present
//      and the file is missing).
//   2. Compile bpf/guardian_shield.bpf.c -> build/guardian_shield.bpf.o with
//      clang -O2 -g -target bpf against vmlinux.h (CO-RE).
//   3. Build the userspace loader (links libbpf) and the C bypass test harness.
//
// `zig build`            -> everything
// `zig build bpf`        -> just the BPF object
// `zig build loader`     -> just the loader
// `zig build test-harness` -> the external-vector bypass tester
pub fn build(b: *std.Build) void {
    // The shield is built on the machine it runs on, so the CPU is the host's.
    // glibc is pinned to 2.39 to dodge translate-c bugs with newer glibc
    // fortified headers (same as the main guardian_shield build.zig).
    const arch = b.graph.host.result.cpu.arch;
    const target = b.resolveTargetQuery(.{
        .cpu_arch = arch,
        .os_tag = .linux,
        .abi = .gnu,
        .glibc_version = .{ .major = 2, .minor = 39, .patch = 0 },
    });
    // Debian and Ubuntu keep headers and libraries in a multiarch directory;
    // Arch and Fedora do not have it.
    const multiarch: ?[]const u8 = switch (arch) {
        .x86_64 => "x86_64-linux-gnu",
        .aarch64 => "aarch64-linux-gnu",
        else => null,
    };
    const optimize = b.standardOptimizeOption(.{});

    // ---------------------------------------------------------------
    // 1 + 2: BPF object (clang), with vmlinux.h auto-generation.
    // ---------------------------------------------------------------
    const gen_vmlinux = b.addSystemCommand(&.{
        // zig-lens-ignore: SHELL-CHILD a fixed script; its only argument is the build folder, and it quotes it
        "sh", "-c",
        \\set -e
        \\cd "$0"
        \\if [ ! -f bpf/vmlinux.h ]; then
        \\  echo "generating bpf/vmlinux.h from kernel BTF...";
        \\  bpftool btf dump file /sys/kernel/btf/vmlinux format c > bpf/vmlinux.h;
        \\fi
    });
    // b.build_root is gone on Zig 0.17; the lazy path resolves to the same directory.
    gen_vmlinux.addDirectoryArg(b.path("."));

    const bpf_cc = b.addSystemCommand(&.{
        "clang",
        "-O2",
        "-g",
        "-target",
        "bpf",
        "-mcpu=v3",
        if (arch == .aarch64) "-D__TARGET_ARCH_arm64" else "-D__TARGET_ARCH_x86",
        "-Wall",
        "-Wno-missing-declarations",
        "-Wno-pass-failed",
        "-Ibpf",
        "-c",
    });
    bpf_cc.addFileArg(b.path("bpf/guardian_shield.bpf.c"));
    bpf_cc.addArg("-o");
    const bpf_obj = bpf_cc.addOutputFileArg("guardian_shield.bpf.o");
    bpf_cc.step.dependOn(&gen_vmlinux.step);

    // Install the object next to the loader so runtime path resolution finds it.
    const install_obj = b.addInstallBinFile(bpf_obj, "guardian_shield.bpf.o");

    const bpf_step = b.step("bpf", "Compile the BPF object");
    bpf_step.dependOn(&install_obj.step);

    // ---------------------------------------------------------------
    // 3: userspace loader
    // ---------------------------------------------------------------
    const c_headers = b.addTranslateC(.{
        .root_source_file = b.path("c_headers.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_headers.addSystemIncludePath(.{ .cwd_relative = "/usr/include" });
    if (multiarch) |d| c_headers.addSystemIncludePath(.{ .cwd_relative = b.fmt("/usr/include/{s}", .{d}) });
    // glibc's fortified inline functions do not translate.
    c_headers.defineCMacro("_FORTIFY_SOURCE", "0");
    const c_mod = c_headers.createModule();

    const loader_mod = b.createModule(.{
        .root_source_file = b.path("guardian_shield_loader.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "c", .module = c_mod }},
    });
    const loader = b.addExecutable(.{
        .name = "guardian_shield_loader",
        .root_module = loader_mod,
    });
    loader.root_module.link_libc = true;
    loader.root_module.linkSystemLibrary("bpf", .{});
    loader.root_module.addLibraryPath(.{ .cwd_relative = "/usr/lib" });
    loader.root_module.addIncludePath(.{ .cwd_relative = "/usr/include" });
    addMultiarch(b, loader.root_module, multiarch);
    b.installArtifact(loader);

    const loader_step = b.step("loader", "Build the userspace loader");
    loader_step.dependOn(&b.addInstallArtifact(loader, .{}).step);

    // Unit tests for the bounded, hash-chained event log (evidence_log.zig).
    const evlog_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("evidence_log.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "c", .module = c_mod }},
        }),
    });
    const mount_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("policy_mounts.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&b.addRunArtifact(evlog_tests).step);
    test_step.dependOn(&b.addRunArtifact(mount_tests).step);

    // ---------------------------------------------------------------
    // External-vector bypass test harness (C, links liburing).
    // ---------------------------------------------------------------
    const harness_mod = b.createModule(.{ .target = target, .optimize = optimize });
    harness_mod.link_libc = true;
    const harness = b.addExecutable(.{
        .name = "gs_bypass_test",
        .root_module = harness_mod,
    });
    harness.root_module.addCSourceFile(.{
        .file = b.path("tests/gs_bypass_test.c"),
        .flags = &.{ "-Wall", "-Wextra", "-D_GNU_SOURCE" },
    });
    harness.root_module.linkSystemLibrary("uring", .{});
    harness.root_module.addLibraryPath(.{ .cwd_relative = "/usr/lib" });
    harness.root_module.addIncludePath(.{ .cwd_relative = "/usr/include" });
    addMultiarch(b, harness.root_module, multiarch);
    b.installArtifact(harness);

    const harness_step = b.step("test-harness", "Build the external-vector bypass tester");
    harness_step.dependOn(&b.addInstallArtifact(harness, .{}).step);

    // Default: build everything.
    b.getInstallStep().dependOn(&install_obj.step);
}

fn addMultiarch(b: *std.Build, m: *std.Build.Module, dir: ?[]const u8) void {
    const d = dir orelse return;
    m.addLibraryPath(.{ .cwd_relative = b.fmt("/usr/lib/{s}", .{d}) });
    m.addIncludePath(.{ .cwd_relative = b.fmt("/usr/include/{s}", .{d}) });
}
