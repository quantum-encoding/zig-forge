//! Terminal Multiplexer Build Configuration
//!
//! A modern tmux alternative with:
//! - PTY management (Linux /dev/ptmx + Darwin openpty; Windows ConPTY)
//! - VT100/ANSI terminal emulation
//! - An in-process C ABI (libzterm_plex) for embedding into host apps
//!   (e.g. a Swift/SwiftUI front-end) — see include/zterm_plex.h
//!
//! Usage:
//!   zig build              - Build the zterm executable + zig-out/lib/dev/libzterm_plex.a
//!   zig build lib          - The consumed archive zig-out/lib/libzterm_plex.a + header only
//!                            (release modes only; scripts/build-macos-lib.sh runs it,
//!                            then repacks and stamps)
//!   zig build test         - Run all unit tests (Zig lib + C ABI)
//!   zig build run          - Run the standalone terminal multiplexer
//!   zig build bench        - Run the C ABI throughput/latency benchmark

const std = @import("std");
// Zig 0.17 renamed the OptimizeMode tags (.fast/.small/.safe/.debug) and keeps
// the old names only as decls, so they are spelled through the type.
const Optimize = std.builtin.OptimizeMode;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Everything below that LINKS against the system libc is pinned to LLVM +
    // LLD on ELF targets. Zig 0.16's self-hosted ELF linker (the Debug default
    // on x86_64) rejects the R_X86_64_PC64 relocations in the `.sframe` section
    // glibc >= 2.44 / binutils >= 2.47 put in crt1.o, so Debug builds and
    // `zig build test` die at link time on current rolling distros. LLD cannot
    // link Mach-O, so Apple targets keep Zig's defaults (null = unchanged).
    // Windows links with Zig's COFF linker; LLD is only for ELF here.
    const is_windows = target.result.os.tag == .windows;
    const elf_link = !target.result.os.tag.isDarwin() and !is_windows;
    const use_llvm: ?bool = if (elf_link) true else null;
    const use_lld: ?bool = if (elf_link) true else null;

    // ==========================================================================
    // C ABI Static Library (libzterm_plex) — the embedding surface.
    // Root is src/capi.zig so the installed archive exports the zterm_* symbols.
    // ==========================================================================
    const lib = b.addLibrary(.{
        .name = "zterm_plex",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/capi.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .linkage = .static,
    });
    lib.root_module.link_libc = true;
    // Pull in compiler-rt so the archive is self-contained when a non-Zig
    // linker (Xcode's ld) consumes it.
    lib.bundle_compiler_rt = true;
    lib.installHeader(b.path("include/zterm_plex.h"), "zterm_plex.h");
    // The library's former name, kept for consumers that have not moved yet:
    // terminal_mux.h includes zterm_plex.h, and the `lib` step installs a copy
    // of the archive as libterminal_mux.a (stamped like the real one).
    lib.installHeader(b.path("include/terminal_mux.h"), "terminal_mux.h");
    const compat_archive = if (is_windows) "terminal_mux.lib" else "libterminal_mux.a";

    // zig-out/lib/libzterm_plex.a is the archive other repos link (libs.toml
    // row `zterm_plex`), stamped beside it by scripts/build-macos-lib.sh and
    // scripts/build-consumed-libs.sh. Only the `lib` step writes that path, and
    // only in a release mode; it installs the archive and its header alone, so
    // building the library does not also replace zig-out/bin/zterm, the CLI on
    // PATH. Every other build — `zig build`, `zig build run`, any -Doptimize —
    // installs its archive under zig-out/lib/dev/, so a local build never
    // replaces the stamped release archive.
    const lib_step = b.step("lib", "Build the consumed archive zig-out/lib/libzterm_plex.a and its header only (release modes only; use scripts/build-macos-lib.sh)");
    switch (optimize) {
        Optimize.ReleaseSmall, Optimize.ReleaseFast => {
            lib_step.dependOn(&b.addInstallArtifact(lib, .{}).step);
            lib_step.dependOn(&b.addInstallLibFile(lib.getEmittedBin(), compat_archive).step);
        },
        Optimize.Debug, Optimize.ReleaseSafe => lib_step.dependOn(&b.addFail(b.fmt(
            "zig build lib writes zig-out/lib/libzterm_plex.a, the archive consumers link; " ++
                "a {t} build keeps Zig's panic machinery and is never that archive. " ++
                "Run scripts/build-macos-lib.sh programs/zterm_plex from the repo root " ++
                "(ReleaseSmall, repacked, stamped), or plain `zig build` for zig-out/lib/dev/libzterm_plex.a",
            .{optimize},
        )).step),
    }
    b.getInstallStep().dependOn(&b.addInstallArtifact(lib, .{
        .dest_dir = .{ .override = .{ .custom = "lib/dev" } },
    }).step);

    // ==========================================================================
    // Benchmark (drives the C ABI like a host application would). Both
    // benchmarks are POSIX tools (they time /bin/sh children and reach the
    // server by socket path through libc), so a Windows build leaves them out.
    // ==========================================================================
    if (!is_windows) {
        const bench = b.addExecutable(.{
            .name = "zterm-bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/bench.zig"),
                .target = target,
                // A perf bench must ALWAYS be optimized — Debug (the default `optimize`) is bounds-checked +
                // unoptimized, ~6× slower, and misleads every comparison. Force ReleaseFast regardless of -Doptimize.
                .optimize = Optimize.ReleaseFast,
            }),
        });
        bench.root_module.link_libc = true;
        b.installArtifact(bench);

        const bench_cmd = b.addRunArtifact(bench);
        bench_cmd.step.dependOn(b.getInstallStep());
        const bench_step = b.step("bench", "Run the C ABI throughput benchmark (a recorded run: scripts/bench-run.py)");
        bench_step.dependOn(&bench_cmd.step);

        // The view-protocol benchmark: a client of a running `zterm server`,
        // timing what a front end sees. scripts/bench-run.py starts the server.
        const viewbench = b.addExecutable(.{
            .name = "zterm-viewbench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/viewbench.zig"),
                .target = target,
                .optimize = Optimize.ReleaseFast,
            }),
        });
        viewbench.root_module.link_libc = true;
        b.installArtifact(viewbench);
    }

    // ==========================================================================
    // zterm — THE executable: bare it is the visible multiplexer; `server`,
    // `attach` and `cli` are the headless pool and its `wezterm cli`-style
    // control. (It was once two binaries, one named `tmux`, which shadowed
    // the real tmux on PATH.)
    // ==========================================================================
    const zterm = b.addExecutable(.{
        .name = "zterm",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zterm.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_lld,
    });
    zterm.root_module.link_libc = true;
    // macOS asks about the microphone for the program that started a pane's
    // process, which is this one. It reads the reason it shows from the plist
    // in the executable, and refuses unasked unless the signature carries
    // macos/zterm.entitlements (baton's scripts/package-macos.sh signs with it).
    if (target.result.os.tag == .macos) zterm.root_module.addAnonymousImport("info_plist", .{
        .root_source_file = b.path("macos/Info.plist"),
    });
    b.installArtifact(zterm);

    const zterm_run = b.addRunArtifact(zterm);
    zterm_run.step.dependOn(b.getInstallStep());
    // Zig 0.17 removed `b.args` in favour of `addPassthruArgs`, which 0.16 does
    // not have; the comptime branch keeps both compiling.
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) zterm_run.addPassthruArgs() else if (b.args) |a| zterm_run.addArgs(a);
    const zterm_step = b.step("zterm", "Run zterm (e.g. `zig build zterm -- cli list`)");
    zterm_step.dependOn(&zterm_run.step);
    // `zig build run` is the multiplexer — the same binary, run bare.
    const run_step = b.step("run", "Run the multiplexer (zterm)");
    run_step.dependOn(&zterm_run.step);

    // ==========================================================================
    // End-to-end QA — tests/mux_qa.py drives the installed standalone binary
    // through a real PTY (host-scroll invariant, background-pane drain,
    // control socket, persistent detach). Wired here so it stops being a
    // "runs when someone remembers" harness.
    // ==========================================================================
    const qa_cmd = b.addSystemCommand(&.{ "python3", "tests/mux_qa.py" });
    qa_cmd.step.dependOn(b.getInstallStep());
    // zterm's headless server as a baton runner: control protocol + runner
    // contract against real PTYs and a stand-in agent.
    const zterm_qa_cmd = b.addSystemCommand(&.{ "python3", "tests/zterm_runner_qa.py" });
    zterm_qa_cmd.step.dependOn(b.getInstallStep());
    const qa_step = b.step("qa", "Run the end-to-end PTY QA harnesses (needs python3)");
    qa_step.dependOn(&qa_cmd.step);
    qa_step.dependOn(&zterm_qa_cmd.step);
    // The view protocol (docs/VIEW-PROTOCOL.md) and `zterm attach`, its
    // first client: frames, input, resize, history, exit, state-sync.
    const bench_compare_cmd = b.addSystemCommand(&.{ "python3", "tests/bench_compare_test.py" });
    qa_step.dependOn(&bench_compare_cmd.step);

    const view_qa_cmd = b.addSystemCommand(&.{ "python3", "tests/zterm_view_qa.py" });
    view_qa_cmd.step.dependOn(b.getInstallStep());
    qa_step.dependOn(&view_qa_cmd.step);
    // The server when it runs out of descriptors, and that it raises its limit.
    const fd_qa_cmd = b.addSystemCommand(&.{ "python3", "tests/zterm_fd_qa.py" });
    fd_qa_cmd.step.dependOn(b.getInstallStep());
    qa_step.dependOn(&fd_qa_cmd.step);

    // ==========================================================================
    // Tests
    // ==========================================================================
    const lib_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/lib.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_lld,
    });
    lib_tests.root_module.link_libc = true;
    // The graphics recorded-stream anchor @embedFile's this committed fixture;
    // it lives under tests/ (outside the src/ package root), so expose it as a
    // named embed import rather than a relative @embedFile path.
    lib_tests.root_module.addAnonymousImport("graphics_fixture", .{
        .root_source_file = b.path("tests/fixtures/graphics_kitty_rgba.bin"),
    });
    // Real pty-captured claude composer session (typing into the input box) —
    // the stale-cell/mangled-echo replay anchor embeds it the same way.
    lib_tests.root_module.addAnonymousImport("composer_fixture", .{
        .root_source_file = b.path("tests/fixtures/claude_composer_typed.bin"),
    });
    lib_tests.root_module.addAnonymousImport("composer_resize_fixture", .{
        .root_source_file = b.path("tests/fixtures/claude_composer_resize.bin"),
    });
    lib_tests.root_module.addAnonymousImport("composer_submit_fixture", .{
        .root_source_file = b.path("tests/fixtures/claude_composer_submit.bin"),
    });
    const run_lib_tests = b.addRunArtifact(lib_tests);

    const capi_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/capi.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_lld,
    });
    capi_tests.root_module.link_libc = true;
    const run_capi_tests = b.addRunArtifact(capi_tests);

    // zterm's protocol logic (runner-socket resolution, paste scrubbing,
    // settle/evidence, designations) plus ctl.zig's socket-path guard.
    const zterm_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zterm.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_lld,
    });
    zterm_tests.root_module.link_libc = true;
    if (target.result.os.tag == .macos) zterm_tests.root_module.addAnonymousImport("info_plist", .{
        .root_source_file = b.path("macos/Info.plist"),
    });
    const run_zterm_tests = b.addRunArtifact(zterm_tests);

    // The benchmarks' own logic: statistics, fixed inputs, byte accounting.
    const bench_test_step = b.step("test-bench", "Unit-test the benchmark helpers");
    if (!is_windows) {
        for ([_][]const u8{ "src/benchstat.zig", "src/bench.zig", "src/viewbench.zig" }) |root| {
            const t = b.addTest(.{
                .root_module = b.createModule(.{
                    .root_source_file = b.path(root),
                    .target = target,
                    .optimize = optimize,
                }),
                .use_llvm = use_llvm,
                .use_lld = use_lld,
            });
            t.root_module.link_libc = true;
            bench_test_step.dependOn(&b.addRunArtifact(t).step);
        }
    }

    // The unit-test executables, installed instead of run: for a target this
    // host cannot execute (`-Dtarget=x86_64-windows` from a Mac), copied to a
    // machine that can.
    const test_bins_step = b.step("test-bins", "Install the unit-test executables to bin/ without running them");
    for ([_]*std.Build.Step.Compile{ lib_tests, capi_tests, zterm_tests }, [_][]const u8{ "test-lib", "test-capi", "test-zterm" }) |t, name| {
        test_bins_step.dependOn(&b.addInstallArtifact(t, .{ .dest_sub_path = b.fmt("{s}{s}", .{ name, target.result.exeFileExt() }) }).step);
    }

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(bench_test_step);
    test_step.dependOn(&run_lib_tests.step);
    test_step.dependOn(&run_capi_tests.step);
    test_step.dependOn(&run_zterm_tests.step);
}
