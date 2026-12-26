//! `zpkg-init`: the first process on a Zigix machine managed by zpkg. It links the generation the
//! loader started, finishes configuration, and becomes that generation's own bin/init. While an
//! update is on trial it leaves a process behind that restarts the machine unless somebody runs
//! `zpkg confirm` in time; the loader counts the attempts.

const std = @import("std");
const builtin = @import("builtin");
const zpkg = @import("zpkg");
const os = @import("os.zig");
const linux = std.os.linux;
const Io = std.Io;

const generation_init = "/" ++ zpkg.client.current_link ++ "/bin/init";
/// What the image came with, for generations that have no init and for when zpkg fails.
const base_init = "/bin/zinit.base";
const wait_file = "etc/zpkg/confirm-within";
const default_wait = 600;

/// Where the kernel finds this program.
const own_path = "/bin/zinit";

/// The entry point. Zigix starts the first process without the arguments and the auxiliary vector
/// that std's `_start` relies on: x86_64 gives an argc of 0 and no AT_PHDR, aarch64 a stack pointer
/// at the very end of the stack, with nothing written. `execve` gives all of it, so a bare start
/// executes this program once more.
export fn zpkg_init_start() callconv(.naked) noreturn {
    switch (builtin.cpu.arch) {
        .x86_64 => asm volatile (
            \\ testq $0xfff, %%rsp
            \\ jz 1f
            \\ cmpq $1, (%%rsp)
            \\ jne 1f
            \\ jmp _start
            \\1:
            \\ andq $-16, %%rsp
            \\ call zpkg_init_again
        ),
        .aarch64 => asm volatile (
            \\ mov x9, sp
            \\ tst x9, #0xfff
            \\ b.eq 1f
            \\ ldr x9, [sp]
            \\ cmp x9, #1
            \\ b.ne 1f
            \\ b _start
            \\1:
            \\ bl zpkg_init_again
        ),
        else => @compileError("no entry point for this architecture"),
    }
}

/// Runs before thread-local storage exists: system calls only.
export fn zpkg_init_again() callconv(.c) noreturn {
    @setRuntimeSafety(false);
    exec(own_path);
    exec(base_init);
    while (true) _ = linux.pause();
}

fn say(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("[zpkg] " ++ fmt ++ "\n", args);
}

pub fn main(init: std.process.Init) void {
    const a = init.arena.allocator();
    var trial = false;
    var wait: u64 = default_wait;
    if (Io.Dir.openDirAbsolute(init.io, "/", .{ .iterate = true })) |root| {
        var disk: os.OsFs = .{ .io = init.io, .root = root };
        var c = clientOn(a, &disk);
        if (c.loadState()) |s| {
            // Where nothing can be written nobody can confirm, nor can the loader count: restarting would never end.
            const stuck = readOnly(c.fs);
            trial = onTrial(s) and !stuck;
            if (stuck and onTrial(s)) say("the disk is read-only, so the update cannot be confirmed; it may need e2fsck", .{});
            if (c.fs.readFile(a, wait_file, 32) catch null) |text|
                wait = std.fmt.parseInt(u32, std.mem.trim(u8, text, " \r\n"), 10) catch default_wait;
            if (trial) watch(init.io, wait);
            if (c.activate()) |g| {
                say("generation {d}{s}", .{ g.number, if (trial) ", on trial" else "" });
                for (c.saved.items) |f| say("/{s} had been changed; that version is now /{s}", .{ f.path, f.copy });
                for (c.unsaved.items) |p| say("/{s} had been changed and stays: it could not be saved", .{p});
            } else |e| {
                say("cannot activate: {t}", .{e});
                if (trial) restart();
            }
        } else |e| if (e != error.NotSetUp) say("the state: {t}", .{e});
    } else |e| say("/: {t}", .{e});

    exec(generation_init);
    // An update that has an init that cannot be started is no good. One without is fine.
    if (trial and linux.errno(linux.access(generation_init, 0)) == .SUCCESS) {
        say("cannot start {s}", .{generation_init});
        restart();
    }
    exec(base_init);
    say("nothing to start", .{});
    if (trial) restart();
    while (true) _ = linux.pause();
}

fn clientOn(a: std.mem.Allocator, disk: *os.OsFs) zpkg.client.Client {
    return .{ .arena = a, .fs = disk.fs(), .now = 0, .config = .{ .arch = @tagName(builtin.cpu.arch) } };
}

fn onTrial(s: zpkg.state.State) bool {
    return s.status == .trial and s.booted == s.target.number;
}

fn readOnly(fs: zpkg.vfs.Fs) bool {
    for ([_][]const u8{ zpkg.state.path ++ ".0", zpkg.state.path ++ ".1" }) |path| {
        fs.close(fs.openWrite(path) catch |e| if (e == error.ReadOnly) return true else continue);
    }
    return false;
}

fn exec(path: [*:0]const u8) void {
    const argv = [_:null]?[*:0]const u8{path};
    const envp = [_:null]?[*:0]const u8{"PATH=/run/zpkg/current/bin:/bin"};
    _ = linux.execve(path, &argv, &envp);
}

fn restart() noreturn {
    say("restarting", .{});
    linux.sync();
    _ = linux.reboot(.MAGIC1, .MAGIC2, .RESTART, null);
    while (true) _ = linux.pause();
}

/// Forks; returns in the parent only.
fn watch(io: Io, seconds: u64) void {
    const pid = linux.fork();
    if (linux.errno(pid) != .SUCCESS) return say("no watchdog: {t}", .{linux.errno(pid)});
    if (pid != 0) return;
    _ = linux.setsid();
    var left: linux.timespec = .{ .sec = @intCast(seconds), .nsec = 0 };
    while (linux.errno(linux.nanosleep(&left, &left)) == .INTR) {}
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const root = Io.Dir.openDirAbsolute(io, "/", .{}) catch restart();
    var disk: os.OsFs = .{ .io = io, .root = root };
    var c = clientOn(arena.allocator(), &disk);
    const s = c.loadState() catch restart();
    if (onTrial(s) and !readOnly(c.fs)) {
        say("the update was not confirmed within {d} seconds", .{seconds});
        restart();
    }
    linux.exit(0);
}
