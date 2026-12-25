const std = @import("std");

pub fn build(b: *std.Build) void {
    // WORKAROUND: Target glibc 2.39 to avoid translate-c bugs with glibc 2.42
    // See: ZIG_BUG_REPORT.md for details
    const target_query = std.Target.Query{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .abi = .gnu,
        .glibc_version = .{ .major = 2, .minor = 39, .patch = 0 },
    };
    const target = b.resolveTargetQuery(target_query);

    const optimize = b.standardOptimizeOption(.{});

    // ============================================================
    // Optional Monitoring Tools
    // ============================================================

    // zig_sentinel - eBPF-based system monitoring
    const sentinel_module = b.createModule(.{
        .root_source_file = .{ .cwd_relative = "src/zig_sentinel/main.zig" },
        .target = target,
        .optimize = optimize,
    });
    const sentinel = b.addExecutable(.{
        .name = "zig_sentinel",
        .root_module = sentinel_module,
    });
    sentinel.root_module.link_libc = true;
    sentinel.root_module.linkSystemLibrary("bpf", .{});
    // Add system library and include paths for libbpf
    sentinel.root_module.addLibraryPath(.{ .cwd_relative = "/usr/lib" });
    // Debian and Ubuntu keep it here.
    const debian_lib = "/usr/lib/x86_64-linux-gnu";
    if (std.Io.Dir.cwd().access(b.graph.io, debian_lib, .{})) {
        sentinel.root_module.addLibraryPath(.{ .cwd_relative = debian_lib });
    } else |_| {}
    sentinel.root_module.addIncludePath(.{ .cwd_relative = "/usr/include" });
    // WORKAROUND: Disable _FORTIFY_SOURCE against fortified glibc headers
    sentinel.root_module.addCMacro("_FORTIFY_SOURCE", "0");
    b.installArtifact(sentinel);

    // NOTE: the `test-inquisitor` and `test-oracle-advanced` eBPF LSM BPF harness
    // targets were removed here. Their source files
    // (src/zig_sentinel/test-{inquisitor,oracle-advanced}.zig) are gitignored and
    // exist in no clone, so declaring them as install artifacts made `zig build`
    // fail with FileNotFound on every fresh checkout (confirmed on Linux CI). If you
    // have the local harness sources, re-add the two `addExecutable` blocks locally.

    // hardware-detector - Detect system capabilities for adaptive pattern loading
    const hardware_detector_module = b.createModule(.{
        .root_source_file = .{ .cwd_relative = "src/zig_sentinel/hardware_detector.zig" },
        .target = target,
        .optimize = optimize,
    });
    const hardware_detector_exe = b.addExecutable(.{
        .name = "hardware-detector",
        .root_module = hardware_detector_module,
    });
    hardware_detector_exe.root_module.link_libc = true;
    // WORKAROUND: Disable _FORTIFY_SOURCE against fortified glibc headers
    // (only bites under ReleaseSafe/ReleaseFast, where Zig injects -D_FORTIFY_SOURCE=2)
    hardware_detector_exe.root_module.addCMacro("_FORTIFY_SOURCE", "0");
    b.installArtifact(hardware_detector_exe);

    // adaptive-pattern-loader - Load patterns based on hardware capabilities
    const adaptive_loader_module = b.createModule(.{
        .root_source_file = .{ .cwd_relative = "src/zig_sentinel/adaptive_pattern_loader.zig" },
        .target = target,
        .optimize = optimize,
    });
    const adaptive_loader_exe = b.addExecutable(.{
        .name = "adaptive-pattern-loader",
        .root_module = adaptive_loader_module,
    });
    adaptive_loader_exe.root_module.link_libc = true;
    // WORKAROUND: Disable _FORTIFY_SOURCE against fortified glibc headers
    adaptive_loader_exe.root_module.addCMacro("_FORTIFY_SOURCE", "0");
    b.installArtifact(adaptive_loader_exe);

    // ============================================================
    // Tests
    // ============================================================

    // Grimoire tests
    const grimoire_tests_module = b.createModule(.{
        .root_source_file = .{ .cwd_relative = "src/zig_sentinel/grimoire.zig" },
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    grimoire_tests_module.addCMacro("_FORTIFY_SOURCE", "0");
    const grimoire_tests = b.addTest(.{
        .root_module = grimoire_tests_module,
    });
    const run_grimoire_tests = b.addRunArtifact(grimoire_tests);

    // Previously-orphaned test blocks: existing `test "..."` declarations that
    // were never wired into `zig build test`. Rooted here so they actually run.
    // zig_http_sentinel/config.zig and zig_sentinel/correlation.zig do not
    // compile with the forge's Zig, so they are left out (see TODO below).
    const orphan_test_sources = [_][]const u8{
        "src/zig_http_sentinel/filter_engine.zig",
        "src/zig_sentinel/emoji_database.zig",
        "src/zig_sentinel/emoji_sanitizer.zig",
        "src/zig_sentinel/multi_dimensional_detector.zig",
        "src/input_sovereignty/input-guardian.zig",
        // TODO: re-add after fixing API drift, then verify on a
        // Linux host (this build.zig cross-pins to x86_64-linux):
        //   "src/zig_http_sentinel/config.zig",
        //   "src/zig_sentinel/correlation.zig",
    };

    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&run_grimoire_tests.step);

    // The same module as the program: it needs libbpf.
    const sentinel_tests = b.addTest(.{ .root_module = sentinel_module });
    test_step.dependOn(&b.addRunArtifact(sentinel_tests).step);

    for (orphan_test_sources) |src_path| {
        const orphan_module = b.createModule(.{
            .root_source_file = .{ .cwd_relative = src_path },
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        orphan_module.addCMacro("_FORTIFY_SOURCE", "0");
        const orphan_tests = b.addTest(.{
            .root_module = orphan_module,
        });
        const run_orphan_tests = b.addRunArtifact(orphan_tests);
        test_step.dependOn(&run_orphan_tests.step);
    }
}
