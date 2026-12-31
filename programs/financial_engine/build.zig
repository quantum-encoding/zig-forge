const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Checked gzip/zlib decoding and HTTP body reading.
    const inflate = b.createModule(.{ .root_source_file = b.path("../zig_inflate/src/lib.zig") });

    // WebSocket dependency commented out - implementing without external deps for now
    // const websocket_dep = b.dependency("websocket", .{
    //     .target = target,
    //     .optimize = optimize,
    // });

    // ========================================================================
    // Core FFI Static Library (ZERO DEPENDENCIES)
    // ========================================================================

    const core_module = b.createModule(.{
        .root_source_file = b.path("src/financial_core.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zig_inflate", .module = inflate }},
    });

    const core_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "financial_core",
        .root_module = core_module,
    });

    core_lib.root_module.link_libc = true;
    // NO ZMQ, NO EXTERNAL DEPS

    // Install the core library
    b.installArtifact(core_lib);

    const core_step = b.step("core", "Build core FFI static library (zero deps)");
    core_step.dependOn(&b.addInstallArtifact(core_lib, .{}).step);

    // ========================================================================
    // Android ARM64 Cross-Compilation Target (Core Library Only)
    // ========================================================================

    const android_target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .linux,
        .abi = .android,
    });

    const android_core_module = b.createModule(.{
        .root_source_file = b.path("src/financial_core.zig"),
        .target = android_target,
        .optimize = Optimize.ReleaseFast,
        .imports = &.{.{ .name = "zig_inflate", .module = inflate }},
    });

    const android_core_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "financial_core",
        .root_module = android_core_module,
    });

    android_core_lib.root_module.link_libc = true;
    android_core_lib.root_module.strip = true;
    // PIC is REQUIRED for static libs that get linked into Android's
    // final .so (Tauri Android builds the Rust crate as cdylib).
    // Without it, ld.lld rejects R_AARCH64_ABS64 and TLS local-exec
    // relocations with "cannot be used with -shared" / "recompile
    // with -fPIC". Zig's static-lib default is non-PIC because the
    // typical consumer is a static binary; the Android shared-lib
    // case is the exception that requires this opt-in.
    android_core_lib.root_module.pic = true;

    const android_core_install = b.addInstallArtifact(android_core_lib, .{
        .dest_dir = .{ .override = .{ .custom = "lib/android-arm64" } },
    });

    // Android financial_engine (full FFI, but ZMQ stubbed out at runtime)
    const android_ffi_module = b.createModule(.{
        .root_source_file = b.path("src/ffi.zig"),
        .target = android_target,
        .optimize = Optimize.ReleaseFast,
        .imports = &.{.{ .name = "zig_inflate", .module = inflate }},
    });

    const android_ffi_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "financial_engine",
        .root_module = android_ffi_module,
    });

    android_ffi_lib.root_module.link_libc = true;
    // Note: NO ZMQ linking for Android - ZMQ is stubbed in execution.zig
    android_ffi_lib.root_module.strip = true;
    // PIC — see comment on android_core_lib above. Required because
    // this lib gets linked into Tauri's Android cdylib output.
    android_ffi_lib.root_module.pic = true;

    const android_ffi_install = b.addInstallArtifact(android_ffi_lib, .{
        .dest_dir = .{ .override = .{ .custom = "lib/android-arm64" } },
    });

    const android_step = b.step("android", "Build FFI libs for Android ARM64 (ZMQ stubbed)");
    android_step.dependOn(&android_core_install.step);
    android_step.dependOn(&android_ffi_install.step);

    // ========================================================================
    // Full FFI Static Library (with ZMQ dependencies)
    // ========================================================================

    const ffi_module = b.createModule(.{
        .root_source_file = b.path("src/ffi.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zig_inflate", .module = inflate }},
    });

    const ffi_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "financial_engine",
        .root_module = ffi_module,
    });

    ffi_lib.root_module.link_libc = true;
    ffi_lib.root_module.linkSystemLibrary("zmq", .{});
    ffi_lib.installHeader(b.path("include/financial_engine.h"), "financial_engine.h");

    // Install the static library
    b.installArtifact(ffi_lib);

    const ffi_step = b.step("ffi", "Build full FFI static library (with ZMQ)");
    ffi_step.dependOn(&b.addInstallArtifact(ffi_lib, .{}).step);

    // Main executable
    const exe = b.addExecutable(.{
        .name = "zig-financial-engine",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zig_inflate", .module = inflate }},
        }),
    });

    exe.root_module.link_libc = true;

    // WebSocket module commented out for now
    // exe.root_module.addImport("websocket", websocket_dep.module("websocket"));

    // Install the executable
    b.installArtifact(exe);
    
    // HFT System executable
    const hft_exe = b.addExecutable(.{
        .name = "hft-system",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hft_system.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zig_inflate", .module = inflate }},
        }),
    });

    // Link with ZMQ library
    hft_exe.root_module.linkSystemLibrary("zmq", .{});
    hft_exe.root_module.link_libc = true;

    b.installArtifact(hft_exe);
    
    // Alpaca test executable (file missing - commented out)
    // const alpaca_exe = b.addExecutable(.{
    //     .name = "alpaca-test",
    //     .root_module = b.createModule(.{
    //         .root_source_file = b.path("src/alpaca_test.zig"),
    //         .target = target,
    //         .optimize = optimize,
    //     }),
    // });
    //
    // // WebSocket modules commented out for now
    // // alpaca_exe.root_module.addImport("websocket", websocket_dep.module("websocket"));
    //
    // b.installArtifact(alpaca_exe);
    
    // Live trading executable
    const live_exe = b.addExecutable(.{
        .name = "live-trading",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/live_trading.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zig_inflate", .module = inflate }},
        }),
    });

    // Link with ZMQ library
    live_exe.root_module.linkSystemLibrary("zmq", .{});
    live_exe.root_module.link_libc = true;

    // live_exe.root_module.addImport("websocket", websocket_dep.module("websocket"));

    b.installArtifact(live_exe);

    // Real HFT System executable
    // NOTE: Force ReleaseFast due to Zig 0.16 dev DWARF bug with libwebsockets/libsystemd in Debug mode
    const real_hft_optimize = if (optimize == Optimize.Debug) Optimize.ReleaseFast else optimize;
    const real_hft_exe = b.addExecutable(.{
        .name = "real-hft-system",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hft_alpaca_real.zig"),
            .target = target,
            .optimize = real_hft_optimize,
            .imports = &.{.{ .name = "zig_inflate", .module = inflate }},
        }),
    });

    // Link with libwebsockets for real WebSocket connectivity
    const websockets_c = b.addTranslateC(.{
        .root_source_file = b.path("include/libwebsockets_c.h"),
        .target = target,
        .optimize = Optimize.ReleaseFast,
        .link_libc = true,
    });
    real_hft_exe.root_module.addImport("libwebsockets_c", websockets_c.createModule());
    real_hft_exe.root_module.linkSystemLibrary("websockets", .{});
    real_hft_exe.root_module.linkSystemLibrary("zmq", .{});
    real_hft_exe.root_module.link_libc = true;

    b.installArtifact(real_hft_exe);
    
    // Trading API test executable
    const trading_api_exe = b.addExecutable(.{
        .name = "trading-api-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/alpaca_trading_api.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zig_inflate", .module = inflate }},
        }),
    });
    trading_api_exe.root_module.link_libc = true;

    b.installArtifact(trading_api_exe);
    
    // Real connection test executable (file missing - commented out)
    // const real_test_exe = b.addExecutable(.{
    //     .name = "real-connection-test",
    //     .root_module = b.createModule(.{
    //         .root_source_file = b.path("src/real_connection_test.zig"),
    //         .target = target,
    //         .optimize = optimize,
    //     }),
    // });
    //
    // // real_test_exe.root_module.addImport("websocket", websocket_dep.module("websocket"));
    //
    // b.installArtifact(real_test_exe);
    
    // Run commands
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_cmd.addPassthruArgs() else if (b.args) |args| run_cmd.addArgs(args);
    
    const run_step = b.step("run", "Run the main application");
    run_step.dependOn(&run_cmd.step);
    
    // Test command (commented out - file missing)
    // const alpaca_run_cmd = b.addRunArtifact(alpaca_exe);
    // const alpaca_run_step = b.step("test-alpaca", "Test Alpaca connection");
    // alpaca_run_step.dependOn(&alpaca_run_cmd.step);
    
    // Live trading command
    const live_run_cmd = b.addRunArtifact(live_exe);
    const live_run_step = b.step("live", "Run live trading system");
    live_run_step.dependOn(&live_run_cmd.step);
    
    // Real HFT system command
    const real_hft_run_cmd = b.addRunArtifact(real_hft_exe);
    const real_hft_run_step = b.step("real-hft", "Run real HFT system with Alpaca");
    real_hft_run_step.dependOn(&real_hft_run_cmd.step);
    
    // Trading API test command
    const trading_api_run_cmd = b.addRunArtifact(trading_api_exe);
    const trading_api_run_step = b.step("test-trading-api", "Test Alpaca trading API");
    trading_api_run_step.dependOn(&trading_api_run_cmd.step);

    // ========================================================================
    // Sentient Network Signal Broadcast
    // ========================================================================

    // Signal Broadcast static library (for Rust FFI)
    const signal_module = b.createModule(.{
        .root_source_file = b.path("src/signal_broadcast.zig"),
        .target = target,
        .optimize = optimize,
    });

    const signal_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "signal_broadcast",
        .root_module = signal_module,
    });

    signal_lib.root_module.link_libc = true;
    signal_lib.root_module.linkSystemLibrary("zmq", .{});
    signal_lib.installHeader(b.path("include/signal_broadcast.h"), "signal_broadcast.h");

    b.installArtifact(signal_lib);

    const signal_lib_step = b.step("signal-lib", "Build signal broadcast static library");
    signal_lib_step.dependOn(&b.addInstallArtifact(signal_lib, .{}).step);

    // Signal Broadcast executable (test server/client)
    const signal_exe = b.addExecutable(.{
        .name = "signal-broadcast",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/signal_broadcast.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    signal_exe.root_module.link_libc = true;
    signal_exe.root_module.linkSystemLibrary("zmq", .{});

    b.installArtifact(signal_exe);

    // Signal server command
    const signal_server_cmd = b.addRunArtifact(signal_exe);
    signal_server_cmd.addArg("server");
    const signal_server_step = b.step("signal-server", "Run signal broadcast server");
    signal_server_step.dependOn(&signal_server_cmd.step);

    // Signal client command
    const signal_client_cmd = b.addRunArtifact(signal_exe);
    signal_client_cmd.addArg("client");
    const signal_client_step = b.step("signal-client", "Run signal broadcast client");
    signal_client_step.dependOn(&signal_client_cmd.step);

    // ========================================================================
    // Coinbase FIX 5.0 Executor (Institutional Trading)
    // ========================================================================

    // Coinbase FIX static library (for Rust FFI)
    const coinbase_fix_module = b.createModule(.{
        .root_source_file = b.path("src/coinbase_fix_ffi.zig"),
        .target = target,
        .optimize = optimize,
    });

    const coinbase_fix_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "coinbase_fix",
        .root_module = coinbase_fix_module,
    });

    coinbase_fix_lib.root_module.link_libc = true;
    // Link mbedTLS for TLS support (pin to mbedtls@3 on macOS — mbedtls 4.x
    // moved entropy/ctr_drbg headers and breaks the 3.x C API used here)
    linkMbedtls3(coinbase_fix_lib.root_module, target);
    coinbase_fix_lib.installHeader(b.path("include/coinbase_fix.h"), "coinbase_fix.h");

    b.installArtifact(coinbase_fix_lib);

    const coinbase_fix_step = b.step("coinbase-fix", "Build Coinbase FIX static library");
    coinbase_fix_step.dependOn(&b.addInstallArtifact(coinbase_fix_lib, .{}).step);

    // Coinbase FIX test executable
    const coinbase_fix_exe = b.addExecutable(.{
        .name = "coinbase-fix-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/coinbase_executor.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    coinbase_fix_exe.root_module.link_libc = true;
    // Link mbedTLS for TLS support (see linkMbedtls3 note above)
    linkMbedtls3(coinbase_fix_exe.root_module, target);

    b.installArtifact(coinbase_fix_exe);

    // Coinbase FIX demo command
    const coinbase_fix_run_cmd = b.addRunArtifact(coinbase_fix_exe);
    const coinbase_fix_run_step = b.step("coinbase-fix-demo", "Run Coinbase FIX executor demo");
    coinbase_fix_run_step.dependOn(&coinbase_fix_run_cmd.step);

    // Android ARM64 Coinbase FIX library
    // Note: For Android with TLS, you need to:
    // 1. Cross-compile mbedTLS for Android ARM64 using NDK
    // 2. Link the cross-compiled libraries here
    // For now, Android build works but TLS must be disabled at runtime
    const android_coinbase_fix_module = b.createModule(.{
        .root_source_file = b.path("src/coinbase_fix_ffi.zig"),
        .target = android_target,
        .optimize = Optimize.ReleaseFast,
    });

    const android_coinbase_fix_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "coinbase_fix",
        .root_module = android_coinbase_fix_module,
    });

    android_coinbase_fix_lib.root_module.link_libc = true;
    android_coinbase_fix_lib.root_module.strip = true;
    // Android: Link pre-built mbedTLS if available, otherwise TLS disabled at runtime
    // To enable TLS on Android:
    // 1. Build mbedTLS with NDK: cmake -DCMAKE_TOOLCHAIN_FILE=$NDK/build/cmake/android.toolchain.cmake -DANDROID_ABI=arm64-v8a ..
    // 2. Uncomment these lines and set library path:
    // android_coinbase_fix_lib.addLibraryPath(.{ .cwd_relative = "deps/mbedtls-android-arm64/lib" });
    // android_coinbase_fix_lib.root_module.linkSystemLibrary("mbedtls", .{});
    // android_coinbase_fix_lib.root_module.linkSystemLibrary("mbedcrypto", .{});
    // android_coinbase_fix_lib.root_module.linkSystemLibrary("mbedx509", .{});

    const android_coinbase_fix_install = b.addInstallArtifact(android_coinbase_fix_lib, .{
        .dest_dir = .{ .override = .{ .custom = "lib/android-arm64" } },
    });

    android_step.dependOn(&android_coinbase_fix_install.step);

    // ========================================================================
    // Tests
    // ========================================================================

    const signal_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/signal_broadcast.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    signal_tests.root_module.link_libc = true;
    signal_tests.root_module.linkSystemLibrary("zmq", .{});

    // order_sender unit tests — exercises the JSON wire format produced
    // by sendOrder without actually hitting ZMQ. Validates Decimal
    // serialization as quoted strings, JSON-injection safety on the
    // symbol field, and monotonic signal_id behavior.
    const order_sender_test_module = b.createModule(.{
        .root_source_file = b.path("src/order_sender.zig"),
        .target = target,
        .optimize = optimize,
    });
    order_sender_test_module.link_libc = true;
    order_sender_test_module.linkSystemLibrary("zmq", .{});

    const order_sender_tests = b.addTest(.{
        .root_module = order_sender_test_module,
    });

    // Multi-tenant / Praetorian Guard tests — exercises the BPS capital-
    // allocation gate (exact integer/Decimal math) and the 0.16 concurrency
    // migration (atomic SpinLock, libc nanosleep). Rooted at praetorian_guard
    // (which transitively pulls in multi_tenant_engine); needs libc for the
    // clock_gettime / nanosleep helpers in sync.zig.
    const hft_tenant_test_module = b.createModule(.{
        .root_source_file = b.path("src/praetorian_guard.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zig_inflate", .module = inflate }},
    });
    hft_tenant_test_module.link_libc = true;
    const hft_tenant_tests = b.addTest(.{
        .root_module = hft_tenant_test_module,
    });
    const run_hft_tenant_tests = b.addRunArtifact(hft_tenant_tests);

    const runaway_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/runaway_protection.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });

    const http_client_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/http_client.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zig_inflate", .module = inflate }},
        }),
    });
    const run_http_client_tests = b.addRunArtifact(http_client_tests);
    b.step("test-http", "Run the HTTP client tests only").dependOn(&run_http_client_tests.step);

    const ffi_tests = b.addTest(.{ .root_module = ffi_module });

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(ffi_tests).step);
    test_step.dependOn(&run_http_client_tests.step);
    test_step.dependOn(&b.addRunArtifact(signal_tests).step);
    test_step.dependOn(&b.addRunArtifact(order_sender_tests).step);
    test_step.dependOn(&run_hft_tenant_tests.step);
    test_step.dependOn(&b.addRunArtifact(runaway_tests).step);

    // Standalone step for order_sender — signal_broadcast tests have
    // pre-existing compile failures unrelated to the order_sender Batch 4
    // refactor; this step lets that work be verified in isolation.
    const order_sender_test_step = b.step("test-order-sender", "Run order_sender unit tests only");
    order_sender_test_step.dependOn(&b.addRunArtifact(order_sender_tests).step);

    // Dedicated step for the multi-tenant / capital-allocation gate tests.
    const hft_tenant_test_step = b.step("test-hft-tenant", "Run multi-tenant Praetorian Guard tests only");
    hft_tenant_test_step.dependOn(&run_hft_tenant_tests.step);
}

/// Link against mbedtls 3.x. On macOS, Homebrew's `mbedtls` formula is 4.x
/// which removed the public `mbedtls/entropy.h` and `mbedtls/ctr_drbg.h`
/// headers; pin to the `mbedtls@3` keg. On Linux, fall back to system paths.
///
/// Also gives the module "mbedtls_c" (src/tls_client.zig's mbedtls bindings): Zig 0.17
/// removed @cImport, so include/mbedtls_c.h goes through the build's translate-c step with
/// the same include path.
fn linkMbedtls3(mod: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    const b = mod.owner;
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("include/mbedtls_c.h"),
        .target = target,
        .optimize = mod.optimize orelse Optimize.ReleaseFast,
        .link_libc = true,
    });
    mod.addImport("mbedtls_c", tc.createModule());
    if (target.result.os.tag == .macos) {
        // Pin explicitly to mbedtls@3; bypass pkg-config (which resolves
        // to the default keg — currently mbedtls 4.x — and leaks its headers).
        const prefix = "/opt/homebrew/opt/mbedtls@3";
        tc.addIncludePath(.{ .cwd_relative = prefix ++ "/include" });
        mod.addIncludePath(.{ .cwd_relative = prefix ++ "/include" });
        mod.addLibraryPath(.{ .cwd_relative = prefix ++ "/lib" });
        mod.linkSystemLibrary("mbedtls", .{ .use_pkg_config = .no });
        mod.linkSystemLibrary("mbedcrypto", .{ .use_pkg_config = .no });
        mod.linkSystemLibrary("mbedx509", .{ .use_pkg_config = .no });
    } else {
        // Arch Linux keeps version 3 here, as its default is a later one.
        const include = "/usr/include/mbedtls3";
        if (target.query.isNativeOs()) if (std.Io.Dir.cwd().access(b.graph.io, include, .{})) {
            tc.addIncludePath(.{ .cwd_relative = include });
            mod.addIncludePath(.{ .cwd_relative = include });
            mod.addLibraryPath(.{ .cwd_relative = "/usr/lib/mbedtls3" });
        } else |_| {};
        mod.linkSystemLibrary("mbedtls", .{});
        mod.linkSystemLibrary("mbedcrypto", .{});
        mod.linkSystemLibrary("mbedx509", .{});
    }
}