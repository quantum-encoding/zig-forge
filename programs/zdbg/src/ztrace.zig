//! ztrace: the system calls of a program and of the processes it starts.

const std = @import("std");
const zdbg = @import("zdbg");
const tracer = @import("tracer.zig");
const files = @import("files.zig");
const calls = zdbg.trace_calls;
const shown = files.shown;
const Io = std.Io;
const Pid = tracer.Pid;
const Modules = @import("Modules.zig");

const stack_max = 256;

const usage =
    \\usage: ztrace [options] PROGRAM [ARGUMENT...]
    \\       ztrace [options] -p PID
    \\
    \\Runs a program and prints its system calls, signals and end.
    \\
    \\  -f, --follow         also trace the processes and threads it starts
    \\  -e, --calls LIST     only these calls: names, or %file, %network, %process, %memory,
    \\                       %signal, separated by commas; with a leading ! all others
    \\  -s, --size N         show up to N bytes of strings (32)
    \\  -T, --time           the time spent in each call, in seconds
    \\  -k, --stack          the functions that led to each call
    \\  -c, --count          a table of the calls instead
    \\  -o, --output FILE    write there instead of standard error
    \\  -R, --fixed          load the program at the same addresses each time
    \\  -p, --pid PID        attach to a running process
    \\  -h, --help
    \\
;

fn die(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("ztrace: " ++ fmt ++ "\n", args);
    std.process.exit(2);
}

const Tracee = struct {
    pid: Pid,
    /// The call it is in.
    call: ?zdbg.trace.Call = null,
    arch: zdbg.machine.Arch = tracer.native,
    /// How many arguments are written.
    written: usize = 0,
    column: usize = 0,
    unfinished: bool = false,
    hidden: bool = false,
    since: u64 = 0,
    /// A child before its execve does what the tracer told it to.
    begun: bool = true,
};

const Count = struct { calls: u64 = 0, errors: u64 = 0, time: u64 = 0 };

const Filter = struct {
    list: []const []const u8 = &.{},
    inverted: bool = false,

    fn takes(f: *const Filter, arch: zdbg.machine.Arch, number: u64) bool {
        if (f.list.len == 0) return true;
        const name = calls.name(arch, number) orelse return f.inverted;
        for (f.list) |x| {
            if (if (x[0] == '%') calls.inClass(name, x[1..]) else std.mem.eql(u8, x, name)) return !f.inverted;
        }
        return f.inverted;
    }
};

const Tool = struct {
    gpa: std.mem.Allocator,
    out: *Io.Writer,
    line: Io.Writer.Allocating,
    tracees: std.AutoArrayHashMapUnmanaged(Pid, Tracee) = .empty,
    filter: Filter = .{},
    text_max: usize = 32,
    follow: bool = false,
    times: bool = false,
    counting: bool = false,
    /// Every line names its process, not only when there are several.
    always_pid: bool = false,
    /// The program that was asked for has not got through its execve.
    starting: bool = false,
    /// For stack traces.
    modules: ?Modules = null,
    /// The one whose line has no end yet.
    open: ?Pid = null,
    counts: std.AutoArrayHashMapUnmanaged(struct { zdbg.machine.Arch, u64 }, Count) = .empty,

    fn begin(t: *Tool, pid: Pid) !void {
        if (t.open != null) {
            if (t.tracees.getPtr(t.open.?)) |x| x.unfinished = true;
            try t.out.writeAll(" <unfinished ...>\n");
            t.open = null;
        }
        t.line.clearRetainingCapacity();
        const w = &t.line.writer;
        const number: u32 = @bitCast(pid);
        if (t.always_pid) try w.print("{d: <5} ", .{number}) else if (t.tracees.count() > 1) try w.print("[pid {d: >5}] ", .{number});
    }

    fn end(t: *Tool) !void {
        try t.line.writer.writeByte('\n');
        try t.flush();
    }

    fn flush(t: *Tool) !void {
        try t.out.writeAll(t.line.written());
        try t.out.flush();
    }

    fn decoder(t: *Tool, x: *const Tracee) zdbg.trace.Decoder {
        return .{ .arch = x.arch, .memory = tracer.memory(&x.pid), .out = &t.line.writer, .text_max = t.text_max };
    }

    fn enter(t: *Tool, x: *Tracee, arch: zdbg.machine.Arch, c: zdbg.trace.Call) !void {
        x.call = c;
        x.arch = arch;
        if (!x.begun) {
            const name = calls.name(arch, c.number) orelse "";
            if (!std.mem.eql(u8, name, "execve")) return;
            x.begun = true;
        }
        x.hidden = !t.filter.takes(arch, c.number);
        x.unfinished = false;
        x.since = now();
        if (x.hidden or t.counting) return;
        try t.begin(x.pid);
        const prefix = t.line.written().len;
        x.written = try t.decoder(x).enter(&c);
        x.column = t.line.written().len - prefix;
        try t.flush();
        t.open = x.pid;
    }

    /// The end of the call, or null when the process ended in it.
    fn leave(t: *Tool, x: *Tracee, r: ?zdbg.trace.Return) !void {
        const c = x.call orelse return;
        x.call = null;
        // The rest of what the child does is the tracer's own.
        if (t.starting and x.begun and r != null) {
            t.starting = false;
            if (r.?.failed) x.begun = false;
        } else if (!x.begun) return;
        if (x.hidden) return;
        const time = now() -| x.since;
        if (t.counting) {
            const e = try t.counts.getOrPutValue(t.gpa, .{ x.arch, c.number }, .{});
            e.value_ptr.calls += 1;
            e.value_ptr.errors += @intFromBool(r != null and r.?.failed);
            e.value_ptr.time += time;
            return;
        }
        const w = &t.line.writer;
        if (x.unfinished or t.open != x.pid) {
            try t.begin(x.pid);
            const prefix = t.line.written().len;
            try w.print("<... {s} resumed>", .{calls.name(x.arch, c.number) orelse "call"});
            x.column = 0;
            try t.finish(x, &c, r, prefix, time);
        } else {
            t.line.clearRetainingCapacity();
            try t.finish(x, &c, r, 0, time);
        }
        t.open = null;
        try t.end();
        if (t.modules != null and r != null) try t.stack(x);
    }

    fn stack(t: *Tool, x: *Tracee) !void {
        const m = &t.modules.?;
        const raw = tracer.rawRegisters(x.pid) catch |e| return t.out.print(" > no stack: {s}\n", .{@errorName(e)});
        const memory = tracer.memory(&x.pid);
        m.refresh(x.pid, memory) catch |e| return t.out.print(" > no stack: {s}\n", .{@errorName(e)});
        var arena: std.heap.ArenaAllocator = .init(t.gpa);
        defer arena.deinit();
        var walk: zdbg.unwind.Walker = .init(m.unwind.items, memory, raw.registers());
        t.line.clearRetainingCapacity();
        const w = &t.line.writer;
        var n: usize = 0;
        var frame: ?*const zdbg.unwind.Frame = &walk.frame;
        while (frame) |f| : (frame = walk.next()) {
            n += 1;
            if (n > stack_max) {
                try w.writeAll(" > ...\n");
                break;
            }
            const pc = f.registers.pc();
            const module = m.at(f.lookupAddress());
            const name = if (module) |y| y.path else "?";
            const r = try m.lookup(f.lookupAddress(), arena.allocator());
            if (r) |found| for (found.locations) |l| {
                if (!l.inlined) break;
                try w.print(" > {f}(", .{shown(name)});
                try place(w, l);
                try w.writeAll(") [inlined]\n");
            };
            try w.print(" > {f}(", .{shown(name)});
            if (r) |found| {
                if (found.symbol) |y| try w.print("{f}+0x{x}", .{ shown(y.name), y.offset +% (pc -% f.lookupAddress()) });
                if (found.locations.len > 0) if (found.locations[found.locations.len - 1].file) |file| {
                    try w.print(" {f}:{d}", .{ shown(try std.fmt.allocPrint(arena.allocator(), "{f}", .{file})), found.locations[found.locations.len - 1].line });
                };
            }
            try w.print(") [0x{x}]\n", .{if (module) |y| pc -% y.slide else pc});
        }
        try t.flush();
    }

    fn place(w: *Io.Writer, l: zdbg.dwarf.Location) !void {
        try w.print("{f}", .{shown(if (l.function) |f| f.name else "?")});
        var b: [1024]u8 = undefined;
        if (l.file) |f| try w.print(" {f}:{d}", .{ shown(std.fmt.bufPrint(&b, "{f}", .{f}) catch &b), l.line });
    }

    fn finish(t: *Tool, x: *Tracee, c: *const zdbg.trace.Call, r: ?zdbg.trace.Return, prefix: usize, time: u64) !void {
        const w = &t.line.writer;
        const d = t.decoder(x);
        if (r) |v| try d.leave(c, x.written, v) else try w.writeByte(')');
        const column = x.column + t.line.written().len - prefix;
        try w.splatByteAll(' ', 39 -| column);
        try w.writeAll(" = ");
        if (r) |v| {
            try d.result(c, v);
            if (t.times) try w.print(" <{d}.{d:0>6}>", .{ time / std.time.ns_per_s, time % std.time.ns_per_s / 1000 });
        } else try w.writeByte('?');
    }

    fn handle(t: *Tool, e: tracer.Event) !void {
        const slot = try t.tracees.getOrPut(t.gpa, e.pid);
        // A new process may report before the one that started it.
        if (!slot.found_existing) slot.value_ptr.* = .{ .pid = e.pid };
        const x = slot.value_ptr;
        var how: tracer.How = .calls;
        var signal: u32 = 0;
        const quiet = t.counting or !x.begun;
        const w = &t.line.writer;
        switch (e.what) {
            .stopped => {},
            .group_stop => |s| {
                if (!quiet) {
                    try t.begin(e.pid);
                    try w.writeAll("--- stopped by ");
                    try zdbg.trace_names.signal(w, s);
                    try w.writeAll(" ---");
                    try t.end();
                }
                how = .listen;
            },
            .enter => |c| try t.enter(x, c.arch, c.call),
            .leave => |r| try t.leave(x, r),
            .signal => |s| {
                signal = s.number;
                if (!quiet) {
                    try t.begin(e.pid);
                    try w.writeAll("--- ");
                    try zdbg.trace_names.signal(w, s.number);
                    try w.writeByte(' ');
                    try zdbg.trace.signalInfo(w, &s.info);
                    try w.writeAll(" ---");
                    try t.end();
                }
            },
            .vfork_done => {},
            .child, .vfork => |pid| {
                const child = try t.tracees.getOrPut(t.gpa, pid);
                if (!child.found_existing) child.value_ptr.* = .{ .pid = pid };
            },
            .exec => |former| if (former != e.pid) {
                // Another thread than the first one did it, and goes on under the number of
                // the first one, in the call that it had begun.
                if (!quiet) {
                    try t.begin(e.pid);
                    try w.print("+++ superseded by execve in pid {d} +++", .{former});
                    try t.end();
                }
                if (t.tracees.get(former)) |f| {
                    x.* = f;
                    x.pid = e.pid;
                    x.unfinished = true;
                    _ = t.tracees.swapRemove(former);
                }
            },
            .exited => |code| {
                try t.leave(x, null);
                if (!quiet) {
                    try t.begin(e.pid);
                    try w.print("+++ exited with {d} +++", .{code});
                    try t.end();
                }
                _ = t.tracees.swapRemove(e.pid);
                return;
            },
            .killed => |k| {
                try t.leave(x, null);
                if (!quiet) {
                    try t.begin(e.pid);
                    try w.writeAll("+++ killed by ");
                    try zdbg.trace_names.signal(w, k.signal);
                    try w.writeAll(if (k.core) " (core dumped) +++" else " +++");
                    try t.end();
                }
                _ = t.tracees.swapRemove(e.pid);
                return;
            },
        }
        tracer.go(e.pid, how, signal) catch |err| if (err != error.Gone) return err;
    }

    fn table(t: *Tool) !void {
        const Sort = struct {
            v: []const Count,
            pub fn lessThan(s: @This(), a: usize, b: usize) bool {
                return if (s.v[a].time != s.v[b].time) s.v[a].time > s.v[b].time else s.v[a].calls > s.v[b].calls;
            }
        };
        t.counts.sort(Sort{ .v = t.counts.values() });
        var total: Count = .{};
        for (t.counts.values()) |c| {
            total.calls += c.calls;
            total.errors += c.errors;
            total.time += c.time;
        }
        try t.out.writeAll("% time     seconds  usecs/call     calls    errors syscall\n");
        const rule = "------ ----------- ----------- --------- --------- ----------------\n";
        try t.out.writeAll(rule);
        for (t.counts.keys(), t.counts.values()) |k, c| {
            try t.row(c, total.time);
            if (calls.name(k[0], k[1])) |n| try t.out.print("{s}\n", .{n}) else try t.out.print("syscall_0x{x}\n", .{k[1]});
        }
        try t.out.writeAll(rule);
        try t.row(total, total.time);
        try t.out.writeAll("total\n");
        try t.out.flush();
    }

    fn row(t: *Tool, c: Count, total: u64) !void {
        const part = @as(f64, @floatFromInt(c.time)) * 100 / @as(f64, @floatFromInt(@max(total, 1)));
        try t.out.print("{d: >6.2} {d: >4}.{d:0>6} {d: >11} {d: >9} ", .{ part, c.time / std.time.ns_per_s, c.time % std.time.ns_per_s / 1000, c.time / 1000 / @max(c.calls, 1), c.calls });
        if (c.errors != 0) try t.out.print("{d: >9} ", .{c.errors}) else try t.out.writeAll("          ");
    }
};

fn now() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Where the shell would find it.
fn find(io: Io, arena: std.mem.Allocator, name: []const u8, path: []const u8) ![:0]const u8 {
    if (std.mem.findScalar(u8, name, '/') != null) return arena.dupeSentinel(u8, name, 0);
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        const p = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ if (dir.len == 0) "." else dir, name }, 0);
        const s = Io.Dir.cwd().statFile(io, p, .{}) catch continue;
        if (s.kind != .file) continue;
        Io.Dir.cwd().access(io, p, .{ .execute = true }) catch continue;
        return p;
    }
    return error.FileNotFound;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    var t: Tool = .{ .gpa = init.gpa, .out = undefined, .line = .init(init.gpa) };
    var output: ?[]const u8 = null;
    var pid: ?Pid = null;
    var fixed = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (a.len < 2 or a[0] != '-') break;
        const is = struct {
            fn is(x: []const u8, short: []const u8, long: []const u8) bool {
                return std.mem.eql(u8, x, short) or std.mem.eql(u8, x, long);
            }
        }.is;
        if (is(a, "--", "--")) {
            i += 1;
            break;
        } else if (is(a, "-h", "--help")) {
            try Io.File.stdout().writeStreamingAll(io, usage);
            return 0;
        } else if (is(a, "-f", "--follow")) {
            t.follow = true;
        } else if (is(a, "-T", "--time")) {
            t.times = true;
        } else if (is(a, "-c", "--count")) {
            t.counting = true;
        } else if (is(a, "-k", "--stack")) {
            t.modules = .init(init.gpa, io);
        } else if (is(a, "-R", "--fixed")) {
            fixed = true;
        } else if (is(a, "-e", "--calls") or is(a, "-s", "--size") or is(a, "-o", "--output") or is(a, "-p", "--pid")) {
            i += 1;
            if (i == args.len) die("{s} needs a value", .{a});
            const v: []const u8 = args[i];
            if (is(a, "-e", "--calls")) {
                t.filter = try filterOf(arena, v);
            } else if (is(a, "-s", "--size")) {
                t.text_max = std.fmt.parseInt(u16, v, 10) catch die("not a size: {f}", .{shown(v)});
                t.text_max = @min(t.text_max, 4096);
            } else if (is(a, "-p", "--pid")) {
                pid = std.fmt.parseInt(Pid, v, 10) catch 0;
                if (pid.? <= 0) die("not a process: {f}", .{shown(v)});
            } else output = v;
        } else die("unknown option: {f}", .{shown(a)});
    }
    const command = args[i..];
    if ((command.len == 0) == (pid == null)) die("a program or a process is needed\n{s}", .{usage});

    var buffer: [16384]u8 = undefined;
    const file = if (output) |p| Io.Dir.cwd().createFile(io, p, .{}) catch |e| die("{f}: {s}", .{ shown(p), @errorName(e) }) else Io.File.stderr();
    var writer = file.writerStreaming(io, &buffer);
    t.out = &writer.interface;
    t.always_pid = t.follow and output != null;

    const options: tracer.Options = .{ .follow = t.follow, .kill = pid == null };
    var child: ?tracer.Child = null;
    if (pid) |p| {
        tracer.attach(p, options) catch |e| die("process {d}: {s}", .{ p, @errorName(e) });
        try t.tracees.put(t.gpa, p, .{ .pid = p });
        if (t.follow) try threads(&t, io, p, options);
    } else {
        t.starting = true;
        const path = find(io, arena, command[0], init.environ_map.get("PATH") orelse "/usr/bin:/bin") catch |e| die("{f}: {s}", .{ shown(command[0]), @errorName(e) });
        const argv = try arena.allocSentinel(?[*:0]const u8, command.len, null);
        for (argv, command) |*x, c| x.* = c.ptr;
        const envp = init.minimal.environ.block.slice.ptr;
        child = tracer.start(path, argv.ptr, envp, options, fixed) catch |e| die("{f}: {s}", .{ shown(command[0]), @errorName(e) });
        try t.tracees.put(t.gpa, child.?.pid, .{ .pid = child.?.pid, .begun = false });
        // The keys for these reach the program as well, and it decides.
        ignoreKeys();
    }
    var code: u8 = 0;
    while (try tracer.wait(-1, false)) |e| {
        if (child != null and e.pid == child.?.pid) switch (e.what) {
            .exited => |c| code = c,
            .killed => |k| code = @truncate(128 + k.signal),
            else => {},
        };
        try t.handle(e);
    }
    defer t.line.deinit();
    defer if (t.modules) |*m| m.deinit();
    defer t.tracees.deinit(t.gpa);
    defer t.counts.deinit(t.gpa);
    if (t.counting) try t.table();
    if (child) |c| if (c.execError()) |n| {
        for (zdbg.trace_names.errors) |e| if (e[0] == n) die("{f}: {s}", .{ shown(command[0]), e[2] });
        die("{f}: error {d}", .{ shown(command[0]), n });
    };
    return code;
}

/// The other threads of a process. More may start meanwhile, so it looks until there is
/// nothing new; those started by a traced one are followed by the kernel.
fn threads(t: *Tool, io: Io, pid: Pid, o: tracer.Options) !void {
    var name: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&name, "/proc/{d}/task", .{@as(u32, @bitCast(pid))});
    var found = true;
    while (found) {
        found = false;
        var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch return) |e| {
            const id = std.fmt.parseInt(Pid, e.name, 10) catch continue;
            const slot = try t.tracees.getOrPut(t.gpa, id);
            if (slot.found_existing) continue;
            slot.value_ptr.* = .{ .pid = id };
            found = true;
            tracer.attach(id, o) catch {
                _ = t.tracees.swapRemove(id);
            };
        }
    }
}

fn ignoreKeys() void {
    const act: std.os.linux.Sigaction = .{ .handler = .{ .handler = std.os.linux.SIG.IGN }, .mask = std.mem.zeroes(std.os.linux.sigset_t), .flags = 0 };
    _ = std.os.linux.sigaction(.INT, &act, null);
    _ = std.os.linux.sigaction(.QUIT, &act, null);
}

fn filterOf(arena: std.mem.Allocator, text: []const u8) !Filter {
    var s = text;
    var f: Filter = .{};
    // As strace has it.
    if (std.mem.startsWith(u8, s, "trace=")) s = s["trace=".len..];
    if (s.len > 0 and s[0] == '!') {
        f.inverted = true;
        s = s[1..];
    }
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |x| {
        const known = x.len > 0 and if (x[0] == '%') calls.isClass(x[1..]) else calls.isName(x);
        if (!known) die("no such call: {f}", .{shown(x)});
        try list.append(arena, x);
    }
    f.list = list.items;
    return f;
}
