//! A process under the debugger: breakpoints, going on and stopping. All threads stop when
//! one does, and breakpoints are in the code only while the program runs, so that its memory
//! reads as the program sees it.

const std = @import("std");
const zdbg = @import("zdbg");
const machine = zdbg.machine;
const tracer = @import("tracer.zig");
const Session = @import("Session.zig");
const Allocator = std.mem.Allocator;
const Pid = tracer.Pid;
const Live = @This();

gpa: Allocator,
s: *Session,
/// The process, that is, its first thread.
pid: Pid,
/// The thread through which the memory is reached: the first one may end before the others.
via: Pid,
started: bool,
threads: std.AutoArrayHashMapUnmanaged(Pid, Thread) = .empty,
breakpoints: std.ArrayList(Breakpoint) = .empty,
/// Addresses of all enabled breakpoints, and what the code has there.
inserted: std.AutoArrayHashMapUnmanaged(u64, [trap.len]u8) = .empty,
/// Where to stop once, for the debugger's own purposes.
internal: ?u64 = null,
next_id: u32 = 1,
/// Signals of threads that stopped at the same moment as another one.
held: std.ArrayList(tracer.Event) = .empty,
/// How many children of vfork use the memory.
shared: u32 = 0,
/// New processes and threads whose first stop came before the news of them.
early: std.AutoArrayHashMapUnmanaged(Pid, void) = .empty,

const Thread = struct {
    running: bool = false,
    /// To be delivered when it goes on.
    signal: u32 = 0,
    /// The user has seen the breakpoint at this address.
    passed: ?u64 = null,
};

pub const Breakpoint = struct {
    id: u32,
    /// As the user wrote it: looked for again when libraries are loaded.
    what: []const u8,
    addresses: []const u64 = &.{},
    enabled: bool = true,
    temporary: bool = false,
    hits: u32 = 0,
};

pub const Stop = union(enum) {
    breakpoint: u32,
    /// The debugger's own breakpoint, or the end of a step.
    done,
    signal: struct { number: u32, info: [128]u8 },
    exec,
    interrupted,
    exited: u8,
    killed: struct { signal: u32, core: bool },
};

const Error = tracer.Error || Allocator.Error || error{NoProcess};

const trap: []const u8 = if (tracer.native == .aarch64) "\x00\x00\x20\xd4" else "\xcc";

/// How far the program counter is behind a trap: the x86 instruction has been executed, the
/// AArch64 one has not.
const trap_past: u64 = if (tracer.native == .x86_64) 1 else 0;

/// Children are only followed to take the breakpoints out of them.
pub const options: tracer.Options = .{ .follow = true, .vfork_done = true };

pub fn init(s: *Session, pid: Pid, started: bool) Allocator.Error!*Live {
    const l = try s.gpa.create(Live);
    l.* = .{ .gpa = s.gpa, .s = s, .pid = pid, .via = pid, .started = started };
    try l.threads.put(l.gpa, pid, .{ .running = true });
    s.arch = tracer.native;
    s.memory = tracer.memory(&l.via);
    return l;
}

pub fn deinit(l: *Live) void {
    for (l.breakpoints.items) |b| l.free(b);
    l.breakpoints.deinit(l.gpa);
    l.threads.deinit(l.gpa);
    l.inserted.deinit(l.gpa);
    l.held.deinit(l.gpa);
    l.early.deinit(l.gpa);
    l.s.memory = Session.nothing;
    l.gpa.destroy(l);
}

fn free(l: *Live, b: Breakpoint) void {
    l.gpa.free(b.what);
    l.gpa.free(b.addresses);
}

/// The thread the user looks at.
fn current(l: *Live) Pid {
    return if (l.s.thread()) |t| t.id else l.pid;
}

fn insert(l: *Live) Error!void {
    if (l.shared > 0) return;
    for (l.breakpoints.items) |b| if (b.enabled) for (b.addresses) |a| try l.place(a);
    if (l.internal) |a| try l.place(a);
}

fn place(l: *Live, a: u64) Error!void {
    if (l.inserted.contains(a)) return;
    var old: [trap.len]u8 = undefined;
    if (!l.s.memory.read(a, &old)) return;
    try l.inserted.put(l.gpa, a, old);
    errdefer _ = l.inserted.swapRemove(a);
    try tracer.write(l.via, a, trap);
}

fn remove(l: *Live) void {
    for (l.inserted.keys(), l.inserted.values()) |a, *old| tracer.write(l.via, a, old) catch {};
    l.inserted.clearRetainingCapacity();
}

/// Stops all threads. What they report meanwhile is kept, but for new threads and
/// processes: those have to be dealt with while it is known which traps are in the code.
fn stopAll(l: *Live) Error!void {
    for (l.threads.keys(), l.threads.values()) |p, t| if (t.running) tracer.interrupt(p) catch {};
    var i: usize = 0;
    while (i < l.threads.count()) {
        const p = l.threads.keys()[i];
        if (!l.threads.values()[i].running) {
            i += 1;
            continue;
        }
        const e = l.next(p) catch |e| switch (e) {
            error.Interrupted => continue,
            else => |x| return x,
        } orelse {
            _ = l.threads.swapRemove(p);
            continue;
        };
        l.threads.values()[i].running = false;
        switch (e.what) {
            .stopped, .group_stop => if (l.trapped(p)) {
                // The next thing it reports, before it runs.
                tracer.go(p, .cont, 0) catch |x| if (x != error.Gone) return x;
                l.threads.values()[i].running = true;
                continue;
            },
            .exited, .killed => {
                _ = l.threads.swapRemove(p);
                if (p == l.pid) try l.held.append(l.gpa, e);
                continue;
            },
            .signal => |x| if (try l.atBreakpoint(p, x.number)) |_| {
                // It has not run yet: it stops there again when the threads go on.
            } else try l.held.append(l.gpa, e),
            .child => |c| try l.born(c),
            .exec => {
                // The traps are gone with the old program.
                l.inserted.clearRetainingCapacity();
                try l.held.append(l.gpa, e);
            },
            else => try l.held.append(l.gpa, e),
        }
        // A thread that something new came from is looked at when all go on.
        i += 1;
    }
    l.choose();
    i = 0;
    while (i < l.held.items.len) switch (l.held.items[i].what) {
        .vfork => |c| {
            _ = l.held.orderedRemove(i);
            try l.share(c);
        },
        else => i += 1,
    };
    // Whoever started these is gone.
    while (l.early.count() > 0) {
        const c = l.early.keys()[0];
        try l.born(c);
        _ = l.early.swapRemove(c);
    }
}

/// Another thread for the memory, when the one so far is gone.
fn choose(l: *Live) void {
    if (l.threads.count() > 0 and !l.threads.contains(l.via)) l.via = l.threads.keys()[0];
}

/// The next event of a thread. The first one of a process is not reported when it ends
/// before the others.
fn next(l: *Live, p: Pid) !?tracer.Event {
    if (p != l.pid or l.threads.count() == 1) return tracer.wait(p, false);
    while (true) {
        if (try tracer.wait(p, true)) |e| return e;
        if (ended(p)) return null;
        const pause: std.os.linux.timespec = .{ .sec = 0, .nsec = 50_000 };
        _ = std.os.linux.nanosleep(&pause, null);
    }
}

/// Whether a thread is gone or a zombie.
fn ended(p: Pid) bool {
    var b: [512]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&b, "/proc/{d}/stat", .{@as(u32, @bitCast(p))}, 0) catch return false;
    const f = std.posix.openatZ(std.posix.AT.FDCWD, path, .{ .CLOEXEC = true }, 0) catch return true;
    defer _ = std.os.linux.close(f);
    const n = std.posix.read(f, &b) catch return true;
    // The state is behind the name, which can have any character.
    const at = std.mem.findScalarLast(u8, b[0..n], ')') orelse return false;
    return at + 2 < n and (b[at + 2] == 'Z' or b[at + 2] == 'X');
}

/// Whether a stopped thread has executed a trap that is not reported yet.
fn trapped(l: *Live, p: Pid) bool {
    if (l.inserted.count() == 0) return false;
    const raw = tracer.rawRegisters(p) catch return false;
    return l.inserted.contains(raw.registers().pc() -% trap_past) and tracer.trapWaits(p);
}

/// The breakpoint a thread ran into. Its program counter is put back to it.
fn atBreakpoint(l: *Live, p: Pid, signal: u32) Error!?u64 {
    if (signal != 5) return null;
    var raw = tracer.rawRegisters(p) catch return null;
    const a = raw.registers().pc() -% trap_past;
    if (!l.inserted.contains(a)) return null;
    raw.setPc(a);
    tracer.setRegisters(p, &raw) catch |e| if (e != error.Gone) return e;
    return a;
}

/// Reads the threads' registers for the session and makes `p` the current one.
fn publish(l: *Live, p: Pid) !void {
    l.choose();
    l.remove();
    l.s.moved();
    l.s.threads.clearRetainingCapacity();
    l.s.current = 0;
    for (l.threads.keys()) |id| {
        const raw = tracer.rawRegisters(id) catch continue;
        if (id == p) l.s.current = l.s.threads.items.len;
        try l.s.threads.append(l.gpa, .{ .id = id, .registers = raw.registers(), .vectors = tracer.vectors(id), .thread_pointer = tracer.threadPointer(id, &raw) });
    }
}

/// Signals that programs use all the time and that nobody wants to stop for.
fn quiet(signal: u32) bool {
    return switch (signal) {
        14, 17, 23, 26, 27, 28, 29, 32, 33 => true,
        else => false,
    };
}

/// What an event means: a stop, or null when the program just goes on. The thread that it
/// came from is stopped.
fn consider(l: *Live, e: tracer.Event) !?Stop {
    if (e.pid != l.pid and !l.threads.contains(e.pid)) switch (e.what) {
        .exited, .killed => {
            _ = l.early.swapRemove(e.pid);
            return null;
        },
        .exec => {},
        else => {
            try l.early.put(l.gpa, e.pid, {});
            return null;
        },
    };
    const known = try l.threads.getOrPut(l.gpa, e.pid);
    if (!known.found_existing) known.value_ptr.* = .{};
    const t = known.value_ptr;
    t.running = false;
    switch (e.what) {
        .stopped, .enter, .leave => {},
        .group_stop => {
            tracer.go(e.pid, .listen, 0) catch {};
            t.running = true;
        },
        .child => |p| try l.born(p),
        .vfork => {
            // The traps can only be taken out when nobody runs into them.
            try l.held.append(l.gpa, e);
            try l.stopAll();
        },
        .vfork_done => l.shared -|= 1,
        .exec => |former| {
            if (former != e.pid) _ = l.threads.swapRemove(former);
            l.inserted.clearRetainingCapacity();
            l.shared = 0;
            for (l.breakpoints.items) |*b| {
                l.gpa.free(b.addresses);
                b.addresses = &.{};
            }
            return .exec;
        },
        .exited, .killed => {
            _ = l.threads.swapRemove(e.pid);
            if (e.pid != l.pid) return null;
            return switch (e.what) {
                .exited => |c| .{ .exited = c },
                .killed => |k| .{ .killed = .{ .signal = k.signal, .core = k.core } },
                else => unreachable,
            };
        },
        .signal => |x| {
            if (try l.atBreakpoint(e.pid, x.number)) |a| {
                if (l.internal == a) return .done;
                for (l.breakpoints.items) |*b| if (b.enabled) for (b.addresses) |y| if (y == a) {
                    b.hits += 1;
                    t.passed = a;
                    return .{ .breakpoint = b.id };
                };
                return null;
            }
            t.signal = if (x.number == 5) 0 else x.number;
            if (quiet(x.number)) return null;
            return .{ .signal = .{ .number = x.number, .info = x.info } };
        },
    }
    return null;
}

/// A new thread, or a process that has a copy of the memory with all traps.
fn born(l: *Live, p: Pid) Error!void {
    if (!sameProcess(l.pid, p)) return l.letGo(p, true);
    const c = try l.threads.getOrPut(l.gpa, p);
    // It reports a stop of its own.
    if (!c.found_existing) c.value_ptr.* = .{ .running = !l.early.swapRemove(p) };
}

/// A child of vfork: no traps as long as it uses the memory. All threads are stopped.
fn share(l: *Live, p: Pid) Error!void {
    l.remove();
    l.shared += 1;
    try l.letGo(p, false);
}

/// Another process: without breakpoints, and on its own. It is in the stop at its start, or
/// will be.
fn letGo(l: *Live, p: Pid, own_memory: bool) Error!void {
    if (!l.early.swapRemove(p)) {
        var again = false;
        defer if (again) tracer.interrupted.store(true, .release);
        while (true) {
            const e = tracer.wait(p, false) catch |e| switch (e) {
                error.Interrupted => {
                    again = true;
                    continue;
                },
                else => |x| return x,
            } orelse return;
            if (e.what == .exited or e.what == .killed) return;
            break;
        }
    }
    if (own_memory) for (l.inserted.keys(), l.inserted.values()) |a, *old| tracer.write(p, a, old) catch {};
    tracer.detach(p, 0) catch {};
}

fn sameProcess(pid: Pid, thread: Pid) bool {
    var b: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&b, "/proc/{d}/task/{d}", .{ @as(u32, @bitCast(pid)), @as(u32, @bitCast(thread)) }, 0) catch return false;
    return std.os.linux.access(path, 0) == 0;
}

/// Lets all threads run until something happens.
pub fn run(l: *Live) !Stop {
    tracer.interrupted.store(false, .release);
    // Over the breakpoint that it stands on, alone.
    const p = l.current();
    if (l.threads.getPtr(p)) |t| if (t.passed) |a| {
        t.passed = null;
        const pc: ?u64 = if (tracer.rawRegisters(p)) |raw| raw.registers().pc() else |_| null;
        if (pc == a and l.isBreakpoint(a)) {
            const stop = try l.alone(p);
            if (stop != .done) return stop;
        }
    };
    while (true) {
        const e = if (l.held.items.len > 0) l.held.orderedRemove(0) else e: {
            try l.insert();
            for (l.threads.keys(), l.threads.values()) |id, *t| if (!t.running) {
                tracer.go(id, .cont, t.signal) catch |e| if (e != error.Gone) return e;
                t.signal = 0;
                t.running = true;
            };
            break :e tracer.wait(-1, false) catch |e| switch (e) {
                error.Interrupted => {
                    try l.stopAll();
                    try l.publish(p);
                    return .interrupted;
                },
                else => |x| return x,
            } orelse return error.NoProcess;
        };
        if (try l.consider(e)) |stop| {
            try l.settle(stop, e.pid);
            return stop;
        }
    }
}

fn settle(l: *Live, stop: Stop, p: Pid) !void {
    if (stop == .exited or stop == .killed) {
        l.strays();
        l.s.moved();
        l.s.threads.clearRetainingCapacity();
        return;
    }
    try l.stopAll();
    try l.publish(p);
}

pub fn isBreakpoint(l: *const Live, a: u64) bool {
    for (l.breakpoints.items) |b| if (b.enabled) for (b.addresses) |x| if (x == a) return true;
    return false;
}

/// Before a sequence with an exclusive load and store, puts traps where it is left.
fn throughExclusive(l: *Live, p: Pid) Error!bool {
    if (tracer.native != .aarch64 or l.shared > 0) return false;
    const raw = tracer.rawRegisters(p) catch return false;
    var b: [4]u64 = undefined;
    const ends = machine.exclusiveEnds(l.s.memory, raw.registers().pc(), &b) orelse return false;
    errdefer l.remove();
    for (ends) |a| try l.place(a);
    return l.inserted.count() > 0;
}

/// One instruction of one thread, or one exclusive sequence, while the others wait. `.done` unless something happened.
fn one(l: *Live, p: Pid) !Stop {
    const t = l.threads.getPtr(p) orelse return error.NoProcess;
    // A signal is delivered first: the step ends at the first instruction of its handler.
    const signal = t.signal;
    t.signal = 0;
    const how: tracer.How = if (signal == 0 and try l.throughExclusive(p)) .cont else .step;
    defer if (how == .cont) l.remove();
    // Its end is still reported when it is gone.
    tracer.go(p, how, signal) catch |x| if (x != error.Gone) return x;
    while (true) {
        const e = tracer.wait(p, false) catch |e| switch (e) {
            error.Interrupted => continue,
            else => |x| return x,
        } orelse return error.NoProcess;
        switch (e.what) {
            .signal => |x| if (x.number == 5) return .done,
            .stopped => {
                try tracer.go(p, how, 0);
                continue;
            },
            else => {},
        }
        if (try l.consider(e)) |stop| {
            if (stop == .exited or stop == .killed) l.s.threads.clearRetainingCapacity();
            return stop;
        }
        const again = l.threads.getPtr(p) orelse return error.NoProcess;
        const s = again.signal;
        again.signal = 0;
        tracer.go(p, how, s) catch |x| if (x != error.Gone) return x;
    }
}

/// On the way to somewhere else: what happened is only looked at when it is a stop.
fn alone(l: *Live, p: Pid) !Stop {
    const stop = try l.one(p);
    if (stop != .done) try l.settle(stop, p);
    return stop;
}

/// One instruction of the current thread.
pub fn step(l: *Live) !Stop {
    const p = l.current();
    const stop = try l.one(p);
    if (l.threads.getPtr(p)) |t| t.passed = null;
    if (stop == .exited or stop == .killed) l.s.moved() else try l.publish(p);
    return stop;
}

/// Runs until the current thread is at `a` with its stack at `sp` or above, or until
/// something else happens. A deeper call of the same function gets there earlier.
pub fn runTo(l: *Live, a: u64, sp: u64) !Stop {
    const p = l.current();
    const before = l.internal;
    l.internal = a;
    defer l.internal = before;
    while (true) {
        const stop = try l.run();
        if (stop != .done) return stop;
        const t = l.s.thread() orelse return error.NoProcess;
        if (t.id == p and t.registers.sp() >= sp) return .done;
        // Another thread, or another call: over it, and on.
        const id = t.id;
        const x = try l.alone(id);
        if (x != .done) return x;
        for (l.s.threads.items, 0..) |y, i| if (y.id == p) {
            l.s.current = i;
        };
    }
}

/// Like `runTo`, but also stops at `internal`, wherever the stack is.
pub fn runToEither(l: *Live, back: u64, sp: u64) !Stop {
    const there = l.internal.?;
    const p = l.current();
    const id = l.next_id;
    // The second place is a breakpoint that nobody sees.
    const b = try l.addBreakpoint("", true);
    b.addresses = try l.gpa.dupe(u64, &.{back});
    defer _ = l.deleteBreakpoint(id);
    while (true) {
        const stop = try l.run();
        const mine = stop == .breakpoint and stop.breakpoint == id;
        if (stop != .done and !mine) return stop;
        const t = l.s.thread() orelse return error.NoProcess;
        if (t.id == p and (t.registers.pc() == there or t.registers.sp() >= sp)) return .done;
        const x = try l.alone(t.id);
        if (x != .done) return x;
    }
}

/// A step ended on a breakpoint: that counts as running into it.
pub fn arrive(l: *Live, a: u64) Stop {
    if (l.threads.getPtr(l.current())) |t| t.passed = a;
    for (l.breakpoints.items) |*b| if (b.enabled) for (b.addresses) |x| if (x == a) {
        b.hits += 1;
        return .{ .breakpoint = b.id };
    };
    return .done;
}

/// Waits for the first stop after `tracer.attach`, and attaches to the other threads.
pub fn attached(l: *Live, io: std.Io) !void {
    var name: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&name, "/proc/{d}/task", .{@as(u32, @bitCast(l.pid))});
    var found = true;
    while (found) {
        found = false;
        var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            const id = std.fmt.parseInt(Pid, e.name, 10) catch continue;
            if (l.threads.contains(id)) continue;
            tracer.attach(id, .{ .follow = true, .vfork_done = true, .kill = false }) catch continue;
            try l.threads.put(l.gpa, id, .{ .running = true });
            found = true;
        }
    }
    try l.stopAll();
    try l.publish(l.pid);
}

/// Children whose parent was killed before it could report them.
fn strays(l: *Live) void {
    while (tracer.wait(-1, true) catch null) |e| if (e.what == .stopped) l.early.put(l.gpa, e.pid, {}) catch {};
    while (l.early.count() > 0) l.letGo(l.early.keys()[0], true) catch {};
}

pub fn kill(l: *Live) void {
    _ = std.os.linux.kill(l.pid, .KILL);
    while (true) {
        const e = (tracer.wait(-1, false) catch |e| if (e == error.Interrupted) continue else return) orelse return;
        if (e.pid == l.pid and (e.what == .exited or e.what == .killed)) return;
    }
}

/// Every thread gets the signals that it has not had yet.
pub fn detach(l: *Live) void {
    l.stopAll() catch {};
    l.remove();
    for (l.held.items) |e| switch (e.what) {
        .signal => |x| if (x.number != 5) if (l.threads.getPtr(e.pid)) |t| {
            t.signal = x.number;
        },
        else => {},
    };
    l.held.clearRetainingCapacity();
    for (l.threads.keys(), l.threads.values()) |p, t| tracer.detach(p, t.signal) catch {};
}

pub fn addBreakpoint(l: *Live, what: []const u8, temporary: bool) !*Breakpoint {
    try l.breakpoints.append(l.gpa, .{ .id = l.next_id, .what = try l.gpa.dupe(u8, what), .temporary = temporary });
    l.next_id += 1;
    return &l.breakpoints.items[l.breakpoints.items.len - 1];
}

pub fn deleteBreakpoint(l: *Live, id: u32) bool {
    for (l.breakpoints.items, 0..) |b, i| if (b.id == id) {
        l.free(l.breakpoints.orderedRemove(i));
        return true;
    };
    return false;
}
