//! A home directory that comes with its account or not at all (`zuseradd --whole`), and goes with it (`zuserdel -r --whole`).
//! It is made and filled under another name beside its place, as root's alone; then the account is written; then it gets its name.
//! When it goes, the account goes first, then the directory gets that other name, and then it is removed. Before the
//! first of all this `.accounts.home` in /etc says whose it is, so that after a crash the next of the account tools can
//! see whether the account is there, and does the rest or takes back what was begun.

const std = @import("std");
const core = @import("core");
const accounts = @import("accounts");
const store = @import("store.zig");
const sys = core.sys;

pub const note_name = ".accounts.home";

/// Of this process: noted, and not yet in its place. With the prefix.
var place: ?[]const u8 = null;

/// "/home/.ann.new" for "/home/ann". Null: a path that has no such neighbour.
pub fn beside(final: []const u8) ?[]const u8 {
    const p = std.mem.trimEnd(u8, final, "/");
    if (!accounts.isPath(p)) return null;
    const at = std.mem.lastIndexOfScalar(u8, p, '/').? + 1;
    const name = p[at..];
    if (name.len == 0 or name.len > 200 or std.mem.eql(u8, name, ".")) return null;
    return std.fmt.allocPrint(core.arena, "{s}.{s}.new", .{ p[0..at], name }) catch core.oom();
}

const Verb = enum { make, remove };

/// Write down whose home at `final` is about to be made or removed, and clear the way for it. What it gives is the other name.
pub fn begin(s: *const store.Store, verb: Verb, name: []const u8, final: []const u8) sys.Error!?[]const u8 {
    const new = s.path(beside(final) orelse return null);
    const text = std.fmt.allocPrint(core.arena, "{s}\n{s}\n{s}\nend\n", .{ name, std.mem.trimEnd(u8, final, "/"), @tagName(verb) }) catch core.oom();
    store.step();
    try store.replace(note_name, text);
    place = new;
    store.step();
    if (!remove(new)) return error.EEXIST;
    return new;
}

/// The account is there: the home gets its name.
pub fn finish(s: *const store.Store, final: []const u8) sys.Error!void {
    const new = place orelse return;
    place = null;
    store.step();
    try move(new, s.path(std.mem.trimEnd(u8, final, "/")));
    store.step();
    store.removeFromEtc(note_name);
    store.step();
}

/// The account is gone: so is the home.
pub fn take(s: *const store.Store, final: []const u8) sys.Error!void {
    const new = place orelse return;
    place = null;
    store.step();
    try move(s.path(std.mem.trimEnd(u8, final, "/")), new);
    store.step();
    if (!remove(new)) return error.EIO;
    store.step();
    store.removeFromEtc(note_name);
    store.step();
}

/// This process ends before anything of the account has changed.
pub fn abandon() void {
    const new = place orelse return;
    place = null;
    if (remove(new)) store.removeFromEtc(note_name);
}

/// What a crash left. `passwd` is as it is after an interrupted change was finished.
pub fn recover(s: *const store.Store, text: []const u8, passwd: *const accounts.Table) void {
    const note = read(text) orelse return store.removeFromEtc(note_name);
    const new = s.path(beside(note.home) orelse return store.removeFromEtc(note_name));
    const there = if (passwd.find(note.name) catch null) |i| std.mem.eql(u8, std.mem.trimEnd(u8, passwd.get(i, accounts.passwd.home), "/"), note.home) else false;
    if (note.verb == .remove) {
        // With the account there nothing of it was touched.
        if (!there) move(s.path(note.home), new) catch |e| switch (e) {
            error.ENOENT => {},
            else => return core.fail(e, "cannot remove {f}", .{core.qa(s.path(note.home))}),
        };
    } else if (there) {
        move(new, s.path(note.home)) catch |e| switch (e) {
            // It has its name already, or somebody has made one since: this one is empty but for the usual files.
            error.ENOENT, error.EEXIST => {},
            else => return core.fail(e, "cannot rename {f}", .{core.qa(new)}),
        };
    }
    if (remove(new)) store.removeFromEtc(note_name);
}

const Note = struct { name: []const u8, home: []const u8, verb: Verb };

/// Null: it is not whole, and nothing was made yet.
fn read(text: []const u8) ?Note {
    if (text.len > 8192) return null;
    var it = std.mem.splitScalar(u8, text, '\n');
    const n: Note = .{ .name = it.next().?, .home = it.next() orelse return null, .verb = std.meta.stringToEnum(Verb, it.next() orelse return null) orelse return null };
    if (!std.mem.eql(u8, it.next() orelse return null, "end")) return null;
    return if (accounts.isName(n.name) and accounts.isPath(n.home)) n else null;
}

fn move(from: []const u8, to: []const u8) sys.Error!void {
    sys.renameAt(sys.cwd, from, sys.cwd, to, .noreplace) catch |e| switch (e) {
        // Without that: both are in a directory of root's, and the locks are held.
        error.ENOSYS, error.EINVAL => {
            if (sys.lstat(to)) |_| return error.EEXIST else |x| if (x != error.ENOENT) return x;
            try sys.renameAt(sys.cwd, from, sys.cwd, to, .replace);
        },
        else => return e,
    };
    const dir = try sys.open(std.fs.path.dirnamePosix(to) orelse "/", .{ .directory = true });
    defer sys.close(dir);
    try sys.fsync(dir);
}

/// False: it is still there.
fn remove(path: []const u8) bool {
    _ = sys.lstat(path) catch |e| return e == error.ENOENT;
    var r: core.remove.Remover = .{ .o = .{ .recursive = true, .one_file_system = true } };
    r.remove(path);
    return r.ok;
}
