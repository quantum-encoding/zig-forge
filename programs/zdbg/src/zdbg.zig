//! zdbg: a debugger for programs and core files.

const std = @import("std");
const zdbg = @import("zdbg");
const files = @import("files.zig");
const Session = @import("Session.zig");
const Live = @import("Live.zig");
const tracer = @import("tracer.zig");
const variables = zdbg.variables;
const machine = zdbg.machine;
const shown = files.shown;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const usage =
    \\usage: zdbg [options] PROGRAM [ARGUMENT...]
    \\       zdbg [options] -c CORE [PROGRAM]
    \\       zdbg [options] -p PID
    \\
    \\Runs a program step by step, or looks at what a crashed one left.
    \\
    \\  -c, --core FILE        a core file
    \\  -p, --pid PID          attach to a running process
    \\  -e, --command COMMAND  run this first; may be given several times
    \\  -b, --batch            end after these commands
    \\  -h, --help
    \\
;

const help =
    \\break PLACE, tbreak PLACE  stop at FILE:LINE, LINE, FUNCTION or *ADDRESS; tbreak once
    \\delete [N], enable N, disable N
    \\run [ARGUMENT...], start   from the beginning; start stops in main
    \\continue, c
    \\step, s [N]                to another source line, into functions
    \\next, n [N]                to another source line, over functions
    \\stepi, si, nexti, ni [N]   by instructions
    \\finish                     until the selected function returns
    \\until PLACE                until there, or the function returns
    \\backtrace, bt [N] [full]   the calls that led here, with variables
    \\frame, f [N], up, down     select a call
    \\thread [N]                 select a thread
    \\print, p PATH              a.b->c[2], *p, &x, $rax; p/x in hexadecimal
    \\set PATH = NUMBER
    \\whatis PATH                its type
    \\x/COUNT FORMAT SIZE PATH   memory: x/4xg $sp; formats x d u c s, sizes b h w g
    \\info locals, args, registers, threads, breakpoints, files, frame, signal
    \\list, l [PLACE]            source lines
    \\kill, detach, quit
    \\
;

fn die(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zdbg: " ++ fmt ++ "\n", args);
    std.process.exit(2);
}

/// Something to tell the user, after which the next command is read.
const Told = error{Told};

const Tool = struct {
    gpa: Allocator,
    io: Io,
    out: *Io.Writer,
    s: *Session,
    live: ?*Live = null,
    core: ?*Session.CoreFile = null,
    program: ?[]const u8 = null,
    arguments: []const []const u8 = &.{},
    envp: [*:null]const ?[*:0]const u8,
    /// Of one command.
    arena: std.heap.ArenaAllocator,
    listed: ?struct { path: []const u8, line: u32 } = null,
    sources: std.StringHashMapUnmanaged(?[]const u8) = .empty,
    /// Breakpoints that were set before there was a process.
    waiting: std.ArrayList(struct { what: []const u8, temporary: bool }) = .empty,
    quit: bool = false,

    fn say(t: *Tool, comptime fmt: []const u8, args: anytype) (Told || Io.Writer.Error) {
        t.out.print(fmt ++ "\n", args) catch return error.WriteFailed;
        return error.Told;
    }

    fn execute(t: *Tool, line: []const u8) !void {
        _ = t.arena.reset(.retain_capacity);
        t.command(std.mem.trim(u8, line, " \t\r\n")) catch |e| switch (e) {
            error.Told => {},
            error.WriteFailed, error.OutOfMemory => return e,
            error.NoProcess => try t.out.writeAll("The program is not running.\n"),
            error.NoSuchName => try t.out.writeAll("No such name here.\n"),
            error.NoPlace => try t.out.writeAll("The compiler did not record where it is.\n"),
            error.NotAStructure => try t.out.writeAll("Not a structure.\n"),
            error.NotAPointer => try t.out.writeAll("Not a pointer, array or number.\n"),
            error.NotAnExpression => try t.out.writeAll("Not a path to a value.\n"),
            else => try t.out.print("Failed: {s}\n", .{@errorName(e)}),
        };
        try t.out.flush();
    }

    fn command(t: *Tool, line: []const u8) !void {
        if (line.len == 0 or line[0] == '#') return;
        var end: usize = 0;
        while (end < line.len and line[end] != ' ' and line[end] != '/') end += 1;
        const name = line[0..end];
        const rest = std.mem.trim(u8, line[end..], " ");
        const Name = enum { @"break", b, tbreak, tb, delete, d, enable, disable, run, r, start, @"continue", c, step, s, next, n, stepi, si, nexti, ni, finish, fin, until, u, backtrace, bt, where, frame, f, up, down, thread, print, p, set, whatis, x, info, i, list, l, kill, k, detach, quit, q, help, h };
        switch (std.meta.stringToEnum(Name, name) orelse return t.say("Unknown command. Try help.", .{})) {
            .@"break", .b => try t.breakAt(rest, false),
            .tbreak, .tb => try t.breakAt(rest, true),
            .delete, .d => {
                const l = t.live orelse {
                    t.waiting.clearRetainingCapacity();
                    return;
                };
                if (rest.len == 0) {
                    while (l.breakpoints.items.len > 0) _ = l.deleteBreakpoint(l.breakpoints.items[0].id);
                } else if (!l.deleteBreakpoint(try t.count(rest))) return t.say("No such breakpoint.", .{});
            },
            .enable, .disable => {
                const l = t.live orelse return error.NoProcess;
                const id = try t.count(rest);
                for (l.breakpoints.items) |*b| if (b.id == id) {
                    b.enabled = name[0] == 'e';
                    return;
                };
                return t.say("No such breakpoint.", .{});
            },
            .run, .r => {
                if (rest.len > 0) {
                    var list: std.ArrayList([]const u8) = .empty;
                    var it = std.mem.tokenizeScalar(u8, rest, ' ');
                    while (it.next()) |a| try list.append(t.s.modules.arena.allocator(), try t.s.modules.arena.allocator().dupe(u8, a));
                    t.arguments = list.items;
                }
                try t.begin();
                try t.goOn();
            },
            .start => {
                try t.begin();
                _ = try t.addBreakpoint("main", true);
                try t.goOn();
            },
            .@"continue", .c => {
                if (t.live == null) return error.NoProcess;
                try t.goOn();
            },
            .step, .s, .next, .n => {
                const how: How = if (name[0] == 's') .into else .over;
                for (0..if (rest.len > 0) try t.count(rest) else 1) |_| if (!try t.stepLine(how)) return;
                try t.where();
            },
            .stepi, .si, .nexti, .ni => {
                const l = t.live orelse return error.NoProcess;
                for (0..if (rest.len > 0) try t.count(rest) else 1) |_| {
                    const before = (t.s.thread() orelse return error.NoProcess).registers;
                    var stop = try l.step();
                    if (stop == .done and name[0] == 'n') if (t.called(&before)) |back| {
                        stop = try l.runTo(back, before.sp());
                    };
                    if (!try t.report(stop)) return;
                }
                try t.where();
            },
            .finish, .fin => try t.finish(),
            .until, .u => {
                const l = t.live orelse return error.NoProcess;
                const places = try t.resolve(rest);
                if (places.len == 0) return t.say("No code there.", .{});
                const x = try t.s.frames(2);
                l.internal = places[0];
                defer l.internal = null;
                const stop = if (x.pcs.len > 1) try l.runToEither(x.pcs[1], x.registers[1].sp()) else try l.run();
                if (try t.report(stop)) try t.where();
            },
            .backtrace, .bt, .where => try t.backtrace(rest),
            .frame, .f, .up, .down => {
                const x = try t.s.frames(std.math.maxInt(usize));
                const by = if (rest.len > 0) try t.count(rest) else if (name[0] == 'f') t.s.selected else 1;
                if (name[0] == 'f') t.s.selected = by else if (name[0] == 'u') t.s.selected +|= by else t.s.selected -|= by;
                t.s.selected = @min(t.s.selected, x.frames.len - 1);
                try t.frameLine(t.s.selected, true);
                try t.sourceLine();
            },
            .thread => {
                if (rest.len == 0) return t.info("threads");
                const n = try t.count(rest);
                if (n == 0 or n > t.s.threads.items.len) return t.say("No such thread.", .{});
                t.s.moved();
                t.s.current = n - 1;
                try t.frameLine(0, true);
                try t.sourceLine();
            },
            .print, .p => try t.print(rest),
            .set => try t.assign(rest),
            .whatis => {
                const f = try t.evaluate(rest);
                switch (f[1]) {
                    .number => try t.out.writeAll("long\n"),
                    .address => |v| {
                        try variables.typeName(f[0].d, v.type, t.out);
                        try t.out.writeAll(" *\n");
                    },
                    .value => |v| {
                        try variables.typeName(f[0].d, v.type, t.out);
                        try t.out.writeByte('\n');
                    },
                }
            },
            .x => try t.examine(rest),
            .info, .i => try t.info(rest),
            .list, .l => try t.listSource(rest),
            .kill, .k => {
                const l = t.live orelse return error.NoProcess;
                l.kill();
                t.gone();
            },
            .detach => {
                const l = t.live orelse return error.NoProcess;
                l.detach();
                t.gone();
            },
            .quit, .q => t.quit = true,
            .help, .h => try t.out.writeAll(help),
        }
    }

    fn count(t: *Tool, text: []const u8) !u32 {
        return std.fmt.parseInt(u32, text, 10) catch t.say("Not a number: {f}", .{shown(text)});
    }

    /// The process is gone; its breakpoints stay for the next one.
    fn gone(t: *Tool) void {
        const l = t.live orelse return;
        const arena = t.s.modules.arena.allocator();
        for (l.breakpoints.items) |b| if (!b.temporary) t.waiting.append(t.gpa, .{ .what = arena.dupe(u8, b.what) catch continue, .temporary = false }) catch {};
        l.deinit();
        t.live = null;
        t.s.threads.clearRetainingCapacity();
        t.s.moved();
    }

    fn begin(t: *Tool) !void {
        if (t.core != null) return t.say("A core file does not run.", .{});
        const path = t.program orelse return t.say("There is no program to run.", .{});
        if (t.live) |l| {
            l.kill();
            t.gone();
        }
        const arena = t.arena.allocator();
        const argv = try arena.allocSentinel(?[*:0]const u8, t.arguments.len + 1, null);
        argv[0] = try arena.dupeSentinel(u8, path, 0);
        for (argv[1..], t.arguments) |*x, a| x.* = try arena.dupeSentinel(u8, a, 0);
        try t.out.flush();
        const child = try tracer.start(argv[0].?, argv.ptr, t.envp, Live.options, true);
        while (try tracer.wait(child.pid, false)) |e| switch (e.what) {
            .exec => break,
            .exited, .killed => {
                const n = child.execError() orelse 0;
                for (zdbg.trace_names.errors) |x| if (x[0] == n) return t.say("{f}: {s}", .{ shown(path), x[2] });
                return t.say("{f} did not start.", .{shown(path)});
            },
            else => try tracer.go(e.pid, .cont, 0),
        };
        _ = std.os.linux.close(child.failure);
        const l = try Live.init(t.s, child.pid, true);
        t.live = l;
        l.threads.getPtr(child.pid).?.running = false;
        try t.loaded();
        for (t.waiting.items) |w| {
            const b = try l.addBreakpoint(w.what, w.temporary);
            t.locate(b, false) catch {};
        }
        t.waiting.clearRetainingCapacity();
        // At the program's first instruction the dynamic linker has loaded all libraries.
        const m = t.s.modules.list.items;
        if (m.len > 0 and m[0].program.image.entry != 0) {
            const stop = try l.runTo(m[0].program.image.entry +% m[0].slide, 0);
            if (stop != .done) {
                _ = try t.report(stop);
                return;
            }
            try t.loaded();
        }
    }

    /// Looks again at what is in memory, and for the places of all breakpoints.
    fn loaded(t: *Tool) !void {
        const l = t.live orelse return;
        try t.s.modules.refresh(l.via, t.s.memory);
        t.s.moved();
        for (l.breakpoints.items) |*b| t.locate(b, true) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    }

    fn locate(t: *Tool, b: *Live.Breakpoint, again: bool) !void {
        // The place of a line without a file depends on where one is.
        if (again and b.addresses.len > 0) return;
        const list = try t.resolve(b.what);
        t.gpa.free(b.addresses);
        b.addresses = &.{};
        b.addresses = try t.gpa.dupe(u64, list);
    }

    fn addBreakpoint(t: *Tool, what: []const u8, temporary: bool) !*Live.Breakpoint {
        const b = try t.live.?.addBreakpoint(what, temporary);
        try t.locate(b, false);
        return b;
    }

    fn breakAt(t: *Tool, text: []const u8, temporary: bool) !void {
        var what = text;
        if (what.len == 0) {
            const pc = (t.s.thread() orelse return error.NoProcess).registers.pc();
            what = try std.fmt.allocPrint(t.arena.allocator(), "*0x{x}", .{pc});
        } else if (std.ascii.isDigit(what[0]) and t.s.threads.items.len > 0) {
            // A line of the current file.
            const f = try t.s.frame();
            const l = f.location orelse return t.say("No source file here.", .{});
            what = try std.fmt.allocPrint(t.arena.allocator(), "{f}:{s}", .{ l.file orelse return t.say("No source file here.", .{}), what });
        }
        if (t.live == null) {
            if (t.core != null) return t.say("A core file does not run.", .{});
            try t.waiting.append(t.gpa, .{ .what = try t.s.modules.arena.allocator().dupe(u8, what), .temporary = temporary });
            return t.out.print("Breakpoint at {f} when the program runs\n", .{shown(what)});
        }
        const b = try t.addBreakpoint(what, temporary);
        try t.out.print("Breakpoint {d} at ", .{b.id});
        if (b.addresses.len == 0) return t.out.print("{f}, which is not in the program\n", .{shown(what)});
        for (b.addresses, 0..) |a, i| {
            if (i > 0) try t.out.writeAll(", ");
            try t.out.print("0x{x}", .{a});
            if (try t.s.modules.lookup(a, t.arena.allocator())) |r| if (r.locations.len > 0) if (r.locations[0].file) |f| {
                try t.out.print(": {f}:{d}", .{ shown(try t.pathText(f)), r.locations[0].line });
            };
        }
        try t.out.writeByte('\n');
    }

    fn pathText(t: *Tool, p: zdbg.line.Path) ![]const u8 {
        return std.fmt.allocPrint(t.arena.allocator(), "{f}", .{p});
    }

    /// The addresses in memory of what the user wrote.
    fn resolve(t: *Tool, what: []const u8) ![]const u64 {
        const arena = t.arena.allocator();
        var all: std.ArrayList(u64) = .empty;
        if (what.len > 1 and what[0] == '*') {
            if (std.fmt.parseInt(u64, what[1..], 0)) |a| {
                try all.append(arena, a);
            } else |_| if (t.s.threads.items.len > 0) {
                const f = try t.evaluate(what[1..]);
                try all.append(arena, try addressOf(f[0], f[1]));
            }
            return all.items;
        }
        const colon = std.mem.findScalarLast(u8, what, ':');
        const line: ?u32 = if (colon) |i| std.fmt.parseInt(u32, what[i + 1 ..], 10) catch null else null;
        for (t.s.modules.list.items) |m| {
            const s = t.s.modules.symbolizer(m) orelse continue;
            var found: std.ArrayList(u64) = .empty;
            if (s.info) |*d| {
                if (line) |n| {
                    _ = zdbg.places.ofLine(d, what[0..colon.?], n, arena, &found) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
                } else zdbg.places.ofFunction(d, what, arena, &found) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
            }
            if (line == null and found.items.len == 0) for ([_]*const zdbg.Image{ &s.symbols, &s.program }) |im| {
                for (im.symbols) |x| if (x.kind == .function and x.addr != 0 and std.mem.eql(u8, im.symbolName(x), what)) {
                    if (std.mem.findScalar(u64, found.items, x.addr) == null) try found.append(arena, x.addr);
                };
                if (found.items.len > 0) break;
            };
            for (found.items) |a| try all.append(arena, a +% m.slide);
        }
        return all.items;
    }

    const Evaluated = struct { *const variables.Frame, variables.Path.Result };

    /// What a path means here, or else in another module: its global variables.
    fn evaluate(t: *Tool, path: []const u8) !Evaluated {
        const arena = t.arena.allocator();
        const f = try t.s.scope();
        return .{ f[0], variables.Path.evaluate(f[0], f[1], path, arena) catch |e| {
            if (e != error.NoSuchName and e != error.NoPlace) return e;
            var why = e;
            for (t.s.modules.list.items) |m| {
                if (m.slide == f[0].slide) continue;
                const symbolizer = t.s.modules.symbolizer(m) orelse continue;
                const other = try arena.create(variables.Frame);
                other.* = f[0].*;
                other.d = if (symbolizer.info) |*d| d else continue;
                other.slide = m.slide;
                other.pc = std.math.maxInt(u64);
                return .{ other, variables.Path.evaluate(other, 0, path, arena) catch |x| switch (x) {
                    error.NoSuchName => continue,
                    error.NoPlace => {
                        why = x;
                        continue;
                    },
                    else => return x,
                } };
            }
            return why;
        } };
    }

    fn addressOf(f: *const variables.Frame, r: variables.Path.Result) !u64 {
        return switch (r) {
            .number, .address => @bitCast(try r.integer(f)),
            .value => |v| if ((variables.typeAt(f.d, v.type) catch return error.NotAPointer).kind == .function and v.place == .memory) v.place.memory else @bitCast(try variables.integer(f, v)),
        };
    }

    fn goOn(t: *Tool) !void {
        const l = t.live orelse return error.NoProcess;
        while (true) {
            // The program may write to the same terminal.
            try t.out.flush();
            const stop = try l.run();
            if (stop == .exec) {
                try t.loaded();
                try t.out.writeAll("The process runs another program.\n");
                const m = t.s.modules.list.items;
                if (m.len > 0) {
                    const x = try l.runTo(m[0].program.image.entry +% m[0].slide, 0);
                    if (x != .done) {
                        if (try t.report(x)) try t.where();
                        return;
                    }
                    try t.loaded();
                }
                continue;
            }
            if (try t.report(stop)) try t.where();
            return;
        }
    }

    /// Says why the program stopped. False when that ends what was being done.
    fn report(t: *Tool, stop: Live.Stop) !bool {
        const w = t.out;
        switch (stop) {
            .done => {
                try t.hide();
                return true;
            },
            .breakpoint => |id| {
                const l = t.live.?;
                try t.loadedLater();
                for (l.breakpoints.items) |b| if (b.id == id) {
                    // A breakpoint of the caller is not one in the function that it inlines.
                    const f = try t.s.frame();
                    const inside = if (f.location) |x| (if (x.function) |n| std.mem.eql(u8, n.name, b.what) or std.mem.eql(u8, n.linkage, b.what) else false) else false;
                    if (!inside and std.mem.findAny(u8, b.what, ":*") == null) try t.hide();
                    try w.print("{s} {d}, ", .{ if (b.temporary) "Temporary breakpoint" else "Breakpoint", id });
                    if (b.temporary) _ = l.deleteBreakpoint(id);
                    break;
                };
                try t.where();
            },
            .signal => |x| {
                try t.loadedLater();
                try t.hide();
                try w.writeAll("Signal ");
                try zdbg.trace_names.signal(w, x.number);
                try w.writeByte(' ');
                try zdbg.trace.signalInfo(w, &x.info);
                try w.writeByte('\n');
                try t.where();
            },
            .interrupted => {
                try t.hide();
                try w.writeAll("Interrupted\n");
                try t.where();
            },
            .exec => try t.loaded(),
            .exited => |c| {
                try w.print("The program exited with {d}\n", .{c});
                t.gone();
            },
            .killed => |k| {
                try w.writeAll("The program was killed by ");
                try zdbg.trace_names.signal(w, k.signal);
                try w.writeAll(if (k.core) ", core dumped\n" else "\n");
                t.gone();
            },
        }
        return false;
    }

    /// dlopen may have brought something.
    fn loadedLater(t: *Tool) !void {
        const l = t.live orelse return;
        t.s.modules.refresh(l.via, t.s.memory) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
        t.s.moved();
        for (l.breakpoints.items) |*b| t.locate(b, true) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    }

    /// The return address, when the instruction before was a call.
    fn called(t: *Tool, before: *const machine.Registers) ?u64 {
        const now = (t.s.thread() orelse return null).registers;
        if (t.s.arch == .aarch64) {
            const back = now.r[30];
            return if (back == before.pc() +% 4 and now.pc() != back) back else null;
        }
        if (now.sp() != before.sp() -% 8) return null;
        const back = t.s.memory.int(now.sp(), 8) orelse return null;
        // The longest instruction has 15 bytes. A push of such a value does not jump.
        const jumped = now.pc() < before.pc() or now.pc() -% before.pc() > 15 or now.pc() != back;
        return if (back > before.pc() and back - before.pc() <= 15 and jumped) back else null;
    }

    const Here = struct {
        row: ?zdbg.line.Row,
        end: u64 = 0,
        depth: usize = 0,
        scope: u64 = 0,
        /// Of the inlined calls, how many begin here.
        begins: usize = 0,
    };

    /// The row of the line table, and how deep in inlined calls the code is.
    fn here(t: *Tool, pc: u64) !Here {
        const x = t.s.row(pc) orelse return .{ .row = null };
        const slide = x.module.slide;
        var h: Here = .{ .row = x.row.* };
        h.row.?.addr +%= slide;
        // The rows of a line that follow each other are one piece.
        const rows = x.table.rows;
        var j = x.row - rows.ptr + 1;
        while (j < rows.len and !rows[j].flags.end_sequence and (rows[j].addr == x.row.addr or rows[j].line == x.row.line and rows[j].file == x.row.file)) j += 1;
        h.end = (if (j < rows.len) rows[j].addr else x.row.addr) +% slide;
        var scopes: std.ArrayList(zdbg.dwarf.Scope) = .empty;
        try x.d.scopesAt(x.unit, pc -% slide, t.arena.allocator(), &scopes);
        if (scopes.items.len > 0) h.scope = scopes.items[0].entry;
        for (scopes.items) |y| h.depth += @intFromBool(y.kind == .inlined);
        h.begins = zdbg.places.beginning(x.d, x.unit, pc -% slide, scopes.items);
        return h;
    }

    const How = union(enum) {
        into,
        over,
        /// Until this many inlined calls are left.
        out: usize,
    };

    /// Shows the thread as about to make the inlined calls that begin here.
    fn hide(t: *Tool) !void {
        const pc = (t.s.thread() orelse return).registers.pc();
        t.s.hide((try t.here(pc)).begins);
    }

    /// Runs until another source line begins. False when something else ended that, which
    /// has been reported.
    fn stepLine(t: *Tool, how: How) !bool {
        const l = t.live orelse return error.NoProcess;
        var x = try t.s.frames(2);
        const start = try t.here(x.pcs[0]);
        const row = start.row orelse {
            // Without lines the only thing that makes sense is to get back to some.
            try t.finish();
            return false;
        };
        var cfa = x.physical[0].cfa orelse x.registers[0].sp();
        if (how == .into and t.s.hidden > 0) {
            t.s.hide(t.s.hidden - 1);
            return true;
        }
        var depth = start.depth - @min(start.depth, t.s.hidden);
        var line = if (t.s.hidden > 0) (if (x.frames[0].location) |y| y.line else row.line) else row.line;
        var low = row.addr;
        var end = start.end;
        while (true) {
            const before = (t.s.thread() orelse return error.NoProcess).registers;
            const stop = try l.step();
            if (stop != .done) {
                _ = try t.report(stop);
                return false;
            }
            var pc = t.s.thread().?.registers.pc();
            if (t.called(&before)) |back| {
                if (how == .into) if (try t.entered()) |place| {
                    const s = try l.runTo(place, 0);
                    if (s != .done) _ = try t.report(s);
                    return s == .done;
                };
                const s = try l.runTo(back, before.sp());
                if (s != .done) {
                    _ = try t.report(s);
                    return false;
                }
                pc = t.s.thread().?.registers.pc();
            }
            if (pc >= low and pc < end and how != .out) continue;
            if (l.isBreakpoint(pc)) {
                _ = try t.report(l.arrive(pc));
                return false;
            }
            const h = try t.here(pc);
            const returned = t.s.thread().?.registers.sp() >= cfa;
            const r = h.row orelse {
                // Behind the end of the function: there may be nothing to show.
                if (returned) return true;
                // A jump into a function without lines ends with a return to the caller.
                x = try t.s.frames(2);
                if (x.pcs.len < 2) return true;
                const s = try l.runTo(x.pcs[1], x.registers[1].sp());
                if (s != .done) {
                    _ = try t.report(s);
                    return false;
                }
                continue;
            };
            if (returned) {
                x = try t.s.frames(1);
                cfa = x.physical[0].cfa orelse x.registers[0].sp();
                depth = h.depth - h.begins;
            } else if (h.depth > depth) switch (how) {
                .out => |n| if (h.depth - h.begins > n) continue,
                .into, .over => {
                    if (h.depth - h.begins == depth) {
                        // An inlined call is about to be made.
                        const y = try t.s.modules.lookup(pc, t.arena.allocator());
                        const from = if (y) |z| (if (h.begins < z.locations.len) z.locations[h.begins].line else line) else line;
                        if (from != line) {
                            t.s.hide(h.begins);
                            return true;
                        }
                        if (how == .into) {
                            t.s.hide(h.begins - 1);
                            return true;
                        }
                    } else if (how == .into) {
                        t.s.hide(h.begins);
                        return true;
                    }
                    continue;
                },
            };
            // The rest of a line that made a call is not the beginning of one.
            const rest = returned and if (t.s.row(pc -% 1)) |y| y.row.line == r.line and y.row.file == r.file else false;
            const first = pc == r.addr and r.flags.is_stmt and !rest;
            if (first and r.line != 0 and (r.line != line or how == .out)) {
                t.s.hide(h.begins);
                return true;
            }
            // In the middle of another line: on to its end.
            if (pc == r.addr and !returned) continue;
            line = r.line;
            low = r.addr;
            end = h.end;
        }
    }

    /// After a call: where the variables of the function are ready, if it has source lines.
    fn entered(t: *Tool) !?u64 {
        const l = t.live.?;
        // Calls of library functions go through a table of jumps, and the first time through
        // the dynamic linker, which looks for the function.
        for (0..1000) |_| {
            const before = (t.s.thread() orelse return null).registers;
            const pc = before.pc();
            const m = t.s.modules.at(pc) orelse return null;
            const linker = std.mem.startsWith(u8, std.fs.path.basename(m.path), "ld-");
            const h = try t.here(pc);
            if (h.row != null and h.scope != 0 and !linker) {
                return try zdbg.places.afterEntry(&t.s.modules.symbolizer(m).?.info.?, pc -% m.slide, t.arena.allocator()) +% m.slide;
            }
            const in_table = for (m.program.image.sections) |x| {
                if (std.mem.startsWith(u8, x.name, ".plt") and pc -% m.slide -% x.addr < x.size) break true;
            } else false;
            if (!in_table and !linker) return null;
            if (try l.step() != .done) return null;
            if (t.called(&before)) |back| if (try l.runTo(back, before.sp()) != .done) return null;
        }
        return null;
    }

    fn finish(t: *Tool) anyerror!void {
        const l = t.live orelse return error.NoProcess;
        const x = try t.s.frames(std.math.maxInt(usize));
        const f = x.frames[@min(t.s.selected, x.frames.len - 1)];
        var outer: usize = 0;
        for (x.frames) |y| outer += @intFromBool(y.physical == f.physical and y.level > f.level);
        if (outer > 0) {
            // Inlined: there is no return. What it called has to return first.
            if (f.physical > 0) {
                const stop = try l.runTo(x.pcs[f.physical], x.registers[f.physical].sp());
                if (!try t.report(stop)) return;
            }
            if ((try t.here(t.s.thread().?.registers.pc())).depth < outer or try t.stepLine(.{ .out = outer - 1 })) try t.where();
            return;
        }
        if (f.physical + 1 >= x.pcs.len) return t.say("Nobody called this function.", .{});
        const back = x.pcs[f.physical + 1];
        const sp = x.registers[f.physical + 1].sp();
        const d = x.physical[f.physical].d;
        const slide = x.physical[f.physical].slide;
        const pc = x.physical[f.physical].pc;
        const stop = try l.runTo(back, sp);
        if (!try t.report(stop)) return;
        try t.where();
        t.returnValue(d, slide, pc) catch |e| if (e == error.WriteFailed) return e;
    }

    /// The value that a function returned, when a register has it.
    fn returnValue(t: *Tool, d: *zdbg.Dwarf, slide: u64, pc: u64) !void {
        const u = try d.unitAt(pc) orelse return;
        const arena = t.arena.allocator();
        var scopes: std.ArrayList(zdbg.dwarf.Scope) = .empty;
        try d.scopesAt(u, pc, arena, &scopes);
        if (scopes.items.len == 0) return;
        const type_entry = try variables.returnType(d, scopes.items[0].entry) orelse return;
        const k = try variables.typeAt(d, type_entry);
        if (k.size == 0 or k.size > 8 or k.kind == .structure or k.kind == .@"union" or k.kind == .array) return;
        const thread = t.s.thread() orelse return error.NoProcess;
        const vector = k.kind == .float;
        if (vector and thread.vectors == null) return;
        const b = try arena.create([16]u8);
        b.* = @splat(0);
        if (vector) b.* = thread.vectors.?[0] else std.mem.writeInt(u64, b[0..8], thread.registers.r[0], .little);
        const f: variables.Frame = .{ .d = d, .slide = slide, .pc = pc, .registers = &thread.registers, .memory = t.s.memory };
        try t.out.writeAll("Returned ");
        var p: variables.Printer = .{ .f = &f, .w = t.out, .arena = arena };
        try p.value(.{ .type = type_entry, .place = try .known(arena, b[0..@intCast(k.size)]) });
        try t.out.writeByte('\n');
    }

    fn where(t: *Tool) !void {
        t.listed = null;
        try t.frameLine(t.s.selected, false);
        try t.sourceLine();
    }

    /// "#1  0x... in area (s=0x...) at /src/sample.c:58"
    fn frameLine(t: *Tool, i: usize, numbered: bool) !void {
        const x = try t.s.frames(if (i == 0) 1 else std.math.maxInt(usize));
        const f = x.frames[i];
        const w = t.out;
        if (numbered) try w.print("#{d: <3}", .{i});
        const begins = if (f.level == 0 and x.exact[f.physical] and f.physical == 0) (try t.here(x.pcs[0])).row else null;
        // In the middle of a line the address says more.
        if (f.level == 0 and (begins == null or begins.?.addr != x.pcs[f.physical])) try w.print("0x{x:0>12} in ", .{x.pcs[f.physical]});
        const name = if (f.location) |l| (if (l.function) |n| n.name else "") else "";
        if (name.len > 0) {
            try w.print("{f} (", .{shown(name)});
            try t.parameters(x, i);
            try w.writeByte(')');
        } else if (f.symbol) |s| {
            try w.print("{f}+{d} ()", .{ shown(s.name), s.offset });
        } else try w.writeAll("?? ()");
        if (f.location != null and f.location.?.file != null) {
            try w.print(" at {f}:{d}", .{ shown(try t.pathText(f.location.?.file.?)), f.location.?.line });
        } else if (f.module) |m| try w.print(" from {f}", .{shown(m.path)});
        if (f.how == .guess) try w.writeAll(" (guessed)");
        try w.writeByte('\n');
    }

    fn parameters(t: *Tool, x: *Session.Stack, i: usize) !void {
        const f = x.frames[i];
        const arena = t.arena.allocator();
        var found: std.ArrayList(variables.Variable) = .empty;
        // The values may depend on the callers.
        const all = try t.s.frames(std.math.maxInt(usize));
        const p = &all.physical[f.physical];
        variables.list(p, f.level, arena, &found) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
        var first = true;
        for (found.items) |v| if (v.parameter) {
            if (!first) try t.out.writeAll(", ");
            first = false;
            try t.out.print("{f}=", .{shown(v.name)});
            // As in a list of arguments: of structures only that there is one.
            if (v.value) |y| {
                const kind = if (variables.typeAt(p.d, y.type)) |k| k.kind else |_| .other;
                if (kind == .structure or kind == .@"union" or kind == .array) {
                    try t.out.writeAll(if (y.place == .optimized_out) "<optimized out>" else "...");
                    continue;
                }
            } else |_| {}
            try t.value(p, v.value, 40);
        };
    }

    fn value(t: *Tool, f: *const variables.Frame, v: variables.Error!variables.Value, elements: usize) !void {
        if (v) |x| {
            var p: variables.Printer = .{ .f = f, .w = t.out, .arena = t.arena.allocator(), .elements = elements };
            try p.value(x);
        } else |e| try t.out.writeAll(variables.explain(e));
    }

    fn backtrace(t: *Tool, rest: []const u8) !void {
        var max: usize = 1000;
        var full = false;
        var it = std.mem.tokenizeScalar(u8, rest, ' ');
        while (it.next()) |a| {
            if (std.mem.eql(u8, a, "full")) full = true else max = try t.count(a);
        }
        const x = try t.s.frames(std.math.maxInt(usize));
        for (0..@min(max, x.frames.len)) |i| {
            try t.frameLine(i, true);
            if (full) try t.locals(i, false, "        ");
        }
        if (x.frames.len > max) return t.out.print("({d} more)\n", .{x.frames.len - max});
        if (x.ended == .lost) try t.out.writeAll("(no way from here to the caller)\n");
    }

    fn locals(t: *Tool, i: usize, parameters_: bool, indent: []const u8) !void {
        const x = try t.s.frames(std.math.maxInt(usize));
        const f = x.frames[i];
        var found: std.ArrayList(variables.Variable) = .empty;
        const p = &x.physical[f.physical];
        try variables.list(p, f.level, t.arena.allocator(), &found);
        var any = false;
        for (found.items) |v| if (v.parameter == parameters_) {
            any = true;
            try t.out.print("{s}{f} = ", .{ indent, shown(v.name) });
            try t.value(p, v.value, 200);
            try t.out.writeByte('\n');
        };
        if (!any) try t.out.print("{s}No {s}.\n", .{ indent, if (parameters_) "arguments" else "locals" });
    }

    fn print(t: *Tool, rest: []const u8) !void {
        var s = rest;
        var in_hex = false;
        if (std.mem.startsWith(u8, s, "/x")) {
            in_hex = true;
            s = std.mem.trim(u8, s[2..], " ");
        }
        if (s.len == 0) return t.say("Print what?", .{});
        const f = try t.evaluate(s);
        const r = f[1];
        if (in_hex) {
            const n = try r.integer(f[0]);
            return t.out.print("0x{x}\n", .{@as(u64, @bitCast(n))});
        }
        switch (r) {
            .address => |v| try t.out.print("0x{x}", .{v.place.memory}),
            .number => |n| if (s[0] == '$') try t.out.print("0x{x}", .{@as(u64, @bitCast(n))}) else try t.out.print("{d}", .{n}),
            .value => |v| try t.value(f[0], v, 200),
        }
        try t.out.writeByte('\n');
    }

    fn assign(t: *Tool, rest: []const u8) !void {
        const l = t.live orelse return error.NoProcess;
        const i = std.mem.findScalar(u8, rest, '=') orelse return t.say("set PATH = NUMBER", .{});
        const f = try t.evaluate(std.mem.trim(u8, rest[0..i], " "));
        const to = switch (f[1]) {
            .value => |v| v,
            .number, .address => return error.NotAPointer,
        };
        const from = try t.evaluate(std.mem.trim(u8, rest[i + 1 ..], " "));
        const n = try from[1].integer(from[0]);
        const k = try variables.typeAt(f[0].d, to.type);
        if (to.place != .memory or to.bits != 0 or k.size == 0 or k.size > 8) return t.say("Only whole numbers in memory can be set.", .{});
        switch (k.kind) {
            .structure, .@"union", .array, .float, .none, .other, .function => return t.say("Only whole numbers in memory can be set.", .{}),
            else => {},
        }
        var b: [8]u8 = undefined;
        std.mem.writeInt(i64, &b, n, .little);
        try tracer.write(l.via, to.place.memory, b[0..@intCast(k.size)]);
        const selected = t.s.selected;
        const hidden = t.s.hidden;
        t.s.moved();
        t.s.selected = selected;
        t.s.hidden = hidden;
    }

    fn examine(t: *Tool, rest: []const u8) !void {
        var s = rest;
        var n: u64 = 1;
        var format: u8 = 'x';
        var size: u8 = 8;
        if (s.len > 0 and s[0] == '/') {
            const end = std.mem.findScalar(u8, s, ' ') orelse return t.say("x/COUNT FORMAT SIZE PATH", .{});
            var i: usize = 1;
            while (i < end and std.ascii.isDigit(s[i])) i += 1;
            if (i > 1) n = std.fmt.parseInt(u16, s[1..i], 10) catch return t.say("Too many.", .{});
            for (s[i..end]) |c| switch (c) {
                'x', 'd', 'u', 'c', 's' => format = c,
                'b' => size = 1,
                'h' => size = 2,
                'w' => size = 4,
                'g' => size = 8,
                else => return t.say("Formats are x d u c s, sizes b h w g.", .{}),
            };
            if (format == 'c') size = 1;
            s = std.mem.trim(u8, s[end..], " ");
        }
        const f = try t.evaluate(s);
        var a = try addressOf(f[0], f[1]);
        const w = t.out;
        const per_line: u64 = if (format == 's') 1 else 16 / @as(u64, size);
        for (0..@intCast(n)) |i| {
            if (i % per_line == 0) try w.print("{s}0x{x}:", .{ if (i > 0) "\n" else "", a });
            if (format == 's') {
                var c: [1]u8 = undefined;
                var string: std.ArrayList(u8) = .empty;
                while (string.items.len < 4096 and t.s.memory.read(a, &c)) {
                    a +%= 1;
                    if (c[0] == 0) break;
                    try string.append(t.arena.allocator(), c[0]);
                }
                try w.print(" \"{f}\"", .{shown(string.items)});
                continue;
            }
            const x = t.s.memory.int(a, size) orelse {
                try w.writeAll(" <cannot read memory>");
                break;
            };
            a +%= size;
            const shift: u6 = @intCast(64 - 8 * @as(u32, size));
            switch (format) {
                'd' => try w.print("\t{d}", .{@as(i64, @bitCast(x << shift)) >> shift}),
                'u' => try w.print("\t{d}", .{x}),
                'c' => if (x >= 0x20 and x < 0x7f) try w.print("\t{d} '{c}'", .{ x, @as(u8, @intCast(x)) }) else try w.print("\t{d}", .{x}),
                else => switch (size) {
                    1 => try w.print("\t0x{x:0>2}", .{x}),
                    2 => try w.print("\t0x{x:0>4}", .{x}),
                    4 => try w.print("\t0x{x:0>8}", .{x}),
                    else => try w.print("\t0x{x:0>16}", .{x}),
                },
            }
        }
        try w.writeByte('\n');
    }

    fn info(t: *Tool, rest: []const u8) !void {
        const w = t.out;
        const Name = enum { locals, args, registers, r, threads, breakpoints, b, files, sharedlibrary, frame, signal };
        switch (std.meta.stringToEnum(Name, rest) orelse return t.say("info locals, args, registers, threads, breakpoints, files, frame, signal", .{})) {
            .locals, .args => {
                const x = try t.s.frames(std.math.maxInt(usize));
                try t.locals(@min(t.s.selected, x.frames.len - 1), rest[0] == 'a', "");
            },
            .registers, .r => {
                const f = try t.s.scope();
                for (machine.registerNames(t.s.arch), 0..) |n, i| {
                    if (f[0].registers.get(i)) |v| try w.print("{s: <6} 0x{x: <18} {d}\n", .{ n, v, @as(i64, @bitCast(v)) }) else try w.print("{s: <6} <not known here>\n", .{n});
                }
            },
            .threads => {
                const old = t.s.current;
                const selected = t.s.selected;
                const hidden = t.s.hidden;
                for (t.s.threads.items, 0..) |x, i| {
                    try w.print("{s} {d: <3} {d: <8} ", .{ if (i == old) "*" else " ", i + 1, @as(u32, @bitCast(x.id)) });
                    t.s.moved();
                    t.s.current = i;
                    try t.frameLine(0, false);
                }
                t.s.moved();
                t.s.current = old;
                t.s.selected = selected;
                t.s.hidden = hidden;
            },
            .breakpoints, .b => {
                for (t.waiting.items) |x| try w.print("    {f}, when the program runs\n", .{shown(x.what)});
                const l = t.live orelse return;
                for (l.breakpoints.items) |x| {
                    try w.print("{d: <3} {f}{s}", .{ x.id, shown(x.what), if (x.enabled) "" else " (disabled)" });
                    for (x.addresses) |a| try w.print(" 0x{x}", .{a});
                    try w.print(", hit {d} time{s}\n", .{ x.hits, if (x.hits == 1) "" else "s" });
                }
            },
            .files, .sharedlibrary => for (t.s.modules.list.items) |m| {
                const s = t.s.modules.symbolizer(m);
                try w.print("0x{x:0>12} {f}{s}\n", .{ m.slide +% m.program.image.base(), shown(m.path), if (s == null or s.?.info == null) " (no debugging information)" else "" });
                if (t.core) |c| if (c.different(m)) try w.writeAll("               This is not the file that ran.\n");
            },
            .frame => {
                const x = try t.s.frames(std.math.maxInt(usize));
                const f = x.frames[@min(t.s.selected, x.frames.len - 1)];
                try w.print("pc 0x{x}, found by {s}\n", .{ x.pcs[f.physical], switch (f.how) {
                    .start => "the thread's registers",
                    .tables => "the unwind tables",
                    .frame_pointer => "the frame pointer",
                    .guess => "the return address",
                } });
                if (x.physical[f.physical].cfa) |a| try w.print("frame at 0x{x}\n", .{a});
            },
            .signal => {
                const c = t.core orelse return t.say("Only a core file has that.", .{});
                if (c.core.signal_info) |b| {
                    try zdbg.trace.signalInfo(w, b);
                    try w.writeByte('\n');
                } else if (c.core.threads.len > 0) {
                    try zdbg.trace_names.signal(w, c.core.threads[0].signal);
                    try w.writeByte('\n');
                }
            },
        }
    }

    fn source(t: *Tool, path: []const u8) !?[]const u8 {
        if (t.sources.get(path)) |x| return x;
        const arena = t.s.modules.arena.allocator();
        // The program names the file; what is too large for a source file is none.
        const own = try arena.dupe(u8, path);
        const data: ?[]const u8 = files.read(t.io, arena, own, 16 << 20, null) catch null;
        try t.sources.put(t.gpa, own, data);
        return data;
    }

    fn lineOf(data: []const u8, n: u32) ?[]const u8 {
        var it = std.mem.splitScalar(u8, data, '\n');
        var i: u32 = 1;
        while (it.next()) |l| : (i += 1) if (i == n) return l;
        return null;
    }

    fn sourceLine(t: *Tool) !void {
        const x = try t.s.frames(if (t.s.selected == 0) 1 else std.math.maxInt(usize));
        const l = x.frames[@min(t.s.selected, x.frames.len - 1)].location orelse return;
        const data = try t.source(try t.pathText(l.file orelse return)) orelse return;
        if (l.line == 0) return;
        try t.out.print("{d}\t{f}\n", .{ l.line, shown(lineOf(data, l.line) orelse return) });
    }

    fn listSource(t: *Tool, rest: []const u8) !void {
        const arena = t.arena.allocator();
        var path: []const u8 = undefined;
        var from: u32 = undefined;
        if (rest.len == 0 and t.listed != null) {
            path = t.listed.?.path;
            from = t.listed.?.line;
        } else {
            var l: zdbg.dwarf.Location = undefined;
            if (rest.len == 0 or std.ascii.isDigit(rest[0])) {
                l = (try t.s.frame()).location orelse return t.say("No source file here.", .{});
                if (rest.len > 0) l.line = try t.count(rest);
            } else {
                const places = try t.resolve(rest);
                if (places.len == 0) return t.say("No code there.", .{});
                const r = try t.s.modules.lookup(places[0], arena) orelse return t.say("No code there.", .{});
                if (r.locations.len == 0) return t.say("No source file there.", .{});
                l = r.locations[0];
            }
            path = try t.pathText(l.file orelse return t.say("No source file here.", .{}));
            from = l.line -| 5;
        }
        from = @max(from, 1);
        const data = try t.source(path) orelse return t.say("{f} cannot be read.", .{shown(path)});
        for (0..10) |i| {
            const n = from +| @as(u32, @intCast(i));
            try t.out.print("{d}\t{f}\n", .{ n, shown(lineOf(data, n) orelse break) });
        }
        t.listed = .{ .path = try t.s.modules.arena.allocator().dupe(u8, path), .line = from +| 10 };
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    var core: ?[]const u8 = null;
    var pid: ?tracer.Pid = null;
    var batch = false;
    var commands: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (a.len < 2 or a[0] != '-') break;
        const is = struct {
            fn is(x: []const u8, short: []const u8, long: []const u8) bool {
                return std.mem.eql(u8, x, short) or std.mem.eql(u8, x, long);
            }
        }.is;
        if (is(a, "-h", "--help")) {
            try Io.File.stdout().writeStreamingAll(io, usage);
            return 0;
        } else if (is(a, "-b", "--batch")) {
            batch = true;
        } else if (is(a, "-c", "--core") or is(a, "-p", "--pid") or is(a, "-e", "--command")) {
            i += 1;
            if (i == args.len) die("{s} needs a value", .{a});
            if (is(a, "-c", "--core")) {
                core = args[i];
            } else if (is(a, "-p", "--pid")) {
                pid = std.fmt.parseInt(tracer.Pid, args[i], 10) catch die("not a process: {f}", .{shown(args[i])});
                if (pid.? <= 0) die("not a process: {f}", .{shown(args[i])});
            } else try commands.append(arena, args[i]);
        } else die("unknown option: {f}", .{shown(a)});
    }
    if (i == args.len and core == null and pid == null) die("no program\n{s}", .{usage});

    var buffer: [16384]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);
    var s: Session = .init(init.gpa, io);
    defer s.deinit();
    var t: Tool = .{ .gpa = init.gpa, .io = io, .out = &stdout.interface, .s = &s, .envp = init.minimal.environ.block.slice.ptr, .arena = .init(init.gpa) };
    defer t.arena.deinit();
    defer t.waiting.deinit(init.gpa);
    defer t.sources.deinit(init.gpa);
    if (i < args.len) {
        t.program = args[i];
        const rest = try arena.alloc([]const u8, args.len - i - 1);
        for (rest, args[i + 1 ..]) |*x, a| x.* = a;
        t.arguments = rest;
    }
    if (core) |path| {
        const data = files.read(io, arena, path, files.file_max, null) catch |e| die("{f}: {s}", .{ shown(path), @errorName(e) });
        t.core = Session.CoreFile.open(&s, arena, data, t.program) catch |e| die("{f}: {s}", .{ shown(path), @errorName(e) });
        for (s.modules.list.items) |m| if (t.core.?.different(m)) try t.out.print("{f} is not the file that ran.\n", .{shown(m.path)});
        if (s.modules.skipped > 0) try t.out.print("{d} files are too large and were not read.\n", .{s.modules.skipped});
        try t.out.print("{f}: ", .{shown(t.core.?.core.arguments)});
        try t.execute("info signal");
        if (s.threads.items.len > 0) t.where() catch {};
    } else if (pid) |p| {
        tracer.attach(p, .{ .follow = true, .vfork_done = true, .kill = false }) catch |e| die("process {d}: {s}", .{ p, @errorName(e) });
        t.live = try Live.init(&s, p, false);
        t.live.?.attached(io) catch |e| die("process {d}: {s}", .{ p, @errorName(e) });
        t.loaded() catch |e| die("process {d}: {s}", .{ p, @errorName(e) });
        try t.where();
        interruptible();
    } else ignoreKeys();
    try t.out.flush();

    for (commands.items) |c| if (!t.quit) try t.execute(c);
    if (!batch) {
        var in_buffer: [65536]u8 = undefined;
        var stdin = Io.File.stdin().readerStreaming(io, &in_buffer);
        const terminal = Io.File.stdin().isTty(io) catch false;
        var last: []const u8 = "";
        while (!t.quit) {
            if (terminal) try t.out.writeAll("(zdbg) ");
            try t.out.flush();
            const line = (stdin.interface.takeDelimiter('\n') catch break) orelse break;
            // An empty line at a terminal repeats steps and lists.
            const repeats = for ([_][]const u8{ "s", "n", "step", "next", "si", "ni", "stepi", "nexti", "c", "continue", "l", "list", "up", "down" }) |x| {
                if (std.mem.eql(u8, last, x)) break true;
            } else false;
            const now = std.mem.trim(u8, line, " \t\r");
            if (now.len == 0 and terminal and repeats) {
                try t.execute(last);
                continue;
            }
            last = try arena.dupe(u8, now);
            try t.execute(now);
        }
    }
    if (t.live) |l| {
        if (l.started) l.kill() else l.detach();
        l.deinit();
    }
    try t.out.flush();
    return 0;
}

/// The program is in the foreground too, and gets the keys itself.
fn ignoreKeys() void {
    const act: std.os.linux.Sigaction = .{ .handler = .{ .handler = std.os.linux.SIG.IGN }, .mask = std.mem.zeroes(std.os.linux.sigset_t), .flags = 0 };
    _ = std.os.linux.sigaction(.INT, &act, null);
}

/// Without SA_RESTART, so that waiting ends.
fn interruptible() void {
    const act: std.os.linux.Sigaction = .{ .handler = .{ .handler = struct {
        fn handler(_: std.os.linux.SIG) callconv(.c) void {
            tracer.interrupted.store(true, .release);
        }
    }.handler }, .mask = std.mem.zeroes(std.os.linux.sigset_t), .flags = 0 };
    _ = std.os.linux.sigaction(.INT, &act, null);
}
