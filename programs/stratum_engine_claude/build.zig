const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // io_uring-dependent executables (stratum-engine, stratum-engine-dashboard,
    // stratum-proxy, test-mempool) are Linux-only. On macOS they still appear
    // in the build graph as no-op steps so `zig build` works everywhere.
    const is_linux = target.result.os.tag == .linux;

    // Main executable
    const exe_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "stratum-engine",
        .root_module = exe_module,
    });

    // Enable AVX2/AVX-512 for SIMD optimization
    // User can override with -Dcpu=native for best performance
    if (optimize == Optimize.ReleaseFast or optimize == Optimize.ReleaseSafe) {
        exe.root_module.addCMacro("ENABLE_SIMD", "1");
    }

    // Link mbedTLS for TLS support (execution engine)
    linkMbedtls3(exe.root_module, target);
    exe.root_module.link_libc = true;

    if (is_linux) b.installArtifact(exe);

    // Dashboard executable (mining + mempool)
    const dash_module = b.createModule(.{
        .root_source_file = b.path("src/main_dashboard.zig"),
        .target = target,
        .optimize = optimize,
    });

    const dash_exe = b.addExecutable(.{
        .name = "stratum-engine-dashboard",
        .root_module = dash_module,
    });

    if (optimize == Optimize.ReleaseFast or optimize == Optimize.ReleaseSafe) {
        dash_exe.root_module.addCMacro("ENABLE_SIMD", "1");
    }

    // Link libc for DNS resolution (getaddrinfo)
    dash_exe.root_module.link_libc = true;

    if (is_linux) b.installArtifact(dash_exe);

    // Run commands
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_cmd.addPassthruArgs() else if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run the Stratum mining engine");
    run_step.dependOn(&run_cmd.step);

    const dash_cmd = b.addRunArtifact(dash_exe);
    dash_cmd.step.dependOn(b.getInstallStep());
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) dash_cmd.addPassthruArgs() else if (b.args) |args| dash_cmd.addArgs(args);

    const dash_step = b.step("dashboard", "Run the mining + mempool dashboard");
    dash_step.dependOn(&dash_cmd.step);

    // Benchmarks
    const bench_module = b.createModule(.{
        .root_source_file = b.path("benchmarks/sha256_bench.zig"),
        .target = target,
        .optimize = Optimize.ReleaseFast,
    });
    bench_module.addImport("crypto/sha256d.zig", b.createModule(.{
        .root_source_file = b.path("src/crypto/sha256d.zig"),
        .target = target,
        .optimize = Optimize.ReleaseFast,
    }));
    bench_module.link_libc = true;

    const bench = b.addExecutable(.{
        .name = "bench-sha256",
        .root_module = bench_module,
    });
    b.installArtifact(bench);

    const bench_cmd = b.addRunArtifact(bench);
    const bench_step = b.step("bench", "Run SHA256 benchmarks");
    bench_step.dependOn(&bench_cmd.step);

    // Mempool test executable
    const test_mempool_module = b.createModule(.{
        .root_source_file = b.path("src/test_mempool.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_mempool_exe = b.addExecutable(.{
        .name = "test-mempool",
        .root_module = test_mempool_module,
    });
    test_mempool_exe.root_module.link_libc = true;

    if (is_linux) b.installArtifact(test_mempool_exe);

    const test_mempool_cmd = b.addRunArtifact(test_mempool_exe);
    test_mempool_cmd.step.dependOn(b.getInstallStep());
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) test_mempool_cmd.addPassthruArgs() else if (b.args) |args| test_mempool_cmd.addArgs(args);

    const test_mempool_step = b.step("test-mempool", "Test Bitcoin P2P mempool connection");
    test_mempool_step.dependOn(&test_mempool_cmd.step);

    // Execution engine test executable
    const test_exec_module = b.createModule(.{
        .root_source_file = b.path("src/test_execution_engine.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_exec_exe = b.addExecutable(.{
        .name = "test-execution-engine",
        .root_module = test_exec_module,
    });

    // Link mbedTLS for TLS support
    linkMbedtls3(test_exec_exe.root_module, target);
    test_exec_exe.root_module.link_libc = true;

    if (is_linux) b.installArtifact(test_exec_exe);

    const test_exec_cmd = b.addRunArtifact(test_exec_exe);
    test_exec_cmd.step.dependOn(b.getInstallStep());
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) test_exec_cmd.addPassthruArgs() else if (b.args) |args| test_exec_cmd.addArgs(args);

    const test_exec_step = b.step("test-exec", "Test high-frequency execution engine");
    test_exec_step.dependOn(&test_exec_cmd.step);

    // TLS connection test executable
    const test_tls_module = b.createModule(.{
        .root_source_file = b.path("src/test_tls_connection.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_tls_exe = b.addExecutable(.{
        .name = "test-tls",
        .root_module = test_tls_module,
    });

    // Link mbedTLS for TLS support
    linkMbedtls3(test_tls_exe.root_module, target);
    test_tls_exe.root_module.link_libc = true;

    if (is_linux) b.installArtifact(test_tls_exe);

    const test_tls_cmd = b.addRunArtifact(test_tls_exe);
    test_tls_cmd.step.dependOn(b.getInstallStep());

    const test_tls_step = b.step("test-tls", "Test TLS connection to exchange");
    test_tls_step.dependOn(&test_tls_cmd.step);

    // Exchange client WebSocket test executable
    const test_exchange_module = b.createModule(.{
        .root_source_file = b.path("src/test_exchange_client.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_exchange_exe = b.addExecutable(.{
        .name = "test-exchange-client",
        .root_module = test_exchange_module,
    });

    // Link mbedTLS for TLS support
    linkMbedtls3(test_exchange_exe.root_module, target);
    test_exchange_exe.root_module.link_libc = true;

    if (is_linux) b.installArtifact(test_exchange_exe);

    const test_exchange_cmd = b.addRunArtifact(test_exchange_exe);
    test_exchange_cmd.step.dependOn(b.getInstallStep());

    const test_exchange_step = b.step("test-exchange", "Test WebSocket-over-TLS exchange connection");
    test_exchange_step.dependOn(&test_exchange_cmd.step);

    // ASIC Proxy executable (SentientTrader backend)
    const proxy_module = b.createModule(.{
        .root_source_file = b.path("src/main_proxy.zig"),
        .target = target,
        .optimize = optimize,
    });

    const proxy_exe = b.addExecutable(.{
        .name = "stratum-proxy",
        .root_module = proxy_module,
    });

    if (optimize == Optimize.ReleaseFast or optimize == Optimize.ReleaseSafe) {
        proxy_exe.root_module.addCMacro("ENABLE_SIMD", "1");
    }

    // Link SQLite3 for persistence
    linkSqlite3(proxy_exe.root_module, target);
    // Link mbedTLS for TLS pool connections
    linkMbedtls3(proxy_exe.root_module, target);
    proxy_exe.root_module.link_libc = true;

    if (is_linux) b.installArtifact(proxy_exe);

    const proxy_cmd = b.addRunArtifact(proxy_exe);
    proxy_cmd.step.dependOn(b.getInstallStep());
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) proxy_cmd.addPassthruArgs() else if (b.args) |args| proxy_cmd.addArgs(args);

    const proxy_step = b.step("proxy", "Run the ASIC Stratum proxy server");
    proxy_step.dependOn(&proxy_cmd.step);

    // Tests — rooted at the aggregator (src/tests.zig) so every in-tree test
    // block is referenced and actually runs, not just the one in main.zig.
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The aggregated modules need the same system libraries their non-test
    // builds link: mbedTLS (crypto/tls_mbedtls), SQLite3 (storage/sqlite), and libc.
    linkMbedtls3(test_module, target);
    linkSqlite3(test_module, target);
    // crypto/tls.zig, whose tests run on Linux only.
    if (is_linux) {
        _ = addC(test_module, target, "bearssl_c");
        test_module.linkSystemLibrary("bearssl", .{});
    }
    test_module.link_libc = true;

    const tests = b.addTest(.{
        .root_module = test_module,
    });

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

/// Translate include/<name>.h and give it to `mod` as the import `name`.
fn addC(mod: *std.Build.Module, target: std.Build.ResolvedTarget, name: []const u8) *std.Build.Step.TranslateC {
    const b = mod.owner;
    const tc = b.addTranslateC(.{
        .root_source_file = b.path(b.fmt("include/{s}.h", .{name})),
        .target = target,
        .optimize = mod.optimize orelse Optimize.ReleaseFast,
        .link_libc = true,
    });
    // Zig 0.16 does not look here by itself. Searched last, behind Zig's own libc headers.
    if (target.result.os.tag == .linux and target.query.isNativeOs())
        tc.addAfterIncludePath(.{ .cwd_relative = "/usr/include" });
    mod.addImport(name, tc.createModule());
    return tc;
}

fn linkSqlite3(mod: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    _ = addC(mod, target, "sqlite3_c");
    mod.linkSystemLibrary("sqlite3", .{});
}

/// Link against mbedtls 3.x. macOS Homebrew `mbedtls` is 4.x which removed
/// the public entropy/ctr_drbg headers this codebase uses, so pin to
/// `mbedtls@3` explicitly and bypass pkg-config.
fn linkMbedtls3(mod: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    const tc = addC(mod, target, "mbedtls_c");
    if (target.result.os.tag == .macos) {
        const prefix = "/opt/homebrew/opt/mbedtls@3";
        tc.addIncludePath(.{ .cwd_relative = prefix ++ "/include" });
        mod.addIncludePath(.{ .cwd_relative = prefix ++ "/include" });
        mod.addLibraryPath(.{ .cwd_relative = prefix ++ "/lib" });
        mod.linkSystemLibrary("mbedtls", .{ .use_pkg_config = .no });
        mod.linkSystemLibrary("mbedx509", .{ .use_pkg_config = .no });
        mod.linkSystemLibrary("mbedcrypto", .{ .use_pkg_config = .no });
    } else {
        mod.linkSystemLibrary("mbedtls", .{});
        mod.linkSystemLibrary("mbedx509", .{});
        mod.linkSystemLibrary("mbedcrypto", .{});
    }
}
