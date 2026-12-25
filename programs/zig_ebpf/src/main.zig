//! zbpf: assemble, print, check and run eBPF programs.

const std = @import("std");
const ebpf = @import("zig_ebpf");
const Writer = std.Io.Writer;

const help =
    \\zbpf: assemble, print, check and run eBPF programs
    \\
    \\  zbpf asm FILE [-o OUT]      assemble; without -o, print the bytes in hexadecimal
    \\  zbpf dis FILE [--llvm]      print as text; --llvm: exactly as llvm-objdump does
    \\  zbpf check FILE [--xdp|--skb]
    \\                              look for what the kernel would refuse; it finds much less
    \\                              than the kernel does. The option says what r1 points to
    \\  zbpf run FILE [--memory FILE | --xdp PACKET] [--steps N]
    \\                              run in user space and print r0, with r1 and r2 the address
    \\                              and size of the memory, or r1 a struct xdp_md
    \\
    \\FILE is assembler text or a raw program; - is the standard input.
    \\Exit status: 0 done, 1 the program is wrong, 2 usage or system error.
    \\
;

const Exit = enum(u8) { ok = 0, no = 1, trouble = 2 };

/// A million instructions of text.
const max_file = 256 << 20;

const Code = struct {
    insns: []const ebpf.Insn,
    /// Source lines, when it came from text.
    lines: ?[]const u32 = null,
};

const Cli = struct {
    init: std.process.Init,
    arena: std.mem.Allocator,
    out: *Writer,
    err: *Writer,

    fn trouble(c: Cli, comptime fmt: []const u8, args: anytype) error{ Trouble, WriteFailed } {
        try c.err.print("zbpf: " ++ fmt ++ "\n", args);
        return error.Trouble;
    }

    fn read(c: Cli, path: []const u8) ![]u8 {
        if (std.mem.eql(u8, path, "-")) {
            var buf: [4096]u8 = undefined;
            var r = std.Io.File.stdin().reader(c.init.io, &buf);
            return r.interface.allocRemaining(c.arena, .limited(max_file)) catch |e| return c.trouble("standard input: {t}", .{e});
        }
        return std.Io.Dir.cwd().readFileAlloc(c.init.io, path, c.arena, .limited(max_file)) catch |e| return c.trouble("{s}: {t}", .{ path, e });
    }

    fn code(c: Cli, path: []const u8) !Code {
        const bytes = try c.read(path);
        // Text has no zero bytes, and nearly every instruction has some.
        if (std.mem.indexOfScalar(u8, bytes, 0) != null) {
            const insns = ebpf.insn.fromBytes(bytes, try c.arena.alloc(ebpf.Insn, bytes.len / 8)) orelse {
                try c.err.print("{s}: {d} bytes are no whole number of instructions\n", .{ path, bytes.len });
                return error.Wrong;
            };
            return .{ .insns = insns };
        }
        var report: ebpf.Report = .{};
        const p = ebpf.assemble(c.arena, bytes, &report) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.Syntax => {
                try c.err.print("{s}:{d}:{d}: {s}\n", .{ path, report.line, report.column, report.problem.text() });
                return error.Wrong;
            },
        };
        return .{ .insns = p.insns, .lines = p.lines };
    }

    fn assemble(c: Cli, path: []const u8, to: ?[]const u8) !Exit {
        const p = try c.code(path);
        const bytes = try c.arena.alloc(u8, p.insns.len * 8);
        for (p.insns, 0..) |i, n| bytes[n * 8 ..][0..8].* = i.toBytes();
        if (to) |name| {
            std.Io.Dir.cwd().writeFile(c.init.io, .{ .sub_path = name, .data = bytes }) catch |e| return c.trouble("{s}: {t}", .{ name, e });
        } else for (0..p.insns.len) |n| try c.out.print("{x}\n", .{bytes[n * 8 ..][0..8]});
        return .ok;
    }

    fn print(c: Cli, path: []const u8, llvm: bool) !Exit {
        const p = try c.code(path);
        const o: ebpf.disasm.Options = if (llvm) .{ .helper_names = false, .pseudo = false } else .{};
        var at: usize = 0;
        while (at < p.insns.len) {
            try c.out.print("{d:>6}: ", .{at});
            at += try ebpf.disasm.writeAt(c.out, p.insns, at, o);
        }
        return .ok;
    }

    fn check(c: Cli, path: []const u8, context: ebpf.checker.Context) !Exit {
        const p = try c.code(path);
        var buf: [64]ebpf.Finding = undefined;
        const found = try ebpf.check(c.arena, p.insns, context, &buf);
        for (found) |f| {
            if (p.lines) |l| if (f.at < l.len) try c.out.print("{s}:{d}: ", .{ path, l[f.at] });
            try c.out.print("{f}\n", .{f});
            if (f.at < p.insns.len) {
                try c.out.writeAll("    ");
                _ = try ebpf.disasm.writeAt(c.out, p.insns, f.at, .{});
            }
        }
        if (found.len == buf.len) try c.out.writeAll("and maybe more\n");
        return if (found.len == 0) .ok else .no;
    }

    fn run(c: Cli, path: []const u8, memory: ?[]const u8, xdp: bool, steps: u64) !Exit {
        const p = try c.code(path);
        var vm: ebpf.Vm = .init(p.insns, .{ .steps = steps });
        var args: [2]u64 = @splat(0);
        var context: [6]u32 = @splat(0);
        if (memory) |name| {
            const bytes = try c.read(name);
            const base = vm.add(bytes, true) orelse return c.trouble("{s}: too large", .{name});
            args = .{ base, bytes.len };
            if (xdp) {
                // data, data_end, data_meta, and three interface numbers
                context[0..3].* = .{ base, base + @as(u32, @intCast(bytes.len)), base };
                args = .{ vm.add(std.mem.asBytes(&context), false).?, 0 };
            }
        }
        const r0 = vm.run(&args) catch |e| {
            if (p.lines) |l| if (vm.at < l.len) try c.err.print("{s}:{d}: ", .{ path, l[vm.at] });
            try c.err.print("{d}: {t}\n", .{ vm.at, e });
            if (vm.at < p.insns.len) {
                try c.err.writeAll("    ");
                _ = try ebpf.disasm.writeAt(c.err, p.insns, vm.at, .{});
            }
            return .no;
        };
        try c.out.print("0x{x}\n", .{r0});
        return .ok;
    }

    fn dispatch(c: Cli, args: []const []const u8) !Exit {
        const Command = enum { @"asm", dis, check, run, help, @"--help", @"-h" };
        const usage = "bad arguments; try: zbpf help";
        if (args.len == 0) return c.trouble(usage, .{});
        const command = std.meta.stringToEnum(Command, args[0]) orelse return c.trouble(usage, .{});
        switch (command) {
            .help, .@"--help", .@"-h" => {
                try c.out.writeAll(help);
                return .ok;
            },
            else => {},
        }
        const Option = enum { @"-o", @"--llvm", @"--xdp", @"--skb", @"--memory", @"--steps" };
        var file: ?[]const u8 = null;
        var to: ?[]const u8 = null;
        var memory: ?[]const u8 = null;
        var context: ebpf.checker.Context = .other;
        var llvm = false;
        var steps: u64 = 1 << 32;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const o = std.meta.stringToEnum(Option, args[i]) orelse {
                if (file != null or (args[i].len > 1 and args[i][0] == '-')) return c.trouble(usage, .{});
                file = args[i];
                continue;
            };
            const ours = switch (o) {
                .@"-o" => command == .@"asm",
                .@"--llvm" => command == .dis,
                .@"--skb" => command == .check,
                .@"--xdp" => command == .check or command == .run,
                .@"--memory", .@"--steps" => command == .run,
            };
            const value: ?[]const u8 = if (i + 1 < args.len) args[i + 1] else null;
            if (!ours) return c.trouble(usage, .{});
            switch (o) {
                .@"--llvm" => llvm = true,
                .@"--skb" => context = .skb,
                .@"--xdp" => {
                    context = .xdp;
                    if (command == .check) continue;
                    memory = value orelse return c.trouble(usage, .{});
                    i += 1;
                },
                else => {
                    const v = value orelse return c.trouble(usage, .{});
                    i += 1;
                    switch (o) {
                        .@"-o" => to = v,
                        .@"--memory" => memory = v,
                        else => steps = std.fmt.parseInt(u64, v, 10) catch return c.trouble(usage, .{}),
                    }
                },
            }
        }
        const path = file orelse return c.trouble(usage, .{});
        return switch (command) {
            .@"asm" => c.assemble(path, to),
            .dis => c.print(path, llvm),
            .check => c.check(path, context),
            .run => c.run(path, memory, context == .xdp, steps),
            else => unreachable,
        };
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const slices = try arena.alloc([]const u8, args.len);
    for (slices, args) |*s, a| s.* = a;
    var out_buf: [8192]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    var err = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
    const cli: Cli = .{ .init = init, .arena = arena, .out = &out.interface, .err = &err.interface };
    const exit: Exit = cli.dispatch(if (slices.len == 0) slices else slices[1..]) catch |e| switch (e) {
        error.Wrong => .no,
        error.Trouble => .trouble,
        else => return e,
    };
    try err.interface.flush();
    try out.interface.flush();
    return @intFromEnum(exit);
}
