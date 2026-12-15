//! Drive the runtime through its C ABI for the conformance goldens: the
//! call shapes of `harness/ffi_driver.c`, from Zig, through the exported
//! functions of `libzig_agent.a`.
//!
//!   zig-agent-ffi-driver CONFIG.json PLAN EVENTS.jsonl TRIGGERS.log
//!
//! PLAN is one step per line: `send JSON`, `confirm JSON`, `steer TEXT`,
//! `steer_on SUB TEXT`, `cancel_on SUB`. `{SESSION_ID}` / `{ACTION_ID}`
//! expand to the last `session` id and the last `action_staged` /
//! `client_tool` id; `_` in SUB matches a space. Each blocking call prints
//! `rc <step> <code>`.

const std = @import("std");
const ffi = @import("zig_agent_ffi");
const os = ffi.za.os;
const Allocator = std.mem.Allocator;

const gpa = std.heap.smp_allocator;

var lock: std.atomic.Value(bool) = .init(false);
var events_fd: os.fd_t = -1;
var session_id: [256]u8 = undefined;
var session_len: usize = 0;
var action_id: [256]u8 = undefined;
var action_len: usize = 0;
var handle: ?*anyopaque = null;
var triggers_path: [:0]const u8 = "";

fn acquire() void {
    while (lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}
fn release() void {
    lock.store(false, .release);
}

fn grab(ev: []const u8, marker: []const u8, dst: *[256]u8, len: *usize) void {
    if (std.mem.indexOf(u8, ev, marker) == null) return;
    const key = "\"id\":\"";
    const k = (std.mem.indexOf(u8, ev, key) orelse return) + key.len;
    const end = std.mem.indexOfScalarPos(u8, ev, k, '"') orelse return;
    if (end - k >= dst.len) return;
    @memcpy(dst[0 .. end - k], ev[k..end]);
    len.* = end - k;
}

fn onEvent(_: ?*anyopaque, event_json: [*:0]const u8) callconv(.c) void {
    const ev = std.mem.span(event_json);
    acquire();
    defer release();
    os.writeAll(events_fd, ev) catch {};
    os.writeAll(events_fd, "\n") catch {};
    grab(ev, "\"type\":\"session\"", &session_id, &session_len);
    grab(ev, "\"type\":\"action_staged\"", &action_id, &action_len);
    grab(ev, "\"type\":\"client_tool\"", &action_id, &action_len);
}

fn expand(ar: Allocator, in: []const u8) ![:0]u8 {
    acquire();
    defer release();
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < in.len) {
        if (std.mem.startsWith(u8, in[i..], "{SESSION_ID}")) {
            try out.appendSlice(ar, session_id[0..session_len]);
            i += 12;
        } else if (std.mem.startsWith(u8, in[i..], "{ACTION_ID}")) {
            try out.appendSlice(ar, action_id[0..action_len]);
            i += 11;
        } else {
            try out.append(ar, in[i]);
            i += 1;
        }
    }
    return out.toOwnedSliceSentinel(ar, 0);
}

fn triggerSeen(sub: []const u8) bool {
    const text = os.readFile(gpa, triggers_path, 16 << 20) catch return false;
    defer gpa.free(text);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        var buf: [1024]u8 = undefined;
        const n = @min(line.len, buf.len);
        for (line[0..n], 0..) |c, j| buf[j] = if (c == ' ') '_' else c;
        if (std.mem.indexOf(u8, buf[0..n], sub) != null) return true;
    }
    return false;
}

const Armed = struct { sub: []const u8, text: ?[]const u8 };

fn watch(a: Armed) void {
    var i: usize = 0;
    while (i < 6000 and !triggerSeen(a.sub)) : (i += 1) os.sleepMs(10);
    if (a.text) |t| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const z = expand(arena.allocator(), t) catch return;
        ffi.agent_steer(handle, z.ptr);
    } else ffi.agent_cancel(handle);
}

fn die(msg: []const u8) noreturn {
    os.writeAll(2, msg) catch {};
    os.exitNow(2);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    const ar = arena.allocator();
    var args: std.ArrayList([:0]const u8) = .empty;
    var it = std.process.Args.Iterator.init(init.args);
    while (it.next()) |a| args.append(ar, a) catch return 2;
    if (args.items.len != 5) die("usage: zig-agent-ffi-driver CONFIG.json PLAN EVENTS.jsonl TRIGGERS.log\n");
    const config = os.readFile(ar, args.items[1], 16 << 20) catch die("cannot read the config\n");
    events_fd = os.openat(os.AT_FDCWD, args.items[3], .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o644) catch die("cannot open the events file\n");
    triggers_path = args.items[4];
    const config_z = ar.dupeSentinel(u8, config, 0) catch return 2;
    handle = ffi.agent_create(config_z.ptr, onEvent, null);
    if (handle == null) {
        const e = ffi.agent_last_error();
        const msg = std.fmt.allocPrint(ar, "agent_create failed: {s}\n", .{if (e) |p| std.mem.span(p) else "?"}) catch "agent_create failed\n";
        die(msg);
    }
    const plan = os.readFile(ar, args.items[2], 1 << 20) catch die("cannot read the plan\n");
    var threads: std.ArrayList(std.Thread) = .empty;
    var step: usize = 0;
    var lines = std.mem.splitScalar(u8, plan, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        step += 1;
        const sp = std.mem.indexOfScalar(u8, line, ' ');
        const verb = line[0 .. sp orelse line.len];
        const arg = if (sp) |s| line[s + 1 ..] else "";
        if (std.mem.eql(u8, verb, "send") or std.mem.eql(u8, verb, "confirm")) {
            const j = expand(ar, arg) catch return 2;
            const rc = if (std.mem.eql(u8, verb, "send")) ffi.agent_send(handle, j.ptr) else ffi.agent_confirm(handle, j.ptr);
            const out = std.fmt.allocPrint(ar, "rc {d} {s} {d}\n", .{ step, verb, rc }) catch return 2;
            os.writeAll(1, out) catch {};
            if (rc != 0) {
                const e = ffi.agent_last_error();
                const msg = std.fmt.allocPrint(ar, "step {d} {s}: rc {d}: {s}\n", .{ step, verb, rc, if (e) |p| std.mem.span(p) else "" }) catch "";
                os.writeAll(2, msg) catch {};
                ffi.agent_free_string(e);
            }
        } else if (std.mem.eql(u8, verb, "steer")) {
            const t = expand(ar, arg) catch return 2;
            ffi.agent_steer(handle, t.ptr);
        } else if (std.mem.eql(u8, verb, "steer_on")) {
            const s2 = std.mem.indexOfScalar(u8, arg, ' ') orelse die("steer_on needs SUB TEXT\n");
            const th = std.Thread.spawn(.{}, watch, .{Armed{ .sub = arg[0..s2], .text = arg[s2 + 1 ..] }}) catch die("thread spawn failed\n");
            threads.append(ar, th) catch return 2;
        } else if (std.mem.eql(u8, verb, "cancel_on")) {
            const th = std.Thread.spawn(.{}, watch, .{Armed{ .sub = arg, .text = null }}) catch die("thread spawn failed\n");
            threads.append(ar, th) catch return 2;
        } else die(std.fmt.allocPrint(ar, "unknown step: {s}\n", .{verb}) catch "unknown step\n");
    }
    for (threads.items) |th| th.detach();
    ffi.agent_destroy(handle);
    os.close(events_fd);
    return 0;
}
