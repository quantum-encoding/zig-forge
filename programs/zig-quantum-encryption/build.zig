const std = @import("std");

// Zig 0.17 renamed the optimize tags (Debug/ReleaseSafe/ReleaseFast/ReleaseSmall became
// debug/safe/fast/small) and keeps the old names only as declarations on the enum, which an
// enum literal cannot reach; naming them through the type compiles on 0.16 and 0.17.
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // ========================================================================
    // Cross-Platform Target Definitions
    // ========================================================================

    const CrossTarget = struct {
        name: []const u8,
        query: std.Target.Query,
    };

    // Apple targets name their deployment floor (26.0, the fleet's): un-versioned ones take
    // Zig's default, which 0.17 moved to macOS 15 / iOS 18, and an object newer than the app
    // linking it makes ld64 warn "built for newer" while the floor silently moves.
    const apple_floor: std.Target.Query.OsVersion = .{ .semver = .{ .major = 26, .minor = 0, .patch = 0 } };

    const cross_targets = [_]CrossTarget{
        // Desktop platforms for Tauri
        .{ .name = "macos-arm64", .query = .{ .cpu_arch = .aarch64, .os_tag = .macos, .os_version_min = apple_floor } },
        .{ .name = "macos-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .macos, .os_version_min = apple_floor } },
        // MSVC ABI: what Rust's x86_64-pc-windows-msvc links with link.exe. Zig's
        // default Windows ABI is GNU, whose bundled compiler_rt.obj link.exe
        // refuses (LNK1143 "no symbol for COMDAT section").
        .{ .name = "windows-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .msvc } },
        .{ .name = "linux-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .linux } },
        // Mobile platforms (future)
        .{ .name = "ios-arm64", .query = .{ .cpu_arch = .aarch64, .os_tag = .ios, .os_version_min = apple_floor } },
        .{ .name = "android-arm64", .query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .android } },
        .{ .name = "android-arm32", .query = .{ .cpu_arch = .arm, .os_tag = .linux, .abi = .android } },
    };

    // ========================================================================
    // Quantum Vault FFI Library (Unified API)
    // ========================================================================

    // FFI static library for native target
    const ffi_lib_mod = b.createModule(.{
        .root_source_file = b.path("src/quantum_vault_ffi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // Link bcrypt on Windows for BCryptGenRandom
    if (target.result.os.tag == .windows) {
        ffi_lib_mod.linkSystemLibrary("bcrypt", .{});
    }

    const ffi_static_lib = b.addLibrary(.{
        .linkage = .static,
        // NOTE: artifact name MUST match quantum_crypto-sys/build.rs expectations
        // (`quantum_crypto` native + `quantum_crypto_<platform>` cross). Renamed
        // from `quantum_vault` to align with the quantum_vault→quantum_crypto rename.
        .name = "quantum_crypto",
        .root_module = ffi_lib_mod,
    });
    // Static archives are linked by NON-Zig linkers (cc, rust-lld, Xcode). Zig's compiler-rt is
    // not on their search path, so it must travel inside the archive: ML-DSA signing has a
    // ~126 KiB stack frame, which makes x86-64 builds call `__zig_probe_stack`, and without this
    // every C or Rust consumer on x86-64 Linux failed to link with that symbol undefined.
    ffi_static_lib.bundle_compiler_rt = true;
    b.installArtifact(ffi_static_lib);

    // FFI shared library for dynamic linking
    const ffi_shared_mod = b.createModule(.{
        .root_source_file = b.path("src/quantum_vault_ffi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // Link bcrypt on Windows for BCryptGenRandom
    if (target.result.os.tag == .windows) {
        ffi_shared_mod.linkSystemLibrary("bcrypt", .{});
    }

    const ffi_shared_lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "quantum_crypto_shared",
        .root_module = ffi_shared_mod,
    });
    b.installArtifact(ffi_shared_lib);

    // ========================================================================
    // Legacy ML-KEM Library (for backward compatibility)
    // ========================================================================

    const lib_mod = b.createModule(.{
        .root_source_file = b.path("src/ml_kem_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = "quantum-crypto-pqc",
        .root_module = lib_mod,
    });
    lib.bundle_compiler_rt = true;
    b.installArtifact(lib);

    // ========================================================================
    // Cross-Compilation Targets
    // ========================================================================

    // Cross-compilation step - now supports all platforms via src/rng.zig
    const cross_step = b.step("cross", "Build for all cross-compilation targets");

    // Build for all defined cross-compilation targets
    inline for (cross_targets) |ct| {
        const cross_target = b.resolveTargetQuery(ct.query);

        // Use ReleaseFast for iOS to avoid dyld debug symbols
        // iOS doesn't support __dyld_get_image_header_containing_address
        const opt_mode: Optimize = if (ct.query.os_tag == .ios)
            Optimize.ReleaseFast
        else
            Optimize.ReleaseSafe;

        const cross_mod = b.createModule(.{
            .root_source_file = b.path("src/quantum_vault_ffi.zig"),
            .target = cross_target,
            .optimize = opt_mode,
            .link_libc = true,
            // Position-independent code is REQUIRED for the static lib to link
            // into the Android `-shared` cdylib: without it, ld.lld rejects the
            // TLS local-exec relocations (R_AARCH64_TLSLE_*) that Zig std's
            // `Io.Threaded` random path now emits. PIC is also correct/required
            // on the Apple targets, so enable it for every cross target.
            .pic = true,
            // Disable stack traces for iOS (avoids dyld symbols)
            .strip = if (ct.query.os_tag == .ios) true else false,
        });

        // No -lbcrypt for the Windows archive: a static archive links nothing,
        // the consumer links bcrypt for BCryptGenRandom (quantum-crypto-sys's
        // build.rs does), and for the MSVC ABI Zig would look for the Windows
        // SDK's bcrypt.lib, which a cross-compiling Mac does not have.

        const cross_lib = b.addLibrary(.{
            .linkage = .static,
            .name = "quantum_crypto_" ++ ct.name,
            .root_module = cross_mod,
        });

        cross_lib.bundle_compiler_rt = true;
        b.installArtifact(cross_lib);
        cross_step.dependOn(&cross_lib.step);
    }

    // ========================================================================
    // Secrets CLI — Encrypted secret manager
    // ========================================================================

    const secrets_mod = b.createModule(.{
        .root_source_file = b.path("tools/secrets.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const secrets_exe = b.addExecutable(.{
        .name = "secrets",
        .root_module = secrets_mod,
    });
    b.installArtifact(secrets_exe);

    const run_secrets = b.addRunArtifact(secrets_exe);
    // Zig 0.17 removed `b.args` (configure logic can no longer see run arguments) in
    // favour of `addPassthruArgs`, which 0.16 does not have; the comptime branch keeps
    // both compiling.
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_secrets.addPassthruArgs() else if (b.args) |args| run_secrets.addArgs(args);
    const secrets_step = b.step("secrets", "Build and run secrets CLI");
    secrets_step.dependOn(&run_secrets.step);

    // Cross-compile secrets for distribution
    const secrets_cross_step = b.step("secrets-cross", "Cross-compile secrets CLI");
    inline for ([_]CrossTarget{
        .{ .name = "macos-arm64", .query = .{ .cpu_arch = .aarch64, .os_tag = .macos, .os_version_min = apple_floor } },
        .{ .name = "macos-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .macos, .os_version_min = apple_floor } },
        .{ .name = "linux-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .linux } },
        .{ .name = "linux-arm64", .query = .{ .cpu_arch = .aarch64, .os_tag = .linux } },
    }) |ct| {
        const s_mod = b.createModule(.{
            .root_source_file = b.path("tools/secrets.zig"),
            .target = b.resolveTargetQuery(ct.query),
            .optimize = Optimize.ReleaseSafe,
            .link_libc = true,
        });
        const s_exe = b.addExecutable(.{
            .name = "secrets-" ++ ct.name,
            .root_module = s_mod,
        });
        b.installArtifact(s_exe);
        secrets_cross_step.dependOn(&s_exe.step);
    }

    // ========================================================================
    // Header Generation Tool
    // ========================================================================

    const gen_header_step = b.step("gen-header", "Generate C header file");

    // Build a small tool that extracts and writes the header
    const gen_header_mod = b.createModule(.{
        .root_source_file = b.path("tools/gen_header.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "quantum_vault_ffi", .module = b.createModule(.{
                .root_source_file = b.path("src/quantum_vault_ffi.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }) },
        },
    });

    const gen_header_exe = b.addExecutable(.{
        .name = "gen_header",
        .root_module = gen_header_mod,
    });

    const run_gen_header = b.addRunArtifact(gen_header_exe);
    gen_header_step.dependOn(&run_gen_header.step);

    // ========================================================================
    // Hybrid KEM vector generator (docs/HYBRID-V2.md)
    // ========================================================================

    const hybrid_vectors_step = b.step("hybrid-vectors", "Print hybrid KEM combiner and full-path known-answer vectors");

    const hybrid_vectors_mod = b.createModule(.{
        .root_source_file = b.path("tools/hybrid_vectors.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "hybrid", .module = b.createModule(.{
                .root_source_file = b.path("src/hybrid.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }) },
        },
    });

    const hybrid_vectors_exe = b.addExecutable(.{
        .name = "hybrid_vectors",
        .root_module = hybrid_vectors_mod,
    });

    const run_hybrid_vectors = b.addRunArtifact(hybrid_vectors_exe);
    hybrid_vectors_step.dependOn(&run_hybrid_vectors.step);

    // ========================================================================
    // Test Modules
    // ========================================================================

    // FFI tests
    const ffi_test_mod = b.createModule(.{
        .root_source_file = b.path("src/quantum_vault_ffi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const ffi_tests = b.addTest(.{
        .root_module = ffi_test_mod,
    });
    const run_ffi_tests = b.addRunArtifact(ffi_tests);

    // Core NTT operations
    const ntt_test_mod = b.createModule(.{
        .root_source_file = b.path("src/ml_kem.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const ntt_tests = b.addTest(.{
        .root_module = ntt_test_mod,
    });
    const run_ntt_tests = b.addRunArtifact(ntt_tests);

    // High-level API
    const api_test_mod = b.createModule(.{
        .root_source_file = b.path("src/ml_kem_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const api_tests = b.addTest(.{
        .root_module = api_test_mod,
    });
    const run_api_tests = b.addRunArtifact(api_tests);

    // Hybrid ML-KEM + X25519
    const hybrid_test_mod = b.createModule(.{
        .root_source_file = b.path("src/hybrid.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const hybrid_tests = b.addTest(.{
        .root_module = hybrid_test_mod,
    });
    const run_hybrid_tests = b.addRunArtifact(hybrid_tests);

    // NIST ACVP test vectors
    const nist_test_mod = b.createModule(.{
        .root_source_file = b.path("src/nist_vectors.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const nist_tests = b.addTest(.{
        .root_module = nist_test_mod,
    });
    const run_nist_tests = b.addRunArtifact(nist_tests);

    // ML-DSA-65 signatures (single unified FIPS 204 implementation)
    const dsa_test_mod = b.createModule(.{
        .root_source_file = b.path("src/ml_dsa.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const dsa_tests = b.addTest(.{
        .root_module = dsa_test_mod,
    });
    const run_dsa_tests = b.addRunArtifact(dsa_tests);

    // NIST FIPS 204 ML-DSA-65 KAT anchors (external validation harness)
    const dsa_kat_mod = b.createModule(.{
        .root_source_file = b.path("src/ml_dsa_tier1_anchors.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const dsa_kat_tests = b.addTest(.{
        .root_module = dsa_kat_mod,
    });
    const run_dsa_kat_tests = b.addRunArtifact(dsa_kat_tests);

    // NIST FIPS 203 ML-KEM-768 KAT anchors (external validation harness)
    const kem_kat_mod = b.createModule(.{
        .root_source_file = b.path("src/ml_kem_tier1_anchors.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const kem_kat_tests = b.addTest(.{
        .root_module = kem_kat_mod,
    });
    const run_kem_kat_tests = b.addRunArtifact(kem_kat_tests);

    // secrets CLI vault primitives (serialize/set-bounds/encrypt-decrypt + Argon2id anchor)
    const secrets_test_mod = b.createModule(.{
        .root_source_file = b.path("tools/secrets.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const secrets_tests = b.addTest(.{
        .root_module = secrets_test_mod,
    });
    const run_secrets_tests = b.addRunArtifact(secrets_tests);

    // Differential tests against std.crypto's independent ML-KEM / ML-DSA (test-only dependency)
    const differential_test_mod = b.createModule(.{
        .root_source_file = b.path("src/differential_std.zig"),
        .target = target,
        // These loops sign and verify thousands of times; Debug would take minutes.
        .optimize = if (optimize == Optimize.Debug) Optimize.ReleaseSafe else optimize,
        .link_libc = true,
    });
    const differential_tests = b.addTest(.{
        .root_module = differential_test_mod,
    });
    const run_differential_tests = b.addRunArtifact(differential_tests);

    // Every ML-KEM-768 / ML-DSA-65 case of the NIST ACVP gen-val set the interface can express
    // (src/acvp_kats.zig; data in testdata/acvp/, extracted by tools/extract_acvp.py).
    const acvp_kat_mod = b.createModule(.{
        .root_source_file = b.path("src/acvp_kats.zig"),
        .target = target,
        // 60 signatures + 30 verifications over 2.5 MB of hex; Debug is needlessly slow.
        .optimize = if (optimize == Optimize.Debug) Optimize.ReleaseSafe else optimize,
        .link_libc = true,
    });
    inline for (.{
        "mlkem768_keygen",  "mlkem768_encaps", "mlkem768_decaps", "mlkem768_dkcheck",
        "mlkem768_ekcheck", "mldsa65_keygen",  "mldsa65_siggen",  "mldsa65_sigver",
    }) |name| {
        acvp_kat_mod.addAnonymousImport("acvp_" ++ name, .{ .root_source_file = b.path("testdata/acvp/" ++ name ++ ".txt") });
    }
    const run_acvp_kat_tests = b.addRunArtifact(b.addTest(.{ .root_module = acvp_kat_mod }));

    // The hybrid KEM's classical half: RFC 7748, Wycheproof X25519, ACVP SHA3-256 / HMAC-SHA3-256
    // and the Rust differential corpus for X25519 and the combiners (src/classical_conformance.zig).
    const classical_mod = b.createModule(.{
        .root_source_file = b.path("src/classical_conformance.zig"),
        .target = target,
        .optimize = if (optimize == Optimize.Debug) Optimize.ReleaseSafe else optimize,
        .link_libc = true,
    });
    for ([_][2][]const u8{
        .{ "rfc7748_x25519", "testdata/rfc7748/x25519.txt" },
        .{ "wycheproof_x25519", "testdata/wycheproof/x25519_test.json" },
        .{ "acvp_sha3_256_aft", "testdata/acvp/sha3_256_aft.txt" },
        .{ "acvp_sha3_256_mct", "testdata/acvp/sha3_256_mct.txt" },
        .{ "acvp_hmac_sha3_256", "testdata/acvp/hmac_sha3_256.txt" },
        .{ "rust_reference", "testdata/differential/rust_reference.txt" },
    }) |imp| classical_mod.addAnonymousImport(imp[0], .{ .root_source_file = b.path(imp[1]) });
    const run_classical_tests = b.addRunArtifact(b.addTest(.{ .root_module = classical_mod }));

    const sums_mod = b.createModule(.{ .root_source_file = b.path("src/sums.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "unluckysample", "strcmp" }) |name| {
        sums_mod.addAnonymousImport(b.fmt("cctv_{s}", .{name}), .{ .root_source_file = b.path(b.fmt("testdata/cctv/{s}.txt", .{name})) });
    }
    sums_mod.addAnonymousImport("wycheproof_mldsa65_sign", .{ .root_source_file = b.path("testdata/wycheproof/mldsa65_sign.txt") });
    const run_sums_tests = b.addRunArtifact(b.addTest(.{ .root_module = sums_mod }));

    // Checks stay on: a panic is a finding too.
    const pq = b.addModule("quantum_crypto", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][2][]const u8{ .{ "vectors", "Build tools/vectors, for test vectors that are not kept here" }, .{ "oqs", "Build tools/oqs, which needs liboqs" } }) |tool| {
        const m = b.createModule(.{ .root_source_file = b.path(b.fmt("tools/{s}.zig", .{tool[0]})), .target = target, .optimize = optimize, .link_libc = true });
        m.addImport("pq", pq);
        if (std.mem.eql(u8, tool[0], "oqs")) for ([_][]const u8{ "oqs", "crypto" }) |name| m.linkSystemLibrary(name, .{});
        const linux = target.result.os.tag == .linux;
        const exe = b.addExecutable(.{ .name = tool[0], .root_module = m, .use_llvm = true, .use_lld = if (linux) true else null });
        b.step(tool[0], tool[1]).dependOn(&b.addInstallArtifact(exe, .{}).step);
    }

    // What stays on the stack, in every mode: each lays out its frames another way.
    const wipe_step = b.step("wipe-test", "Look for secrets that an operation leaves on the stack");
    for ([_]Optimize{ Optimize.Debug, Optimize.ReleaseSafe, Optimize.ReleaseFast, Optimize.ReleaseSmall }) |mode| {
        const m = b.createModule(.{ .root_source_file = b.path("src/wipe_tests.zig"), .target = target, .optimize = mode, .link_libc = true });
        const compiled = b.addTest(.{ .root_module = m, .filters = &.{"nothing secret stays"} });
        wipe_step.dependOn(&b.addRunArtifact(compiled).step);
    }

    // Test step
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_ffi_tests.step);
    test_step.dependOn(&run_ntt_tests.step);
    test_step.dependOn(&run_api_tests.step);
    test_step.dependOn(&run_hybrid_tests.step);
    test_step.dependOn(&run_nist_tests.step);
    test_step.dependOn(&run_dsa_tests.step);
    test_step.dependOn(&run_dsa_kat_tests.step);
    test_step.dependOn(&run_kem_kat_tests.step);
    test_step.dependOn(&run_secrets_tests.step);
    test_step.dependOn(&run_differential_tests.step);
    test_step.dependOn(&run_acvp_kat_tests.step);
    test_step.dependOn(&run_classical_tests.step);
    test_step.dependOn(&run_sums_tests.step);
    test_step.dependOn(wipe_step);

    // ========================================================================
    // Constant-time regression guard
    // ========================================================================
    // Compiles src/ct_probe.zig for a matrix of targets/modes and fails if any divide instruction
    // can run on secret data. See tools/ct_divide_check.py for the why and the method.
    const ct_check = b.addSystemCommand(&.{ "python3", "tools/ct_divide_check.py", "--zig", b.graph.zig_exe });
    const ct_check_step = b.step("ct-check", "Fail if the compiler emitted a divide on secret data (KyberSlash guard)");
    ct_check_step.dependOn(&ct_check.step);

    const ct_taint = b.addSystemCommand(&.{ "python3", "tools/ct_taint.py", b.graph.zig_exe });
    b.step("ct-taint", "Fail if a branch or an address depends on a secret (Linux, valgrind)").dependOn(&ct_taint.step);

    // ========================================================================
    // Benchmarks
    // ========================================================================

    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench.zig"),
        .target = target,
        .optimize = Optimize.ReleaseFast,
        .link_libc = true,
    });

    const bench = b.addExecutable(.{
        .name = "bench",
        .root_module = bench_mod,
    });
    b.installArtifact(bench);

    const run_bench = b.addRunArtifact(bench);
    const bench_step = b.step("bench", "Run benchmarks");
    bench_step.dependOn(&run_bench.step);

    // ========================================================================
    // WASM Build (for Cloudflare Workers / browser)
    // ========================================================================

    const wasm_step = b.step("wasm", "Build WASM module for Cloudflare Workers");

    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });

    const wasm_mod = b.createModule(.{
        .root_source_file = b.path("src/quantum_vault_ffi.zig"),
        .target = wasm_target,
        .optimize = Optimize.ReleaseSmall,
    });

    const wasm_exe = b.addExecutable(.{
        .name = "quantum_vault",
        .root_module = wasm_mod,
    });
    // No entry point — this is a library of exported functions
    wasm_exe.entry = .disabled;
    // Export all FFI symbols to WASM
    wasm_exe.rdynamic = true;

    const wasm_install = b.addInstallArtifact(wasm_exe, .{});
    wasm_step.dependOn(&wasm_install.step);

    // ========================================================================
    // Package for Distribution
    // ========================================================================

    const package_step = b.step("package", "Create distribution package");
    package_step.dependOn(cross_step);
    package_step.dependOn(gen_header_step);
}
