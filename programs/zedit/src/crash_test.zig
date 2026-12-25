//! Kills a program at every system call it makes while it saves, on the real file system.
//!
//!     crash_test CHILD
//!
//! `crash_child` runs under ptrace and is killed at the entry of system call N, so that the
//! call never happens, for every N until it finishes by itself. Then the files are looked at
//! the way the editor would at its next start. Three cases: a plain file, a symbolic link, and
//! a file with two hard links, which is written in place. This is a crash of the program;
//! `save_test.zig` covers the power going.

const std = @import("std");
const core = @import("core.zig");
const os = @import("os.zig");
const linux = std.os.linux;
const PTRACE = linux.PTRACE;

const old_text = "old text, line one\nline two\n";
const new_text = "NEW " ++ old_text;
const more_text = "MORE " ++ new_text;

const Case = enum { plain, link, hard_link };

fn must(rc: usize) !usize {
    if (linux.errno(rc) != .SUCCESS) {
        std.debug.print("system call failed: {t}\n", .{linux.errno(rc)});
        return error.SystemCall;
    }
    return rc;
}

pub fn main(init: std.process.Init.Minimal) !void {
    var args = init.args.iterate();
    _ = args.next();
    const child = args.next() orelse return error.Usage;
    var dir_buf: [256]u8 = undefined;
    const tmp = init.environ.getPosix("TMPDIR") orelse "/tmp";
    const dir = try std.fmt.bufPrint(&dir_buf, "{s}/zedit-crash-{d}", .{ tmp, linux.getpid() });
    try os.mkdir(dir, 0o700);
    var total: usize = 0;
    for (std.enums.values(Case)) |case| {
        var n: usize = 0;
        while (!try once(child, dir, case, n)) n += 1;
        std.debug.print("{t}: killed at each of {d} system calls, nothing lost\n", .{ case, n });
        if (n < 20) return error.TooFewCrashPoints;
        total += n;
    }
    std.debug.print("{d} kills\n", .{total});
    var z: [256:0]u8 = @splat(0);
    @memcpy(z[0..dir.len], dir);
    _ = linux.unlinkat(linux.AT.FDCWD, &z, linux.AT.REMOVEDIR);
}

/// One run, killed at call `n`; true when it finished before getting that far.
fn once(child: [:0]const u8, dir: []const u8, case: Case, n: usize) !bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = os.fs();
    // A directory of its own for every run: nothing needs deleting between them.
    const base = try std.fmt.allocPrintSentinel(a, "{s}/{t}-{d}", .{ dir, case, n }, 0);
    try os.mkdir(base, 0o700);
    const state = try std.fmt.allocPrintSentinel(a, "{s}/state", .{base}, 0);
    try os.mkdir(state, 0o700);
    const real = try std.fmt.allocPrintSentinel(a, "{s}/real", .{base}, 0);
    const h = try f.open(real, .create_new, 0o600);
    try f.writeAll(h, 0, old_text);
    try f.chmod(h, 0o640);
    try f.close(h);
    const path = if (case == .plain) real else try std.fmt.allocPrintSentinel(a, "{s}/name", .{base}, 0);
    switch (case) {
        .plain => {},
        .link => _ = try must(linux.symlinkat("real", linux.AT.FDCWD, path)),
        .hard_link => _ = try must(linux.linkat(linux.AT.FDCWD, real, linux.AT.FDCWD, path, 0)),
    }

    var pipe: [2]i32 = undefined;
    _ = try must(linux.pipe2(&pipe, .{}));
    const fd_arg = try std.fmt.allocPrintSentinel(a, "{d}", .{pipe[1]}, 0);
    const argv = [_:null]?[*:0]const u8{ child, path, state, fd_arg };
    const envp = [_:null]?[*:0]const u8{};
    const pid: linux.pid_t = @intCast(try must(linux.fork()));
    if (pid == 0) {
        _ = linux.ptrace(PTRACE.TRACEME, 0, 0, 0, 0);
        _ = linux.execve(child, &argv, &envp);
        linux.exit_group(127);
    }
    _ = linux.close(pipe[1]);
    const finished = try trace(pid, n);

    var said_buf: [16]u8 = undefined;
    var said: []const u8 = said_buf[0..0];
    while (true) {
        const k = try must(linux.read(pipe[0], said_buf[said.len..].ptr, said_buf.len - said.len));
        if (k == 0) break;
        said = said_buf[0 .. said.len + k];
    }
    _ = linux.close(pipe[0]);
    if (finished and !std.mem.eql(u8, said, if (case == .hard_link) "oriR" else "orsR")) {
        std.debug.print("{t}: finished, saying {s}\n", .{ case, said });
        return error.WrongEnd;
    }
    errdefer std.debug.print("{t}: killed at call {d}, after \"{s}\", in {s}\n", .{ case, n, said, base });

    // The next start.
    const now = try f.open(path, .read, 0);
    const on_disk = try f.readAll(a, now, 1 << 20);
    const st = try f.statHandle(now);
    try f.close(now);
    if (st.mode != 0o640) return error.ModeChanged;
    const is_old = std.mem.eql(u8, on_disk, old_text);
    const is_new = std.mem.eql(u8, on_disk, new_text);
    if (!is_old and !is_new and case != .hard_link) return error.FileDamaged;
    if (case == .link) {
        var buf: [64]u8 = undefined;
        if (!std.mem.eql(u8, try f.readLink(path, &buf), "real")) return error.LinkReplaced;
    }
    var d = try core.Document.init(a, 1);
    try d.appendCopy(on_disk);
    var j = try core.journal.Journal.init(a, f, state, path, core.journal.Journal.keyFor(path));
    var have = on_disk;
    if (try j.recover(&d, core.save.hashText(&d.text), 1)) |*found| {
        if (found.how == .lost_base) return error.BaseLost;
        have = try found.doc.?.text.dupeRange(a, 0, found.doc.?.len());
    }
    const need: usize = if (std.mem.indexOfScalar(u8, said, 'R') != null) 2 else @intFromBool(std.mem.indexOfScalar(u8, said, 'r') != null);
    const got: usize = for ([_][]const u8{ old_text, new_text, more_text }, 0..) |t, i| {
        if (std.mem.eql(u8, have, t)) break i;
    } else return error.TextDamaged;
    if (got < need) return error.TextLost;
    j.discardFound();
    j.deinit();
    // Tidy up; what cannot be removed is a few bytes in the temporary directory.
    for ([_][]const u8{ state, base }) |where| {
        for (try os.list(a, where, "", 64)) |name| f.unlink(try std.fmt.allocPrint(a, "{s}/{s}", .{ where, name })) catch {};
        _ = linux.unlinkat(linux.AT.FDCWD, try a.dupeSentinel(u8, where, 0), linux.AT.REMOVEDIR);
    }
    return finished;
}

/// Let `pid` run to the entry of its system call number `n` and kill it there. True when it
/// ended by itself first.
fn trace(pid: linux.pid_t, n: usize) !bool {
    var status: i32 = 0;
    _ = try must(linux.waitpid(pid, &status, 0)); // stopped by its exec
    _ = try must(linux.ptrace(PTRACE.SETOPTIONS, pid, 0, PTRACE.O.TRACESYSGOOD, 0));
    var entering = true;
    var calls: usize = 0;
    while (true) {
        _ = try must(linux.ptrace(PTRACE.SYSCALL, pid, 0, 0, 0));
        _ = try must(linux.waitpid(pid, &status, 0));
        const s: u32 = @bitCast(status);
        if (linux.W.IFEXITED(s)) {
            if (linux.W.EXITSTATUS(s) != 0) return error.ChildFailed;
            return true;
        }
        if (!linux.W.IFSTOPPED(s)) return error.ChildCrashed;
        if (s >> 8 & 0xff != 5 | 0x80) return error.UnexpectedSignal;
        if (entering) {
            if (calls == n) {
                _ = try must(linux.kill(pid, .KILL));
                _ = try must(linux.waitpid(pid, &status, 0));
                return false;
            }
            calls += 1;
        }
        entering = !entering;
    }
}
