const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Checked gzip/zlib decoding and HTTP body reading.
    const inflate = b.createModule(.{ .root_source_file = b.path("../zig_inflate/src/lib.zig") });

    // =============================================================================
    // Static Library (for FFI integration with Rust/C/etc.)
    // =============================================================================

    const ffi_module = b.createModule(.{
        .root_source_file = b.path("src/ffi.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zig_inflate", .module = inflate }},
    });

    const lib = b.addLibrary(.{
        .name = "http_sentinel",
        .root_module = ffi_module,
        .linkage = .static,
    });

    // Link with libc for C compatibility
    lib.root_module.link_libc = true;

    // Strip debug symbols for production (reduces binary size)
    lib.root_module.strip = optimize != Optimize.Debug;

    // Install to zig-out/lib/
    b.installArtifact(lib);

    // =============================================================================
    // Android ARM64 Cross-Compilation Target
    // =============================================================================

    const android_target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .linux,
        .abi = .android,
    });

    const android_module = b.createModule(.{
        .root_source_file = b.path("src/ffi.zig"),
        .target = android_target,
        // It reads whatever a server sends, so the safety checks stay on.
        .optimize = Optimize.ReleaseSafe,
        .imports = &.{.{ .name = "zig_inflate", .module = inflate }},
    });

    const android_lib = b.addLibrary(.{
        .name = "http_sentinel",
        .root_module = android_module,
        .linkage = .static,
    });

    android_lib.root_module.link_libc = true;
    android_lib.root_module.strip = true;

    const android_install = b.addInstallArtifact(android_lib, .{
        .dest_dir = .{ .override = .{ .custom = "lib/android-arm64" } },
    });

    const android_step = b.step("android", "Build for Android ARM64 (aarch64-linux-android)");
    android_step.dependOn(&android_install.step);

    // =============================================================================
    // Tests
    // =============================================================================

    const ffi_test_module = b.createModule(.{
        .root_source_file = b.path("src/ffi.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zig_inflate", .module = inflate }},
    });

    const ffi_tests = b.addTest(.{
        .root_module = ffi_test_module,
    });
    ffi_tests.root_module.link_libc = true;

    const test_step = b.step("test", "Run FFI unit tests");
    test_step.dependOn(&b.addRunArtifact(ffi_tests).step);

    // C-side ABI smoke test: compiles include/http_sentinel.h with a C compiler
    // and links it against the real static library, so drift between the shipped
    // header and src/ffi.zig (renamed export, reordered struct field, changed
    // error-code value) fails the build instead of surfacing at runtime in the
    // consumer. Built in Debug unconditionally so its assert()s stay live.
    const abi_module = b.createModule(.{
        .target = target,
        .optimize = Optimize.Debug,
    });
    abi_module.link_libc = true;
    abi_module.addIncludePath(b.path("include"));
    abi_module.addCSourceFile(.{
        .file = b.path("tests/abi_smoke.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });

    const abi_smoke = b.addExecutable(.{
        .name = "abi_smoke",
        .root_module = abi_module,
    });
    abi_module.linkLibrary(lib);
    // On Windows std's TLS root-store scan calls crypt32; a static library cannot
    // carry that dependency, so every C or Rust host links it (include/http_sentinel.h).
    if (target.result.os.tag == .windows) abi_module.linkSystemLibrary("crypt32", .{});

    const abi_step = b.step("abi-smoke", "Compile+link the C header against the static library");
    abi_step.dependOn(&b.addRunArtifact(abi_smoke).step);
    test_step.dependOn(abi_step);
}
