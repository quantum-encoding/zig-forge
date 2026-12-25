const std = @import("std");
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mutation = b.option([]const u8, "mutation", "Build with one deliberate fault (MUTATIONS.md)") orelse "none";
    const soak = b.option(bool, "soak", "zig build test runs the long fuzz soak (400 seeds x 50k ops)") orelse false;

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

    // C ABI: libzig_db.a + include/zig_db.h (the default install).
    const capi_mod = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = if (is_linux) false else null,
    });
    capi_mod.addImport("zig_db", mod);
    const lib = b.addLibrary(.{ .linkage = .static, .name = "zig_db", .root_module = capi_mod });
    b.installArtifact(lib);
    b.getInstallStep().dependOn(&b.addInstallFile(b.path("include/zig_db.h"), "include/zig_db.h").step);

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

    // Benchmark: always ReleaseFast, on a real file in $TMPDIR.
    const bench_lib = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = Optimize.ReleaseFast,
        .link_libc = if (is_linux) false else null,
    });
    bench_lib.addImport("zig_db_options", options_mod);
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench.zig"),
        .target = target,
        .optimize = Optimize.ReleaseFast,
        .link_libc = if (is_linux) false else null,
    });
    bench_mod.addImport("zig_db", bench_lib);
    const bench_exe = b.addExecutable(.{ .name = "zig-db-bench", .root_module = bench_mod, .use_llvm = true });
    b.step("bench", "Run the benchmark (real file in $TMPDIR, deleted after)").dependOn(&b.addRunArtifact(bench_exe).step);
    const ann_mod = b.createModule(.{
        .root_source_file = b.path("src/ann_bench.zig"),
        .target = target,
        .optimize = Optimize.ReleaseFast,
        .link_libc = if (is_linux) false else null,
    });
    ann_mod.addImport("zig_db", bench_lib);
    const ann_exe = b.addExecutable(.{ .name = "zig-db-ann-bench", .root_module = ann_mod, .use_llvm = true });
    const ann_run = b.addRunArtifact(ann_exe);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) ann_run.addPassthruArgs() else if (b.args) |x| ann_run.addArgs(x);
    b.step("ann-bench", "Measure approximate vector search against the exact scan (args: vectors dimensions)").dependOn(&ann_run.step);

    // Self-test for Linux and Zigix: static, no libc, no arguments (`zig build selftest`
    // builds x86_64 and aarch64; `-Dtarget=native` runs it here).
    const selftest_step = b.step("selftest", "Build zig-db-selftest for x86_64-linux-none and aarch64-linux-none");
    for ([_][]const u8{ "x86_64-linux-none", "aarch64-linux-none" }) |triple| {
        const t = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = triple }) catch @panic("bad self-test triple"));
        const exe = selftestExe(b, t, options_mod);
        selftest_step.dependOn(&b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = .{ .custom = b.fmt("selftest/{s}", .{triple}) } } }).step);
    }
    const selftest_host = selftestExe(b, target, options_mod);
    b.step("selftest-run", "Build and run zig-db-selftest for the -Dtarget (default: this machine)").dependOn(&b.addRunArtifact(selftest_host).step);

    // Real processes and real kills (`zig build proc -- <seconds> <seed>`).
    const proc_exe = procExe(b, target, options_mod);
    const proc_run = b.addRunArtifact(proc_exe);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) proc_run.addPassthruArgs() else if (b.args) |x| proc_run.addArgs(x);
    b.step("proc", "Run the multi-process test (args: seconds seed)").dependOn(&proc_run.step);

    // Altered files with good checksums, and the replay side of tools/sqlite_diff.py.
    const audit_mod = b.createModule(.{
        .root_source_file = b.path("src/audit_main.zig"),
        .target = target,
        .optimize = if (optimize == Optimize.Debug) Optimize.ReleaseSafe else optimize,
        .link_libc = if (is_linux) false else null,
    });
    audit_mod.addImport("zig_db_options", options_mod);
    const audit_exe = b.addExecutable(.{ .name = "zig-db-audit", .root_module = audit_mod, .use_llvm = true });
    b.step("audit", "Install zig-db-audit (hostile files; tools/sqlite_diff.py)").dependOn(&b.addInstallArtifact(audit_exe, .{}).step);

    // The test programs as static Linux binaries, to run in a VM or container.
    const linux_step = b.step("linux-tests", "Build zig-db-fuzz and zig-db-proc for x86_64- and aarch64-linux-none");
    for ([_][]const u8{ "x86_64-linux-none", "aarch64-linux-none" }) |triple| {
        const t = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = triple }) catch @panic("bad triple"));
        const fm = b.createModule(.{ .root_source_file = b.path("src/fuzz_main.zig"), .target = t, .optimize = Optimize.ReleaseSafe, .link_libc = false });
        fm.addImport("zig_db_options", options_mod);
        const fe = b.addExecutable(.{ .name = "zig-db-fuzz", .root_module = fm, .use_llvm = true });
        for ([_]*std.Build.Step.Compile{ fe, procExe(b, t, options_mod) }) |exe|
            linux_step.dependOn(&b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = .{ .custom = b.fmt("linux/{s}", .{triple}) } } }).step);
    }

    // Mutation tests (MUTATIONS.md): each deliberate fault must turn its test red. One
    // binary of each kind takes the fault as an argument.
    const mutants_step = b.step("mutants", "Run the fuzzers and the process test with each deliberate fault; every one must fail");
    const mo = b.addOptions();
    mo.addOption([]const u8, "mutation", "selectable");
    const mutant_options = mo.createModule();
    const mutant_mod = b.createModule(.{
        .root_source_file = b.path("src/fuzz_main.zig"),
        .target = target,
        .optimize = Optimize.ReleaseSafe,
        .link_libc = if (is_linux) false else null,
    });
    mutant_mod.addImport("zig_db_options", mutant_options);
    const mutant_exe = b.addExecutable(.{ .name = "zig-db-mutants", .root_module = mutant_mod, .use_llvm = true });
    const engine_faults = [_][]const u8{ "skip_fsync", "meta_after_fsync", "skip_checksum", "reuse_reader_pages", "same_meta_slot", "no_txn_burn", "trim_pending_pages", "truncate_short" };
    for (engine_faults) |m| {
        const run = b.addRunArtifact(mutant_exe);
        run.addArgs(&.{ "--mutation", m, "--seed", "1", "--seeds", "200", "--ops", "20000" });
        run.expectExitCode(1);
        mutants_step.dependOn(&run.step);
    }
    // Faults in the multi-process protocol, against simulated processes.
    const multi_faults = [_][]const u8{ "reuse_reader_pages", "ignore_foreign_pins", "no_pin_recheck", "no_inflight_mark", "publish_before_sync", "no_writer_lock", "no_handoff_reload", "ignore_free_tags", "no_takeover_burn", "trim_pending_pages", "truncate_after_unlock", "truncate_short" };
    for (multi_faults) |m| {
        const run = b.addRunArtifact(mutant_exe);
        run.addArgs(&.{ "--mutation", m, "--multi", "1", "--seed", "1", "--seeds", "400", "--ops", "3000" });
        run.expectExitCode(1);
        mutants_step.dependOn(&run.step);
    }
    // Faults only real files, links and forks can show (0 s: without the random stress).
    const mutant_proc = procExe(b, target, mutant_options);
    for ([_][]const u8{ "ignore_foreign_pins", "trust_stale_lock_file", "skip_fork_check" }) |m| {
        const run = b.addRunArtifact(mutant_proc);
        run.addArgs(&.{ "0", "1", b.graph.environ_map.get("TMPDIR") orelse "/tmp", m });
        run.expectExitCode(1);
        mutants_step.dependOn(&run.step);
    }

    // Faults in making an adopted commit durable, in the approximate index and in telling a creation cut short from a foreign
    // file, against their unit tests.
    for ([_][2][]const u8{
        .{ "trust_cached_commit", "crash sweep: every sync" },
        .{ "burn_before_sync", "killed before its sync" },
        .{ "ann_no_backlinks", "ann: re" },
        .{ "ann_keep_links", "ann: re" },
        .{ "create_over_any_small", "creation:" },
        .{ "create_over_empty_only", "creation:" },
        .{ "create_over_torn_garbage", "creation:" },
        .{ "create_over_long", "creation:" },
    }) |pair| {
        const m = pair[0];
        const fo = b.addOptions();
        fo.addOption([]const u8, "mutation", m);
        const fm = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = Optimize.ReleaseSafe,
            .link_libc = if (is_linux) false else null,
        });
        fm.addImport("zig_db_options", fo.createModule());
        const exe = b.addTest(.{ .name = b.fmt("zig-db-{s}", .{m}), .root_module = fm, .use_llvm = true, .filters = b.dupeStrings(&.{pair[1]}) });
        // Run as a plain program: a failing test is then an exit code.
        const run = std.Build.Step.Run.create(b, b.fmt("run {s}", .{m}));
        run.addArtifactArg(exe);
        run.expectExitCode(1);
        mutants_step.dependOn(&run.step);
    }

    const test_step = b.step("test", "Run unit, anchor and crash-recovery fuzz tests");
    const tests = b.addTest(.{ .root_module = mod, .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // Deterministic crash-recovery fuzzing: 16 seeds x 20k operations by default
    // (ReleaseSafe, about 15 s here); -Dsoak=true for 400 x 50k.
    const fuzz_test = b.addRunArtifact(fuzz_exe);
    fuzz_test.addArgs(if (soak) &.{ "--seed", "1000", "--seeds", "400", "--ops", "50000" } else &.{ "--seed", "1000", "--seeds", "16", "--ops", "20000" });
    fuzz_test.expectExitCode(0);
    test_step.dependOn(&fuzz_test.step);

    const multi_test = b.addRunArtifact(fuzz_exe);
    multi_test.addArgs(if (soak) &.{ "--multi", "1", "--seed", "1000", "--seeds", "2000", "--ops", "5000" } else &.{ "--multi", "1", "--seed", "1000", "--seeds", "60", "--ops", "3000" });
    multi_test.expectExitCode(0);
    test_step.dependOn(&multi_test.step);

    const hostile_test = b.addRunArtifact(audit_exe);
    hostile_test.addArgs(if (soak) &.{ "hostile", "1000", "2000" } else &.{ "hostile", "1000", "20" });
    hostile_test.expectExitCode(0);
    test_step.dependOn(&hostile_test.step);

    // Host only: these run.
    if (target.query.isNative()) {
        const proc_test = b.addRunArtifact(proc_exe);
        proc_test.addArg(if (soak) "120" else "4");
        proc_test.expectExitCode(0);
        test_step.dependOn(&proc_test.step);

        // The C ABI as a C program uses it.
        const smoke_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
        smoke_mod.addCSourceFile(.{ .file = b.path("tests/c_smoke.c") });
        smoke_mod.addIncludePath(b.path("include"));
        smoke_mod.linkLibrary(lib);
        const smoke = b.addExecutable(.{ .name = "zig-db-c-smoke", .root_module = smoke_mod });
        const smoke_run = b.addRunArtifact(smoke);
        smoke_run.expectStdOutEqual("c_smoke: ok (zig_db 0.2.0 (format 1))\n");
        test_step.dependOn(&smoke_run.step);
    }
}

fn procExe(b: *std.Build, t: std.Build.ResolvedTarget, options_mod: *std.Build.Module) *std.Build.Step.Compile {
    const m = b.createModule(.{
        .root_source_file = b.path("src/proc_test.zig"),
        .target = t,
        .optimize = Optimize.ReleaseSafe,
        .link_libc = if (t.result.os.tag == .linux) false else true,
    });
    m.addImport("zig_db_options", options_mod);
    return b.addExecutable(.{ .name = "zig-db-proc", .root_module = m, .use_llvm = true });
}

fn selftestExe(b: *std.Build, t: std.Build.ResolvedTarget, options_mod: *std.Build.Module) *std.Build.Step.Compile {
    const linux = t.result.os.tag == .linux;
    const m = b.createModule(.{
        .root_source_file = b.path("src/selftest.zig"),
        .target = t,
        .optimize = Optimize.ReleaseSafe,
        .link_libc = if (linux) false else null,
        .single_threaded = true,
        .strip = true,
    });
    m.addImport("zig_db_options", options_mod);
    const exe = b.addExecutable(.{
        .name = "zig-db-selftest",
        .root_module = m,
        .use_llvm = true,
        .use_lld = if (linux) true else null,
        .linkage = if (linux) .static else null,
    });
    // No RELRO: LLD would emit an empty .got as a PT_LOAD with no file bytes, which
    // minimal ELF loaders (Rosetta's, possibly Zigix's) reject.
    exe.link_z_relro = false;
    // No stack-size note: the process keeps the kernel's default stack and Zig's startup
    // makes no getrlimit/setrlimit call.
    exe.stack_size = 0;
    return exe;
}
