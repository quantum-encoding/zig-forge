const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Compile and run only the tests whose name contains this, without the attack suite");
    const filters: []const []const u8 = if (test_filter) |f| b.allocator.dupe([]const u8, &.{f}) catch @panic("OOM") else &.{};
    const test_root = b.option([]const u8, "test-root", "With -Dtest-filter: the only test root to build, such as src/retry_test.zig");

    // Checked gzip/zlib decoding; every module rooted in src/ needs it.
    const inflate_root = b.path("../zig_inflate/src/lib.zig");

    // Core HTTP Sentinel library module
    const http_sentinel_module = b.addModule("http-sentinel", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    http_sentinel_module.addAnonymousImport("zig_inflate", .{ .root_source_file = inflate_root });

    // `unit` is every test root and the attack suite; `test` adds the no-C
    // gate, which cross-compiles the release Zigix and recon ELFs.
    // The library's own tests are reached from lib.zig;
    // the others drive the clients over loopback or hold external vectors.
    const unit_step = b.step("unit", "Run every test root without the no-C gate");
    for ([_][]const u8{
        "src/lib.zig",
        "src/engine/manifest.zig",
        "src/security_test.zig",
        "src/head_status_test.zig",
        "src/tier1_anchors.zig",
        "src/wire_test.zig",
        "src/connection_test.zig",
        "src/stream_test.zig",
        "src/retry_test.zig",
        "src/engine_test.zig",
        "src/batch_test.zig",
        "src/ai_wire_test.zig",
    }) |root| {
        if (test_root) |only| if (!std.mem.eql(u8, root, only)) continue;
        const tests = b.addTest(.{ .filters = filters, .root_module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = optimize,
            .link_libc = false,
        }) });
        tests.root_module.addAnonymousImport("zig_inflate", .{ .root_source_file = inflate_root });
        unit_step.dependOn(&b.addRunArtifact(tests).step);
    }
    const test_step = b.step("test", "Run every test root, the attack suite and the no-C gate");
    test_step.dependOn(unit_step);

    // Helper function to create executable with http-sentinel import
    const addExample = struct {
        fn call(
            builder: *std.Build,
            name: []const u8,
            src: []const u8,
            tgt: std.Build.ResolvedTarget,
            opt: std.builtin.OptimizeMode,
            module: *std.Build.Module,
        ) *std.Build.Step.Compile {
            const exe_module = builder.createModule(.{
                .root_source_file = builder.path(src),
                .target = tgt,
                .optimize = opt,
                .link_libc = false,
            });
            exe_module.addImport("http-sentinel", module);
            // Two of them are rooted in src/ and compile the library's files directly.
            exe_module.addAnonymousImport("zig_inflate", .{ .root_source_file = builder.path("../zig_inflate/src/lib.zig") });

            const exe = builder.addExecutable(.{
                .name = name,
                .root_module = exe_module,
            });
            builder.installArtifact(exe);
            return exe;
        }
    }.call;

    // CLI Tool
    const cli = addExample(b, "zig-ai", "src/main.zig", target, optimize, http_sentinel_module);

    // Install CLI to system (built-in 'install' step will handle this automatically)
    b.installArtifact(cli);

    // Run CLI
    const run_cli = b.addRunArtifact(cli);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_cli.addPassthruArgs() else if (b.args) |args| run_cli.addArgs(args);
    const cli_step = b.step("cli", "Run AI Providers CLI");
    cli_step.dependOn(&run_cli.step);

    // Security attack test suite
    const attack = addExample(b, "attack-tests", "tests/attack.zig", target, optimize, http_sentinel_module);
    b.installArtifact(attack);

    const run_attack = b.addRunArtifact(attack);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_attack.addPassthruArgs() else if (b.args) |args| run_attack.addArgs(args);
    const attack_step = b.step("attack", "Run security attack test suite");
    attack_step.dependOn(&run_attack.step);

    // Wire the security attack suite into `zig build test` so the SSRF/CRLF/
    // redirect-limit/path-traversal regressions run in CI, not just as a
    // standalone `zig build attack` binary that nobody invokes.
    if (test_filter == null) unit_step.dependOn(&run_attack.step);

    // Benchmark suite
    const bench = addExample(b, "http-bench", "tests/bench.zig", target, optimize, http_sentinel_module);
    b.installArtifact(bench);

    const run_bench = b.addRunArtifact(bench);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_bench.addPassthruArgs() else if (b.args) |args| run_bench.addArgs(args);
    const bench_step = b.step("bench", "Run HTTP benchmark suite");
    bench_step.dependOn(&run_bench.step);

    // Quantum Curl - Universal HTTP Engine
    const quantum_curl = addExample(b, "quantum-curl", "src/quantum_curl.zig", target, optimize, http_sentinel_module);
    b.installArtifact(quantum_curl);

    const run_quantum = b.addRunArtifact(quantum_curl);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_quantum.addPassthruArgs() else if (b.args) |args| run_quantum.addArgs(args);
    const quantum_step = b.step("quantum", "Run Quantum Curl HTTP Engine");
    quantum_step.dependOn(&run_quantum.step);

    // ------------------------------------------------------------------
    // Recon target — Zigix-style build to map the std.os.linux blast radius.
    //
    //   os_tag = .linux, abi = .none, link_libc = false
    //
    // Cross-compile only — the binary is not meant to run on the host.
    // We just want the compiler/linker to surface every std.os.linux.*
    // symbol that std.http.Client + std.crypto.tls + std.Io.Threaded pull
    // in, so we know what the freestanding Zigix Io vtable must cover.
    // ------------------------------------------------------------------
    const recon_arch = b.option(
        std.Target.Cpu.Arch,
        "recon-arch",
        "Recon target architecture (x86_64 or aarch64)",
    ) orelse .aarch64;

    const recon_target = b.resolveTargetQuery(.{
        .cpu_arch = recon_arch,
        .os_tag = .linux,
        .abi = .none,
    });

    const recon_optimize = b.option(
        std.builtin.OptimizeMode,
        "recon-optimize",
        "Recon optimize mode (default ReleaseSmall for max dead-code-elim)",
    ) orelse Optimize.ReleaseSmall;

    const recon_module = b.addModule("http-sentinel-recon", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = recon_target,
        .optimize = recon_optimize,
        .link_libc = false,
    });

    recon_module.addAnonymousImport("zig_inflate", .{ .root_source_file = inflate_root });

    const recon_exe_module = b.createModule(.{
        .root_source_file = b.path("tests/recon.zig"),
        .target = recon_target,
        .optimize = recon_optimize,
        .link_libc = false,
    });
    recon_exe_module.addImport("http-sentinel", recon_module);

    const recon_exe = b.addExecutable(.{
        .name = "http-sentinel-recon",
        .root_module = recon_exe_module,
    });
    b.installArtifact(recon_exe);

    const recon_step = b.step("recon", "Build recon target (.linux/.none, no libc) — maps std.os.linux surface");
    recon_step.dependOn(&recon_exe.step);

    // ------------------------------------------------------------------
    // Zigix target — a runnable userspace ELF for the Zigix OS.
    //
    //   os_tag = .linux, abi = .none, link_libc = false
    //
    // Zigix speaks the Linux syscall ABI (the `syscall` instruction that
    // std.os.linux emits), so a stock std.http.Client runs on it with no
    // custom std.Io vtable. This target builds `src/zigix_demo.zig` — the
    // minimal single-GET bring-up program — as an installable binary to
    // copy onto a Zigix ext image. See ZIGIX_INTEGRATION.md for the kernel
    // gaps (RTC, CSPRNG, poll readiness) that gate HTTPS.
    // ------------------------------------------------------------------
    const zigix_arch = b.option(
        std.Target.Cpu.Arch,
        "zigix-arch",
        "Zigix target architecture (x86_64 or aarch64)",
    ) orelse .x86_64;

    const zigix_optimize = b.option(
        std.builtin.OptimizeMode,
        "zigix-optimize",
        "Zigix optimize mode (default ReleaseSafe)",
    ) orelse Optimize.ReleaseSafe;

    const zigix_url = b.option(
        []const u8,
        "zigix-url",
        "URL the Zigix demo fetches (default plaintext http:// — milestone 1)",
    ) orelse "http://example.com/";

    // 0 validates certificates against the kernel's real-time clock (Zigix
    // has a real RTC on both architectures). A non-zero value pins the
    // validation time instead.
    const zigix_cert_epoch_ns = b.option(
        i64,
        "zigix-cert-epoch-ns",
        "Pin TLS cert-validation time, ns since Unix epoch (https:// only; 0 = real clock)",
    ) orelse 0;

    // Trust anchors compiled into the demo, so HTTPS needs no CA files on the
    // Zigix image and the system trust store is never read.
    const zigix_ca_pem = b.option(
        std.Build.LazyPath,
        "zigix-ca-pem",
        "PEM bundle of trust anchors embedded in the Zigix demo (default: ISRG Root X1)",
    ) orelse b.path("src/testdata/isrg-root-x1.pem");

    const zigix_opts = b.addOptions();
    zigix_opts.addOption([]const u8, "zigix_url", zigix_url);
    zigix_opts.addOption(i96, "zigix_cert_epoch_ns", zigix_cert_epoch_ns);

    const zigix_ca_files = b.addWriteFiles();
    _ = zigix_ca_files.addCopyFile(zigix_ca_pem, "ca.pem");
    const zigix_ca_module = zigix_ca_files.add("zigix_ca.zig", "pub const pem = @embedFile(\"ca.pem\");\n");

    const zigix_target = b.resolveTargetQuery(.{
        .cpu_arch = zigix_arch,
        .os_tag = .linux,
        .abi = .none,
    });

    const zigix_lib_module = b.addModule("http-sentinel-zigix", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = zigix_target,
        .optimize = zigix_optimize,
        .link_libc = false,
    });

    zigix_lib_module.addAnonymousImport("zig_inflate", .{ .root_source_file = inflate_root });

    const zigix_exe_module = b.createModule(.{
        .root_source_file = b.path("src/zigix_demo.zig"),
        .target = zigix_target,
        .optimize = zigix_optimize,
        .link_libc = false,
    });
    zigix_exe_module.addImport("http-sentinel", zigix_lib_module);
    zigix_exe_module.addOptions("build_options", zigix_opts);
    zigix_exe_module.addAnonymousImport("zigix_ca", .{ .root_source_file = zigix_ca_module });

    const zigix_exe = b.addExecutable(.{
        .name = "zigix-sentinel-demo",
        .root_module = zigix_exe_module,
    });
    const zigix_step = b.step("zigix", "Build the Zigix userspace HTTP demo (.linux/.none, no libc)");
    zigix_step.dependOn(&b.addInstallArtifact(zigix_exe, .{}).step);

    // ------------------------------------------------------------------
    // No-C gate (tools/no_c_gate.zig): every .zig/.zon file free of C
    // bindings, libc and C sources, and the Linux-ABI artifacts static with
    // no PT_INTERP and no DT_NEEDED. Part of `zig build test`.
    // ------------------------------------------------------------------
    const gate_exe = b.addExecutable(.{
        .name = "no-c-gate",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/no_c_gate.zig"),
            .target = b.graph.host,
            .optimize = Optimize.Debug,
        }),
    });
    const run_gate = b.addRunArtifact(gate_exe);
    run_gate.addDirectoryArg(b.path("."));
    run_gate.addArtifactArg(zigix_exe);
    run_gate.addArtifactArg(recon_exe);
    run_gate.expectExitCode(0);
    run_gate.addCheck(.{ .expect_stdout_match = "no-c-gate: ok (" });
    const gate_step = b.step("no-c", "Fail if any C, libc or dynamic linking reaches http_sentinel");
    gate_step.dependOn(&run_gate.step);
    test_step.dependOn(&run_gate.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = gate_exe.root_module })).step);
}
