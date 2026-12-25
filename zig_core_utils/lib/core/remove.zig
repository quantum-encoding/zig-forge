//! Removing files and directory trees, for rm and for mv between file systems.
//!
//! The walk goes through directory handles and never follows a symbolic link, so a
//! name swapped for a link while it runs cannot lead it out of the tree. Any depth
//! works: only the innermost handles stay open, and one closed on the way down is
//! reopened through ".." and checked to be the same directory.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");

pub const Options = struct {
    recursive: bool = false,
    /// Remove empty directories without `recursive`.
    empty_dirs: bool = false,
    /// Missing files are not errors.
    force: bool = false,
    verbose: bool = false,
    one_file_system: bool = false,
    prompt: enum { never, protected, always } = .never,
    /// Device and inode of "/", when removing it is refused.
    root: ?sys.Stat = null,
    /// Remove only what this says was copied elsewhere and has not changed since.
    moved: ?*core.moved.Moved = null,
    /// Give up on an operand at the first problem.
    once: bool = false,
};

const max_open = 32;

const Level = struct {
    fd: sys.fd_t,
    st: sys.Stat,
    /// Holds `names`; released when the directory is done.
    mem: std.heap.ArenaAllocator,
    names: []const []const u8,
    next: usize = 0,
    /// Length of the path that names this directory.
    path_len: usize,
    /// Offset of this directory's own name in the path.
    name_at: usize,
    /// Something inside was kept, so the directory cannot go either.
    kept: bool = false,
};

pub const Remover = struct {
    o: Options,
    ok: bool = true,
    path: std.ArrayListUnmanaged(u8) = .empty,
    stack: std.ArrayListUnmanaged(Level) = .empty,

    /// Remove one operand. Problems are reported and make `ok` false.
    pub fn remove(r: *Remover, operand: []const u8) void {
        r.path.clearRetainingCapacity();
        r.push(operand);
        // "link/" must not reach through the link, so examine the bare name.
        const bare = std.mem.trimEnd(u8, operand, "/");
        const slash = bare.len < operand.len and bare.len > 0;
        const st = sys.lstat(if (slash) bare else operand) catch |e| {
            if (r.o.force and (e == error.ENOENT or e == error.ENOTDIR) and !r.lostDisk(null)) return;
            return r.failed(e);
        };
        if (slash and !st.isDir()) {
            // GNU rm -r empties the directory a link names here; this refuses.
            const target_dir = if (sys.stat(operand)) |t| t.isDir() else |_| false;
            return r.failed(if (target_dir and !r.o.recursive) error.EISDIR else error.ENOTDIR);
        }
        _ = r.one(sys.cwd, operand, st);
        while (r.stack.items.len > 0) {
            if (r.o.moved) |m| if (m.away != null) return r.leave();
            if (r.o.once and !r.ok) return r.leave();
            r.step();
        }
    }

    /// Give up on what is open.
    fn leave(r: *Remover) void {
        for (r.stack.items) |*x| {
            if (x.fd >= 0) sys.close(x.fd);
            x.mem.deinit();
        }
        r.stack.items.len = 0;
    }

    fn push(r: *Remover, s: []const u8) void {
        r.path.appendSlice(core.arena, s) catch core.oom();
    }

    /// Whether a disk of the move has gone, with the originals or with the copies. Then
    /// nothing else may be removed, and the caller says so once.
    fn lostDisk(r: *Remover, e: ?sys.Error) bool {
        const m = r.o.moved orelse return false;
        if (m.away == null) for ([_]?core.moved.Place{ m.home, m.to }) |x| if (x) |p| if (p.isGone()) {
            m.away = p.path;
            break;
        };
        // The device can be gone before its folder is.
        if (m.away == null) if (e) |x| if (core.moved.Place.says(x)) {
            m.away = "";
        };
        if (m.away != null) r.ok = false;
        return m.away != null;
    }

    fn failed(r: *Remover, e: sys.Error) void {
        if (r.lostDisk(e)) return;
        core.fail(e, "cannot remove {f}", .{core.qa(r.path.items)});
        r.ok = false;
    }

    /// Handle one name in `dir`; the path already ends with it. True when it is gone
    /// or has been entered.
    fn one(r: *Remover, dir: sys.fd_t, name: []const u8, st: sys.Stat) bool {
        if (r.o.moved) |m| switch (m.check(dir, name, r.path.items, st)) {
            .copied => {},
            .needed => return false,
            .new, .changed => |x| {
                if (r.lostDisk(m.trouble)) return false;
                if (m.trouble) |e|
                    core.fail(e, "cannot compare {f} with its copy, so it stays where it is", .{core.qa(r.path.items)})
                else if (x == .new)
                    core.warn("{f} appeared during the move; it stays where it is", .{core.qa(r.path.items)})
                else
                    core.warn("{f} changed after it was copied; it stays where it is", .{core.qa(r.path.items)});
                r.ok = false;
                return false;
            },
        };
        if (!st.isDir()) {
            if (!r.agree(dir, name, st, .remove)) return false;
            var owner: ?*core.moved.Item = null;
            if (r.o.moved) |m| switch (m.ownerOf(dir, name, r.path.items) catch |e| {
                r.failed(e);
                return false;
            }) {
                .none => {},
                .item => |i| owner = i,
                .changed => {
                    core.warn("{f} stays with the file it belongs to, whose attributes have changed", .{core.qa(r.path.items)});
                    r.ok = false;
                    return false;
                },
            };
            const gone = if (r.o.moved) |m| core.moved.take(dir, name, st, m.items.get(r.path.items)) else if (sys.unlinkAt(dir, name)) |_| true else |e| e;
            if (!(gone catch |e| {
                if (r.o.force and e == error.ENOENT and core.moved.isGone(dir, name) and !r.lostDisk(null)) return true;
                r.failed(e);
                return false;
            })) {
                if (r.lostDisk(null)) return false;
                core.warn("{f} was changed or replaced after it was copied; it stays", .{core.qa(r.path.items)});
                r.ok = false;
                return false;
            }
            // The mark of a file without attributes: one that gets any now is kept.
            if (owner) |i| i.mark = @splat(0);
            if (r.o.moved) |m| m.removed(st);
            r.say("removed ");
            return true;
        }
        if (!r.o.recursive) {
            if (!r.o.empty_dirs) {
                r.failed(error.EISDIR);
                return false;
            }
            return r.rmdir(dir, name, st);
        }
        if (r.o.root) |root| if (root.same(st)) {
            if (std.mem.eql(u8, r.path.items, "/")) {
                core.warn("it is dangerous to operate recursively on '/'", .{});
            } else core.warn("it is dangerous to operate recursively on {f} (same as '/')", .{core.qa(r.path.items)});
            core.warn("use --no-preserve-root to override this failsafe", .{});
            r.ok = false;
            return false;
        };
        if (r.o.one_file_system and r.stack.items.len > 0 and st.dev() != r.stack.items[0].st.dev()) {
            core.warn("skipping {f}, since it's on a different device", .{core.qa(r.path.items)});
            r.ok = false;
            return false;
        }
        return r.enter(dir, name, st);
    }

    fn enter(r: *Remover, dir: sys.fd_t, name: []const u8, st: sys.Stat) bool {
        var d = sys.Dir.open(dir, std.mem.trimEnd(u8, name, "/"), .nofollow) catch |e| {
            // An unreadable directory may still be empty.
            if (!r.agree(dir, name, st, .remove)) return false;
            sys.rmdirAt(dir, name) catch {
                r.failed(e);
                return false;
            };
            r.say("removed directory ");
            return true;
        };
        const now = sys.fstat(d.fd) catch |e| {
            d.deinit();
            r.failed(e);
            return false;
        };
        if (!now.same(st)) {
            d.deinit();
            core.warn("{f} changed while it was being removed", .{core.qa(r.path.items)});
            r.ok = false;
            return false;
        }
        var l: Level = .{
            .fd = d.fd,
            .st = st,
            .mem = .init(std.heap.page_allocator),
            .names = &.{},
            .path_len = r.path.items.len,
            .name_at = r.path.items.len - name.len,
        };
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        const a = l.mem.allocator();
        while (d.nextChild() catch |e| {
            r.failed(e);
            l.mem.deinit();
            d.deinit();
            return false;
        }) |x| names.append(a, a.dupe(u8, x.name) catch core.oom()) catch core.oom();
        if (r.o.moved) |m| {
            // On FAT macOS deletes "._f" with "f". If it is a file of its own, it goes first,
            // to be checked like others; if it holds the attributes of f, last, as f would
            // seem changed without them.
            var sorted: std.ArrayListUnmanaged([]const u8) = .empty;
            for ([_]u2{ 0, 1, 2 }) |turn| for (names.items) |x| {
                const own: u2 = if (core.moved.companionOf(x) == null) 1 else if (m.items.get(core.join(r.path.items, x))) |i| (if (i.companion) 2 else 0) else 1;
                if (own == turn) sorted.append(a, x) catch core.oom();
            };
            names = sorted;
        }
        l.names = names.items;
        if (l.names.len > 0 and !r.agree(dir, name, st, .descend)) {
            l.mem.deinit();
            d.deinit();
            return false;
        }
        const n = r.stack.items.len;
        if (n >= max_open) {
            const old = &r.stack.items[n - max_open];
            if (old.fd >= 0) sys.close(old.fd);
            old.fd = -1;
        }
        r.stack.append(core.arena, l) catch core.oom();
        return true;
    }

    /// Remove the next name of the innermost directory, or finish that directory.
    fn step(r: *Remover) void {
        const top = r.stack.items.len - 1;
        const l = &r.stack.items[top];
        if (l.next < l.names.len) {
            const name = l.names[l.next];
            l.next += 1;
            r.path.items.len = l.path_len;
            if (l.path_len > 0 and r.path.items[l.path_len - 1] != '/') r.push("/");
            r.push(name);
            const st = sys.statAt(l.fd, name, .nofollow) catch |e| {
                if (r.o.force and e == error.ENOENT) return;
                r.failed(e);
                l.kept = true;
                return;
            };
            const fd = l.fd;
            if (!r.one(fd, name, st)) r.stack.items[top].kept = true;
            return;
        }
        r.path.items.len = l.path_len;
        var done = l.*;
        r.stack.items.len = top;
        defer {
            done.mem.deinit();
            sys.close(done.fd);
        }
        const name = r.path.items[done.name_at..];
        var parent: sys.fd_t = sys.cwd;
        if (top > 0) {
            const up = &r.stack.items[top - 1];
            if (up.fd < 0) {
                up.fd = r.reopen(done.fd, up.st) catch |e| {
                    r.failed(e);
                    // The way back is lost; give up on this operand.
                    return r.leave();
                };
            }
            parent = up.fd;
        }
        if (done.kept or !r.rmdir(parent, name, done.st)) if (top > 0) {
            r.stack.items[top - 1].kept = true;
        };
    }

    fn reopen(_: *Remover, child: sys.fd_t, want: sys.Stat) sys.Error!sys.fd_t {
        const fd = try sys.openAt(child, "..", .{ .directory = true, .nofollow = true });
        errdefer sys.close(fd);
        if (!(try sys.fstat(fd)).same(want)) return error.ESTALE;
        return fd;
    }

    fn rmdir(r: *Remover, dir: sys.fd_t, name: []const u8, st: sys.Stat) bool {
        if (!r.agree(dir, name, st, .remove)) return false;
        if (r.o.moved) |m| {
            if (!(core.moved.take(dir, name, st, m.items.get(r.path.items)) catch |e| {
                if (r.o.force and e == error.ENOENT and core.moved.isGone(dir, name) and !r.lostDisk(null)) return true;
                r.failed(e);
                return false;
            })) {
                if (r.lostDisk(null)) return false;
                core.warn("{f} was changed or replaced after it was copied; it stays", .{core.qa(r.path.items)});
                r.ok = false;
                return false;
            }
        } else sys.rmdirAt(dir, name) catch |e| {
            if (r.o.force and e == error.ENOENT) return true;
            r.failed(e);
            return false;
        };
        if (r.o.moved) |m| m.removed(st);
        r.say("removed directory ");
        return true;
    }

    fn say(r: *Remover, what: []const u8) void {
        if (r.o.verbose) core.out.print("{s}{f}\n", .{ what, core.qa(r.path.items) });
    }

    /// Ask when the options call for it.
    fn agree(r: *Remover, dir: sys.fd_t, name: []const u8, st: sys.Stat, what: enum { remove, descend }) bool {
        if (r.o.prompt == .never) return true;
        var protected = false;
        if (!st.isLink()) sys.access(dir, name, .{ .w = true }) catch |e| {
            if (e == error.EACCES or e == error.EROFS) protected = true;
        };
        if (r.o.prompt == .protected and !protected) return true;
        const w: []const u8 = if (protected) "write-protected " else "";
        if (what == .descend) return ask("descend into {s}directory {f}? ", .{ w, core.qa(r.path.items) });
        return ask("remove {s}{s} {f}? ", .{ w, kindName(st), core.qa(r.path.items) });
    }
};

/// What GNU calls each type of file in questions and reports.
pub fn kindName(st: sys.Stat) []const u8 {
    return switch (st.kind()) {
        sys.S.IFREG => if (st.size == 0) "regular empty file" else "regular file",
        sys.S.IFDIR => "directory",
        sys.S.IFLNK => "symbolic link",
        sys.S.IFCHR => "character special file",
        sys.S.IFBLK => "block special file",
        sys.S.IFIFO => "fifo",
        sys.S.IFSOCK => "socket",
        else => "weird file",
    };
}

/// Ask on standard error and read one line of standard input. Only an answer that
/// starts with y or Y agrees; the end of input does not.
pub fn ask(comptime fmt: []const u8, args: anytype) bool {
    core.out.flush();
    core.errOut().print("{s}: " ++ fmt, .{core.name} ++ args);
    core.errOut().flush();
    var first: u8 = 0;
    var n: usize = 0;
    while (true) : (n += 1) {
        var c: [1]u8 = undefined;
        // One byte at a time, to leave the rest for the next question or program.
        if ((sys.read(0, &c) catch 0) == 0 or c[0] == '\n') break;
        if (n == 0) first = c[0];
    }
    return first == 'y' or first == 'Y';
}
