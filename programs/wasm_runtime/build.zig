//! WASM Runtime Build Configuration
//! WebAssembly Interpreter
//!
//! Build: zig build
//! Run:   zig build run -- run module.wasm
//!        zig build run -- info module.wasm
//! Test:  zig build test

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // LLD: the self-hosted linker refuses the crt1.o of glibc 2.44 and later.
    const linux = target.result.os.tag == .linux;

    // =========================================================================
    // WASM RUNTIME LIBRARY MODULE
    // =========================================================================
    const wasm_module = b.addModule("wasm_runtime", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    wasm_module.link_libc = true;

    // =========================================================================
    // WASM CLI EXECUTABLE
    // =========================================================================
    const cli_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_module.addImport("wasm_runtime", wasm_module);

    const wasm_exe = b.addExecutable(.{
        .name = "wasm",
        .root_module = cli_module,
        .use_llvm = if (linux) true else null,
        .use_lld = if (linux) true else null,
    });
    b.installArtifact(wasm_exe);

    // Run command
    const run_cmd = b.addRunArtifact(wasm_exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_cmd.addPassthruArgs() else if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run the wasm CLI");
    run_step.dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run the unit tests and the specification's test suite");
    const tools = b.step("tools", "Build the spec suite's runner and the comparison with wasmtime");
    for ([_][]const u8{ "spec", "compare" }) |name| {
        const exe = b.addExecutable(.{
            .name = name,
            .use_llvm = if (linux) true else null,
            .use_lld = if (linux) true else null,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("tools/{s}.zig", .{name})),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "wasm_runtime", .module = wasm_module }},
            }),
        });
        tools.dependOn(&b.addInstallArtifact(exe, .{}).step);
        if (std.mem.eql(u8, name, "spec")) {
            const suite = b.addRunArtifact(exe);
            suite.addFileArg(b.path("test/spec-2.0.tar.gz"));
            suite.expectExitCode(0);
            test_step.dependOn(&suite.step);
        }
    }

    // =========================================================================
    // TESTS
    // =========================================================================
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const lib_tests = b.addTest(.{
        .root_module = test_module,
        .use_llvm = if (linux) true else null,
        .use_lld = if (linux) true else null,
    });

    const run_lib_tests = b.addRunArtifact(lib_tests);
    test_step.dependOn(&run_lib_tests.step);
}
