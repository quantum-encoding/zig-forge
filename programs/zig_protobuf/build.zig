const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const runtime = b.addModule("protobuf", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    const http2 = b.dependency("zig_http2", .{ .target = target, .optimize = optimize }).module("http2");
    const grpc = b.addModule("grpc", .{ .root_source_file = b.path("src/grpc/root.zig"), .target = target, .optimize = optimize });
    grpc.addImport("protobuf", runtime);
    grpc.addImport("http2", http2);
    b.installArtifact(compiler(b, target, optimize));
    // Runs during the build, whatever the target is.
    const zprotoc: std.Build.LazyPath = if (b.option([]const u8, "zprotoc", "A zprotoc that is already built, to run during the build")) |path|
        .{ .cwd_relative = path }
    else
        compiler(b, b.graph.host, std.builtin.OptimizeMode.ReleaseSafe).getEmittedBin();
    b.addNamedLazyPath("zprotoc", zprotoc);

    const test_step = b.step("test", "All tests that need nothing from outside; freestanding compile check");
    const test_exes = b.step("test-exes", "Build the tests without running them, for another machine");
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it") orelse &.{};

    const test_protos: Protos = .{
        .roots = &.{b.path("tests/protos")},
        .files = &.{ "two.proto", "three.proto", "edition.proto", "names.proto" },
    };
    const runtime_tests = b.createModule(.{ .root_source_file = b.path("tests/runtime_tests.zig"), .target = target, .optimize = optimize });
    runtime_tests.addImport("protobuf", runtime);
    runtime_tests.addImport("protos", generate(b, zprotoc, runtime, test_protos));
    const compiler_tests = compilerModule(b, "src/compiler_tests.zig", target, optimize);
    compiler_tests.addAnonymousImport("test-inputs", .{ .root_source_file = b.path("tests/inputs.zig") });
    const interop_protos = generate(b, zprotoc, runtime, .{ .roots = &.{b.path("examples/grpc/protos")}, .files = &.{"interop.proto"} });
    const service = b.createModule(.{ .root_source_file = b.path("examples/grpc/service.zig"), .target = target, .optimize = optimize });
    const grpc_tests = b.createModule(.{ .root_source_file = b.path("tests/grpc_tests.zig"), .target = target, .optimize = optimize });
    for ([_]*std.Build.Module{ service, grpc_tests }) |m| {
        m.addImport("protobuf", runtime);
        m.addImport("grpc", grpc);
        m.addImport("http2", http2);
        m.addImport("protos", interop_protos);
    }
    grpc_tests.addImport("interop-service", service);
    for ([_]struct { []const u8, *std.Build.Module }{
        .{ "test-runtime", runtime_tests },
        .{ "test-compiler", compiler_tests },
        .{ "test-grpc", grpc_tests },
        .{ "test-grpc-unit", grpc },
    }) |t| {
        const exe = b.addTest(.{ .name = t[0], .root_module = t[1], .filters = filters, .use_llvm = true });
        test_exes.dependOn(&b.addInstallArtifact(exe, .{}).step);
        const run = b.addRunArtifact(exe);
        b.step(t[0], "Only these tests").dependOn(&run.step);
        test_step.dependOn(&run.step);
    }

    // Not part of `test`: tools/fuzz.zig says what it does.
    const fuzz_mod = b.createModule(.{ .root_source_file = b.path("tools/fuzz.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const exercise = b.createModule(.{ .root_source_file = b.path("tests/exercise.zig") });
    const fuzz_protos = generate(b, zprotoc, runtime, test_protos);
    for ([_]*std.Build.Module{ fuzz_mod, exercise }) |m| {
        m.addImport("protobuf", runtime);
        m.addImport("protos", fuzz_protos);
    }
    fuzz_mod.addImport("exercise", exercise);
    fuzz_mod.addAnonymousImport("guard", .{ .root_source_file = b.path("tests/guard.zig") });
    const fuzz = b.addExecutable(.{ .name = "protobuf-fuzz", .root_module = fuzz_mod, .use_llvm = true });
    const grpc_attack = b.addExecutable(.{ .name = "grpc-attack", .use_llvm = true, .root_module = b.createModule(.{ .root_source_file = b.path("tools/attack_grpc.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    const grpc_fuzz = b.addExecutable(.{ .name = "grpc-fuzz", .use_llvm = true, .root_module = b.createModule(.{ .root_source_file = b.path("tools/fuzz_grpc.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    for ([_]std.Build.Module.Import{
        .{ .name = "grpc", .module = grpc },
        .{ .name = "http2", .module = http2 },
        .{ .name = "protos", .module = interop_protos },
        .{ .name = "interop-service", .module = service },
    }) |i| for ([_]*std.Build.Step.Compile{ grpc_fuzz, grpc_attack }) |exe| exe.root_module.addImport(i.name, i.module);
    grpc_fuzz.root_module.addAnonymousImport("guard", .{ .root_source_file = b.path("tests/guard.zig") });
    const fuzz_step = b.step("fuzz", "Build the fuzzers");
    for ([_]*std.Build.Step.Compile{ fuzz, grpc_fuzz, grpc_attack }) |exe| fuzz_step.dependOn(&b.addInstallArtifact(exe, .{}).step);

    const bare = b.step("freestanding", "Compile the runtime without an operating system");
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        const t = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const small = std.builtin.OptimizeMode.ReleaseSmall;
        const core = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = t, .optimize = small });
        const m = b.createModule(.{ .root_source_file = b.path("tests/freestanding.zig"), .target = t, .optimize = small });
        m.addImport("protobuf", core);
        m.addImport("protos", generate(b, zprotoc, core, test_protos));
        const h = b.dependency("zig_http2", .{ .target = t, .optimize = small }).module("http2");
        const g = b.createModule(.{ .root_source_file = b.path("src/grpc/root.zig"), .target = t, .optimize = small });
        g.addImport("protobuf", core);
        g.addImport("http2", h);
        m.addImport("grpc", g);
        m.addImport("http2", h);
        const o = b.addObject(.{ .name = b.fmt("protobuf-{s}", .{@tagName(arch)}), .root_module = m });
        // Installed, so that code is generated and not only checked.
        bare.dependOn(&b.addInstallFile(o.getEmittedBin(), b.fmt("freestanding/{s}.o", .{@tagName(arch)})).step);
    }
    test_step.dependOn(bare);

    // The generated code of protobuf's own test messages, from a checkout of protobuf.
    if (b.option([]const u8, "protobuf-source", "A protobuf source tree, for `zig build conformance`")) |source| {
        const protos = generate(b, zprotoc, runtime, .{
            .roots = &.{ .{ .cwd_relative = source }, .{ .cwd_relative = b.pathJoin(&.{ source, "src" }) } },
            .files = &.{
                "conformance/conformance.proto",
                "google/protobuf/test_messages_proto2.proto",
                "google/protobuf/test_messages_proto3.proto",
                "editions/golden/test_messages_proto2_editions.proto",
                "editions/golden/test_messages_proto3_editions.proto",
                "conformance/test_protos/test_messages_edition2023.proto",
            },
        });
        const m = b.createModule(.{ .root_source_file = b.path("tools/conformance.zig"), .target = target, .optimize = optimize });
        m.addImport("protobuf", runtime);
        m.addImport("conformance-protos", protos);
        const exe = b.addExecutable(.{ .name = "conformance-testee", .root_module = m, .use_llvm = true });
        b.step("conformance", "Build the testee for protobuf's conformance runner").dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
}

pub const Protos = struct {
    /// Directories that imports are relative to.
    roots: []const std.Build.LazyPath,
    /// Paths below them.
    files: []const []const u8,
};

/// Runs zprotoc during the build: `dep.namedLazyPath("zprotoc")`, with `dep.module("protobuf")`.
/// The module has a declaration for each file: `@import("protos").@"dir/file.proto".Message`.
pub fn generate(b: *std.Build, zprotoc: std.Build.LazyPath, protobuf: *std.Build.Module, protos: Protos) *std.Build.Module {
    const run = std.Build.Step.Run.create(b, "zprotoc");
    run.addFileArg(zprotoc);
    _ = run.addPrefixedDepFileOutputArg("--dependency_out=", "protos.d");
    for (protos.roots) |r| run.addPrefixedDirectoryArg("--proto_path=", r);
    const out = run.addPrefixedOutputDirectoryArg("--zig_out=", "protos");
    run.addArg("--zig_index=protos.zig");
    for (protos.files) |f| run.addArg(f);
    const m = b.createModule(.{ .root_source_file = out.path(b, "protos.zig"), .target = protobuf.resolved_target, .optimize = protobuf.optimize });
    m.addImport("protobuf", protobuf);
    return m;
}

fn compiler(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    return b.addExecutable(.{ .name = "zprotoc", .root_module = compilerModule(b, "src/zprotoc.zig", target, optimize), .use_llvm = true });
}

/// The compiler and the part of the runtime it uses are one module: they share the
/// descriptor types.
fn compilerModule(b: *std.Build, root: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const m = b.createModule(.{ .root_source_file = b.path(root), .target = target, .optimize = optimize });
    m.addAnonymousImport("protos", .{ .root_source_file = b.path("protos/protos.zig") });
    return m;
}
