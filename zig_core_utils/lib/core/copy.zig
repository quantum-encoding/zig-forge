//! Copying and moving files and trees, for cp, mv and install.
//!
//! A failed copy is always reported and never followed by removal of its source.
//! Extended attributes and ACLs are not copied.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");
const quote = @import("quote.zig");
const Stat = sys.Stat;

pub const Deref = enum { never, args, always };
pub const Overwrite = enum { yes, ask, skip, skip_fail, older };
pub const Backup = enum { none, simple, existing, numbered };
pub const Tri = enum { auto, always, never };

pub const Options = struct {
    move: bool = false,
    recursive: bool = false,
    deref: Deref = .always,
    /// Read devices and FIFOs as if they were files instead of recreating them.
    contents: bool = false,
    mode: bool = false,
    owner: bool = false,
    times: bool = false,
    links: bool = false,
    /// --no-preserve=mode: new files get the default mode, not the source's.
    default_mode: bool = false,
    force: bool = false,
    remove_dest: bool = false,
    overwrite: Overwrite = .yes,
    /// mv asks before replacing a file it cannot write, when on a terminal.
    ask_protected: bool = false,
    backup: Backup = .none,
    suffix: []const u8 = "~",
    hard: bool = false,
    symbolic: bool = false,
    attributes_only: bool = false,
    sparse: Tri = .auto,
    reflink: Tri = .auto,
    one_fs: bool = false,
    verbose: bool = false,
    no_copy: bool = false,
    exchange: bool = false,
    /// For install: a new file is private to its maker until the copy is complete,
    /// then gets this owner and mode through its open handle.
    install: ?Install = null,
};

/// `uid` and `gid` may be `sys.keep`.
pub const Install = struct { uid: u32, gid: u32, mode: u32 };

const Id = struct { dev: u64, ino: u64 };
fn idOf(s: Stat) Id {
    return .{ .dev = s.dev(), .ino = s.ino };
}

pub const Copier = struct {
    o: Options,
    ok: bool = true,
    umask: u32,
    /// Where each multiply linked source file went, to link its other names to.
    linked: std.AutoHashMapUnmanaged(Id, []const u8) = .empty,
    /// Files made for this command line, which it must not overwrite again.
    made: std.AutoHashMapUnmanaged(Id, void) = .empty,
    /// Sources already named on the command line.
    seen: std.AutoHashMapUnmanaged(Id, []const u8) = .empty,
    /// Source directories being copied, to notice a copy into itself.
    root_dst: ?Id = null,
    top_src: []const u8 = "",
    top_dst: []const u8 = "",
    into_self: bool = false,
    /// The operand could not be renamed and is being copied to another file system.
    crossed: bool = false,

    pub fn init(o: Options) Copier {
        return .{ .o = o, .umask = sys.getUmask() };
    }

    fn failed(c: *Copier, e: anyerror, comptime fmt: []const u8, args: anytype) bool {
        core.fail(e, fmt, args);
        c.ok = false;
        return false;
    }

    fn refuse(c: *Copier, comptime fmt: []const u8, args: anytype) bool {
        core.warn(fmt, args);
        c.ok = false;
        return false;
    }

    /// Copy or move one command line operand to the exact path `dst`.
    pub fn operand(c: *Copier, src: []const u8, dst: []const u8) void {
        c.root_dst = null;
        c.into_self = false;
        if (c.onlyBackup(src, dst)) return;
        _ = c.one(src, dst, true, null, null);
    }

    /// Move one operand. True when a copy was made and the source must now go.
    pub fn move(c: *Copier, src: []const u8, dst: []const u8) bool {
        c.root_dst = null;
        c.crossed = false;
        return c.one(src, dst, true, null, null) and c.crossed;
    }

    /// `cp -bf file file` asks for a backup copy of the file and nothing else.
    fn onlyBackup(c: *Copier, src: []const u8, dst: []const u8) bool {
        const o = c.o;
        if (o.move or o.backup == .none or !o.force or !samePath(src, dst)) return false;
        const st = sys.lstat(src) catch return false;
        if (!st.isReg()) return false;
        c.o.backup = .none;
        defer c.o.backup = o.backup;
        _ = c.one(src, backupName(dst, o.backup, o.suffix), false, null, null);
        return true;
    }

    /// Returns whether `dst` now holds what `src` did. `dev` is the file system of
    /// the operand, for `one_fs`; `parents` lists the source directories above.
    fn one(c: *Copier, src: []const u8, dst: []const u8, top: bool, dev: ?u64, parents: ?*const Parent) bool {
        const o = c.o;
        const follow = !o.move and (o.deref == .always or (o.deref == .args and top));
        const st = sys.statAt(sys.cwd, src, if (follow) .follow else .nofollow) catch |e|
            return c.failed(e, "cannot stat {f}", .{core.qa(src)});
        if (st.isDir() and !o.recursive and !o.move)
            return c.refuse("-r not specified; omitting directory {f}", .{core.qa(src)});

        if (top) {
            const e = c.seen.getOrPut(core.arena, idOf(st)) catch core.oom();
            if (e.found_existing and std.mem.eql(u8, baseName(e.value_ptr.*), baseName(src)) and o.backup == .none) {
                core.warn("warning: source {s} {f} specified more than once", .{ if (st.isDir()) "directory" else "file", core.qa(src) });
                return true;
            }
            e.value_ptr.* = src;
        }

        // Writing goes through a symbolic link at the destination unless the link
        // itself is what gets replaced.
        const on_link = o.move or o.symbolic or o.hard or o.remove_dest or o.backup != .none or
            st.isDir() or st.isLink() or (!st.isReg() and !o.contents);
        var old: ?Stat = sys.lstat(dst) catch |e| switch (e) {
            error.ENOENT => null,
            else => return c.failed(e, "cannot stat {f}", .{core.qa(dst)}),
        };
        const old_link = old;
        if (old != null and old.?.isLink() and !on_link) {
            old = sys.stat(dst) catch |e| blk: {
                if (e == error.ENOENT and core.getenv("POSIXLY_CORRECT") == null)
                    return c.refuse("not writing through dangling symlink {f}", .{core.qa(dst)});
                if (e != error.ENOENT) return c.failed(e, "cannot stat {f}", .{core.qa(dst)});
                break :blk null;
            };
        }

        var backup: ?[]const u8 = null;
        if (old) |d| {
            if (o.overwrite == .skip and !st.isDir()) return true;
            switch (c.sameFile(src, dst, st, d, old_link.?, follow)) {
                .different => {},
                .same => return c.refuse("{f} and {f} are the same file", .{ core.qa(src), core.qa(dst) }),
                .nothing => return true,
            }
            const merge = st.isDir() and d.isDir() and !o.move;
            if (!merge and !c.mayReplace(dst, st, d)) return false;
            if (!o.exchange) {
                if (!st.isDir() and d.isDir()) {
                    if (o.backup == .none or !o.move)
                        return c.refuse("cannot overwrite directory {f} with non-directory {f}", .{ core.qa(dst), core.qa(src) });
                }
                if (st.isDir() and !d.isDir() and !(old_link.?.isLink() and d.isDir())) {
                    // `cp -r dir link-to-dir` keeps the link and fills its target.
                    const through = if (sys.stat(dst)) |t| t.isDir() else |_| false;
                    if (!(through and !o.move and old_link.?.isLink()) and (o.backup == .none or !o.move))
                        return c.refuse("cannot overwrite non-directory {f} with directory {f}", .{ core.qa(dst), core.qa(src) });
                }
                if (!st.isDir() and c.made.contains(idOf(old_link.?)) and o.backup != .numbered)
                    return c.refuse("will not overwrite just-created {f} with {f}", .{ core.qa(dst), core.qa(src) });
            }
            if (o.backup != .none and !merge and !isDots(dst)) {
                const b = backupName(dst, o.backup, o.suffix);
                const clash = if (sys.lstat(b)) |x| x.same(st) else |_| false;
                if (clash) return c.refuse("backing up {f} might destroy source;  {f} not {s}", .{ core.qa(dst), core.qa(src), if (o.move) "moved" else "copied" });
                sys.renameAt(sys.cwd, dst, sys.cwd, b, .replace) catch |e|
                    return c.failed(e, "cannot backup {f}", .{core.qa(dst)});
                backup = b;
                old = null;
            } else if (!merge and !d.isDir() and !o.move and !o.attributes_only and
                (o.remove_dest or (o.links and old_link.?.nlink > 1) or (!st.isReg() and !o.contents and !st.isDir())))
            {
                if (!(st.isDir())) {
                    sys.unlinkAt(sys.cwd, dst) catch |e| if (e != error.ENOENT)
                        return c.failed(e, "cannot remove {f}", .{core.qa(dst)});
                    if (o.verbose) core.out.print("removed {f}\n", .{core.qa(dst)});
                    old = null;
                }
            }
        }

        const done = c.make(src, dst, st, old, backup, top, dev, parents);
        if (!done) if (backup) |b| {
            // Put the original back when its replacement could not be made.
            // For install that goes even when part of the new file is there.
            sys.renameAt(sys.cwd, b, sys.cwd, dst, if (o.install != null) .replace else .noreplace) catch |e| switch (e) {
                error.EEXIST => {},
                error.ENOSYS, error.EINVAL => if (sys.lstat(dst)) |_| {} else |_| {
                    sys.renameAt(sys.cwd, b, sys.cwd, dst, .replace) catch |x| core.fail(x, "cannot un-backup {f}", .{core.qa(dst)});
                },
                else => core.fail(e, "cannot un-backup {f}", .{core.qa(dst)}),
            };
        };
        if (done and top) if (sys.lstat(dst)) |d| {
            c.made.put(core.arena, idOf(d), {}) catch core.oom();
        } else |_| {};
        return done;
    }

    fn say(c: *Copier, prefix: []const u8, src: []const u8, dst: []const u8, backup: ?[]const u8) void {
        if (!c.o.verbose) return;
        core.out.print("{s}{f} -> {f}", .{ prefix, core.qa(src), core.qa(dst) });
        if (backup) |b| core.out.print(" (backup: {f})", .{core.qa(b)});
        core.out.byte('\n');
    }

    /// Create `dst` from `src`. `old` is what is at `dst` and will be written over.
    fn make(c: *Copier, src: []const u8, dst: []const u8, st: Stat, old0: ?Stat, backup: ?[]const u8, top: bool, dev: ?u64, parents: ?*const Parent) bool {
        const o = c.o;
        var old = old0;
        if (o.move and top) {
            switch (c.rename(src, dst, st, old, backup)) {
                .done => return true,
                .failed => return false,
                .copy => {
                    // Whatever was at the destination has been removed.
                    c.crossed = true;
                    old = null;
                },
            }
        }
        if ((o.links or o.move) and !st.isDir() and st.nlink > 1 or (o.links and top and !st.isDir())) {
            const e = c.linked.getOrPut(core.arena, idOf(st)) catch core.oom();
            if (e.found_existing) {
                if (sys.linkAt(sys.cwd, e.value_ptr.*, sys.cwd, dst, .nofollow)) |_| {
                    c.say("", src, dst, backup);
                    return true;
                } else |err| {
                    if (err == error.EEXIST) {
                        sys.unlinkAt(sys.cwd, dst) catch {};
                        if (sys.linkAt(sys.cwd, e.value_ptr.*, sys.cwd, dst, .nofollow)) |_| {
                            c.say("", src, dst, backup);
                            return true;
                        } else |_| {}
                    }
                    return c.failed(err, "cannot create hard link {f} to {f}", .{ core.qa(dst), core.qa(e.value_ptr.*) });
                }
            }
            e.value_ptr.* = core.dupe(dst);
        }
        if (st.isDir()) return c.directory(src, dst, st, old, dev orelse st.dev(), parents);
        c.say(if (o.move) "copied " else "", src, dst, backup);
        if (o.symbolic) {
            // A relative target only works from the directory it is relative to.
            if (src[0] != '/' and !inCurrentDir(dst))
                return c.refuse("{f}: can make relative symbolic links only in current directory", .{core.qf(dst)});
            return c.link(src, dst, .symbolic);
        }
        if (o.hard) return c.link(src, dst, .hard);
        if (st.isLink()) {
            var b: [4096]u8 = undefined;
            const t = sys.readlinkAt(sys.cwd, src, &b) catch |e|
                return c.failed(e, "cannot read symbolic link {f}", .{core.qa(src)});
            sys.symlinkAt(t, sys.cwd, dst) catch |e|
                return c.failed(e, "cannot create symbolic link {f}", .{core.qa(dst)});
            return c.finish(dst, st, true, null);
        }
        if (st.isReg() or o.contents) return c.regular(src, dst, st, old != null);
        const m = st.mode & (sys.S.IFMT | 0o777);
        sys.mknodAt(sys.cwd, dst, if (c.needsLateMode()) st.mode & (sys.S.IFMT | 0o700) else m, st.rdev_major, st.rdev_minor) catch |e|
            return c.failed(e, "cannot create {s} {f}", .{ if (st.kind() == sys.S.IFIFO) "fifo" else "special file", core.qa(dst) });
        return c.finish(dst, st, true, null);
    }

    fn link(c: *Copier, src: []const u8, dst: []const u8, kind: enum { hard, symbolic }) bool {
        const S = struct {
            fn go(s: []const u8, d: []const u8, k: @TypeOf(kind), f: sys.Follow) sys.Error!void {
                return if (k == .hard) sys.linkAt(sys.cwd, s, sys.cwd, d, f) else sys.symlinkAt(s, sys.cwd, d);
            }
        };
        const f: sys.Follow = if (c.o.deref == .always) .follow else .nofollow;
        S.go(src, dst, kind, f) catch |e| {
            if (e == error.EEXIST and (c.o.force or c.o.remove_dest or c.o.overwrite == .ask)) {
                sys.unlinkAt(sys.cwd, dst) catch |x| return c.failed(x, "cannot remove {f}", .{core.qa(dst)});
                if (S.go(src, dst, kind, f)) |_| return true else |_| {}
            }
            return c.failed(e, "cannot create {s} link {f} to {f}", .{ if (kind == .hard) "hard" else "symbolic", core.qa(dst), core.qa(src) });
        };
        return true;
    }

    // ── Moving ──────────────────────────────────────────────────────────────

    fn rename(c: *Copier, src: []const u8, dst: []const u8, st: Stat, old: ?Stat, backup: ?[]const u8) enum { done, copy, failed } {
        const how: sys.Rename = if (c.o.exchange) .exchange else if (old == null) .noreplace else .replace;
        var r = sys.renameAt(sys.cwd, src, sys.cwd, dst, how);
        if (how == .noreplace) if (r) |_| {} else |e| switch (e) {
            // Kernels and file systems without the flag: the earlier look has to do.
            error.ENOSYS, error.EINVAL => r = sys.renameAt(sys.cwd, src, sys.cwd, dst, .replace),
            else => {},
        };
        r catch |e| {
            if (e == error.EXDEV and !c.o.no_copy and !c.o.exchange) {
                if (old) |d| {
                    const x = if (d.isDir()) sys.rmdirAt(sys.cwd, dst) else sys.unlinkAt(sys.cwd, dst);
                    x catch |u| {
                        _ = c.failed(u, "inter-device move failed: {f} to {f}; unable to remove target", .{ core.qa(src), core.qa(dst) });
                        return .failed;
                    };
                }
                return .copy;
            }
            if (e == error.EINVAL and st.isDir() and !c.o.exchange) {
                _ = c.refuse("cannot move {f} to a subdirectory of itself, {f}", .{ core.qa(src), core.qa(dst) });
            } else if (c.o.exchange) {
                _ = c.failed(e, "cannot exchange {f} and {f}", .{ core.qa(src), core.qa(dst) });
            } else if ((e == error.ENOTEMPTY or e == error.EEXIST) and old != null) {
                _ = c.failed(e, "cannot overwrite {f}", .{core.qa(dst)});
            } else _ = c.failed(e, "cannot move {f} to {f}", .{ core.qa(src), core.qa(dst) });
            return .failed;
        };
        c.say(if (c.o.exchange) "exchanged " else "renamed ", src, dst, backup);
        return .done;
    }

    // ── Overwriting ─────────────────────────────────────────────────────────

    const Same = enum { different, same, nothing };

    fn sameFile(c: *Copier, src: []const u8, dst: []const u8, st: Stat, d: Stat, dl: Stat, follow: bool) Same {
        const o = c.o;
        if (o.move) {
            if (o.exchange) return .different;
            if (st.same(dl)) return .same;
            // Renaming a link over the file it points at would destroy the file,
            // unless that file is kept as a backup.
            if (st.isLink() and o.backup == .none and leadsTo(src, dl)) return .same;
            return .different;
        }
        const through = if (d.isLink() and follow) sys.stat(dst) catch d else d;
        // A link copied as a link over its own target would destroy the target.
        if (st.isLink() and !dl.isLink() and o.backup == .none and leadsTo(src, dl)) return .same;
        if (!st.same(d) and !st.same(through)) return .different;
        if (o.hard and o.backup == .none) return if (st.same(dl) or !dl.isLink()) .nothing else .different;
        // Replacing a link that points at the source leaves the source alone.
        if (dl.isLink() and !st.isLink())
            return if (o.remove_dest or o.backup != .none or o.symbolic) .different else .same;
        if (o.symbolic) return .same;
        // Another hard link to the source may be removed; its last name, or the
        // name a link in `src` needs, may not.
        const direct = if (sys.lstat(src)) |x| x.same(dl) else |_| false;
        if (!direct or samePath(src, dst)) return .same;
        return if (o.backup != .none or (o.remove_dest and dl.nlink > 1)) .different else .same;
    }

    fn leadsTo(path: []const u8, s: Stat) bool {
        return if (sys.stat(path)) |t| t.same(s) else |_| false;
    }

    fn mayReplace(c: *Copier, dst: []const u8, st: Stat, d: Stat) bool {
        switch (c.o.overwrite) {
            .skip => return false,
            .skip_fail => return c.refuse("not replacing {f}", .{core.qa(dst)}),
            .older => {
                if (!st.isDir() and d.mtime.order(st.mtime) != .lt) return false;
            },
            .yes, .ask => {},
        }
        const protected = blk: {
            if (d.isLink() or sys.geteuid() == 0) break :blk false;
            sys.access(sys.cwd, dst, .{ .w = true }) catch break :blk true;
            break :blk false;
        };
        if (c.o.overwrite != .ask and !(c.o.ask_protected and protected)) return true;
        const yes = if (protected) core.remove.ask("replace {f}, overriding mode {o:0>4} ({s})? ", .{ core.qa(dst), d.perm(), core.mode.text(d.perm()) }) else core.remove.ask("overwrite {f}? ", .{core.qa(dst)});
        if (!yes) c.ok = false;
        return yes;
    }

    // ── Directories ─────────────────────────────────────────────────────────

    const Parent = struct { id: Id, up: ?*const Parent };

    fn directory(c: *Copier, src: []const u8, dst: []const u8, st: Stat, old: ?Stat, dev: u64, parents: ?*const Parent) bool {
        var up = parents;
        while (up) |p| : (up = p.up) if (std.meta.eql(p.id, idOf(st)))
            return c.refuse("cannot copy cyclic symbolic link {f}", .{core.qa(src)});
        if (parents != null and c.root_dst != null and std.meta.eql(c.root_dst.?, idOf(st))) {
            // The destination has turned up inside the source: stop here, or the copy
            // would never end.
            c.into_self = true;
            return c.refuse("cannot copy a directory, {f}, into itself, {f}", .{ core.qa(c.top_src), core.qa(c.top_dst) });
        }
        const fresh = old == null;
        if (fresh) {
            // The owner needs full access while the contents arrive.
            sys.mkdirAt(sys.cwd, dst, if (c.needsLateMode()) 0o700 else (st.mode & 0o777) | 0o700) catch |e|
                return c.failed(e, "cannot create directory {f}", .{core.qa(dst)});
            if (c.o.move) {
                if (c.o.verbose) core.out.print("created directory {f}\n", .{core.qa(dst)});
            } else c.say("", src, dst, null);
        }
        const made = sys.stat(dst) catch |e| return c.failed(e, "cannot stat {f}", .{core.qa(dst)});
        if (parents == null) {
            c.root_dst = idOf(made);
            c.top_src = src;
            c.top_dst = dst;
        }
        var good = true;
        if (!(c.o.one_fs and st.dev() != dev)) {
            const here: Parent = .{ .id = idOf(st), .up = parents };
            const Name = struct { ino: u64, s: []const u8 };
            var names: std.ArrayListUnmanaged(Name) = .empty;
            var d = sys.Dir.open(sys.cwd, src, .follow) catch |e| {
                _ = c.failed(e, "cannot access {f}", .{core.qa(src)});
                if (fresh) _ = c.finish(dst, st, true, null);
                return false;
            };
            while (d.nextChild() catch |e| blk: {
                good = c.failed(e, "error reading directory {f}", .{core.qa(src)});
                break :blk null;
            }) |x| names.append(core.arena, .{ .ino = x.ino, .s = core.dupe(x.name) }) catch core.oom();
            d.deinit();
            // Inode order is close to disk order, which makes reading faster.
            std.mem.sort(Name, names.items, {}, struct {
                fn less(_: void, a: Name, b: Name) bool {
                    return a.ino < b.ino;
                }
            }.less);
            for (names.items) |n| {
                if (!c.one(core.join(src, n.s), core.join(dst, n.s), false, dev, &here)) good = false;
                if (c.into_self) return false;
            }
        }
        if (!c.finish(dst, st, fresh, null)) good = false;
        return good;
    }

    /// Whether a later step sets the mode, so that creation should be restrictive.
    fn needsLateMode(c: *Copier) bool {
        return c.o.mode or c.o.owner;
    }

    // ── Regular files ───────────────────────────────────────────────────────

    fn regular(c: *Copier, src: []const u8, dst: []const u8, st0: Stat, exists: bool) bool {
        const o = c.o;
        const in = sys.open(src, .{ .nofollow = !o.contents and o.deref == .never }) catch |e|
            return c.failed(e, "cannot open {f} for reading", .{core.qa(src)});
        defer sys.close(in);
        const st = sys.fstat(in) catch |e| return c.failed(e, "cannot fstat {f}", .{core.qa(src)});
        if (!st.same(st0))
            return c.refuse("skipping file {f}, as it was replaced while being copied", .{core.qa(src)});

        var fresh = !exists;
        var out: sys.fd_t = -1;
        if (exists) {
            out = sys.open(dst, .{ .mode = .w, .trunc = !o.attributes_only }) catch |e| blk: {
                if (!o.force) return c.failed(e, "cannot create regular file {f}", .{core.qa(dst)});
                sys.unlinkAt(sys.cwd, dst) catch |x| return c.failed(x, "cannot remove {f}", .{core.qa(dst)});
                if (o.verbose) core.out.print("removed {f}\n", .{core.qa(dst)});
                fresh = true;
                break :blk -1;
            };
        }
        if (fresh) {
            const perm: u32 = if (o.install != null) 0o600 else if (o.default_mode) 0o666 else if (c.needsLateMode()) st.mode & 0o700 else st.mode & 0o777;
            out = sys.open(dst, .{ .mode = .w, .create = true, .excl = true, .perm = perm }) catch |e| {
                const why: sys.Error = if (e == error.EISDIR and dst.len > 0 and dst[dst.len - 1] == '/') error.ENOTDIR else e;
                return c.failed(why, "cannot create regular file {f}", .{core.qa(dst)});
            };
        }
        if (!o.attributes_only) switch (c.data(in, out, st)) {
            .ok => {},
            .clone => |e| {
                _ = c.failed(e, "failed to clone {f} from {f}", .{ core.qa(dst), core.qa(src) });
                sys.close(out);
                if (fresh) sys.unlinkAt(sys.cwd, dst) catch {};
                return false;
            },
            .read => |e| {
                sys.close(out);
                return c.failed(e, "error reading {f}", .{core.qa(src)});
            },
            .write => |e| {
                sys.close(out);
                return c.failed(e, "error writing {f}", .{core.qa(dst)});
            },
        };
        if (!o.attributes_only) if (whole(in, out, st, o.move)) |ok| {
            if (!ok) {
                sys.close(out);
                const kept: []const u8 = if (o.move) " or out of date; the original is kept" else "";
                return c.refuse("copy of {f} is incomplete{s}", .{ core.qa(src), kept });
            }
        } else |e| {
            sys.close(out);
            return c.failed(e, "cannot check the copy of {f}", .{core.qa(src)});
        };
        var good = c.finish(dst, st, fresh, out);
        if (o.install) |a| if (!c.dress(dst, out, a)) {
            good = false;
        };
        sys.closeChecked(out) catch |e| return c.failed(e, "failed to close {f}", .{core.qa(dst)});
        return good;
    }

    const Result = union(enum) { ok, clone: sys.Error, read: sys.Error, write: sys.Error };
    var buf: [262144]u8 align(4096) = undefined;

    fn data(c: *Copier, in: sys.fd_t, out: sys.fd_t, st: Stat) Result {
        const out_reg = if (sys.fstat(out)) |s| s.isReg() else |_| false;
        const o = c.o;
        if (o.reflink == .always or (o.reflink == .auto and o.sparse != .always and st.isReg() and out_reg and st.size > 0)) {
            if (sys.cloneFile(in, out)) |_| return .ok else |e| {
                if (o.reflink == .always) return .{ .clone = if (e == error.ENOTTY) error.EOPNOTSUPP else e };
            }
        }
        sys.adviseSequential(in);
        const holes = out_reg and st.isReg() and o.sparse != .never and
            (o.sparse == .always or st.blocks < st.size / 512);
        if (holes) return c.sparse(in, out, st);
        if (st.isReg() and out_reg) while (true) {
            const n = sys.copyRange(in, out, 1 << 30) catch |e| switch (e) {
                error.ENOSPC, error.EDQUOT, error.EFBIG, error.EIO => return .{ .write = e },
                else => break,
            };
            // Files such as those in /proc have contents but report none here.
            if (n == 0) break;
        };
        return plain(in, out);
    }

    /// Whether `out` has all of `in`. When the source is to be removed, it must not
    /// have changed since it was `st` either.
    fn whole(in: sys.fd_t, out: sys.fd_t, st: Stat, removing: bool) sys.Error!bool {
        // Files in /proc and /sys give less than their size says; none can be moved.
        if (sys.is_linux and !removing) return true;
        const a = try sys.fstat(in);
        const b = try sys.fstat(out);
        if (!a.isReg() or !b.isReg()) return true;
        if (!removing) return b.size >= @min(a.size, st.size);
        if (a.size != st.size or a.mtime.order(st.mtime) != .eq or b.size < a.size) return false;
        // Nothing may follow what was copied.
        _ = try sys.seek(in, @intCast(b.size), .set);
        var byte: [1]u8 = undefined;
        return try sys.read(in, &byte) == 0;
    }

    fn plain(in: sys.fd_t, out: sys.fd_t) Result {
        while (true) {
            const n = sys.read(in, &buf) catch |e| return .{ .read = e };
            if (n == 0) return .ok;
            sys.writeAll(out, buf[0..n]) catch |e| return .{ .write = e };
        }
    }

    /// Copy, leaving holes where the source has them, and with sparse=always also
    /// where it has long runs of zeros.
    fn sparse(c: *Copier, in: sys.fd_t, out: sys.fd_t, st: Stat) Result {
        var pos: u64 = 0;
        var end: u64 = 0;
        // macOS does not say reliably where data is: of files its file system keeps
        // compressed, and of others it has not written out, it says there is none.
        // There, and where a file with blocks claims to have no data, all is read.
        const extents = sys.is_linux and if (sys.seek(in, 0, .data)) |_| true else |e| e == error.ENXIO and st.blocks == 0;
        if (!extents) _ = sys.seek(in, 0, .set) catch |e| return .{ .read = e };
        const zeros = c.o.sparse == .always or !extents;
        while (true) {
            var stop: u64 = std.math.maxInt(u64);
            if (extents) {
                pos = sys.seek(in, @intCast(pos), .data) catch |e| {
                    if (e == error.ENXIO) break;
                    return .{ .read = e };
                };
                stop = sys.seek(in, @intCast(pos), .hole) catch |e| return .{ .read = e };
                _ = sys.seek(in, @intCast(pos), .set) catch |e| return .{ .read = e };
            }
            _ = sys.seek(out, @intCast(pos), .set) catch |e| return .{ .write = e };
            while (pos < stop) {
                const n = sys.read(in, buf[0..@min(buf.len, stop - pos)]) catch |e| return .{ .read = e };
                if (n == 0) break;
                var i: usize = 0;
                while (i < n) {
                    const block = buf[i..@min(n, i + 4096)];
                    var len = block.len;
                    if (zeros and allZero(block)) {
                        _ = sys.seek(out, @intCast(len), .cur) catch |e| return .{ .write = e };
                    } else {
                        // Gather neighbouring blocks into one write.
                        while (i + len < n and !(zeros and allZero(buf[i + len .. @min(n, i + len + 4096)])))
                            len += @min(4096, n - i - len);
                        sys.writeAll(out, buf[i .. i + len]) catch |e| return .{ .write = e };
                    }
                    i += len;
                }
                pos += n;
            }
            end = pos;
            if (!extents) break;
        }
        sys.truncate(out, if (extents) @max(st.size, end) else end) catch |e| return .{ .write = e };
        return .ok;
    }

    // ── Attributes ──────────────────────────────────────────────────────────

    /// Give `dst` the source's times, owner and mode as asked. `fd` is an open
    /// handle on it, when there is one.
    fn finish(c: *Copier, dst: []const u8, st: Stat, fresh: bool, fd: ?sys.fd_t) bool {
        const o = c.o;
        var good = true;
        if (o.owner and !(o.symbolic or o.hard)) {
            const r = if (fd) |f| sys.fchown(f, st.uid, st.gid) else sys.chownAt(sys.cwd, dst, st.uid, st.gid, .nofollow);
            r catch |e| {
                // Only root can give files away; others keep them, minus set-id bits.
                if (e != error.EPERM and e != error.EINVAL)
                    good = c.failed(e, "failed to preserve ownership for {f}", .{core.qa(dst)});
                (if (fd) |f| sys.fchown(f, sys.keep, st.gid) else sys.chownAt(sys.cwd, dst, sys.keep, st.gid, .nofollow)) catch {};
                if (o.mode and st.mode & 0o6000 != 0 and !st.isLink()) {
                    c.setMode(dst, fd, st.mode & 0o1777) catch |x| {
                        good = c.failed(x, "preserving permissions for {f}", .{core.qa(dst)});
                    };
                    return c.setTimes(dst, st, fd) and good;
                }
            };
        }
        if (!st.isLink()) {
            const m: ?u32 = if (o.mode)
                st.perm()
            else if (!fresh)
                null
            else if (o.default_mode)
                (if (st.isDir()) @as(u32, 0o777) else 0o666) & ~c.umask
            else if (c.needsLateMode() or st.isDir())
                st.mode & 0o777 & ~c.umask
            else
                null;
            if (m) |x| {
                const keep_gid: u32 = if (st.isDir() and !o.mode) (if (sys.stat(dst)) |s| s.mode & sys.S.ISGID else |_| 0) else 0;
                c.setMode(dst, fd, x | keep_gid) catch |e| {
                    good = c.failed(e, "setting permissions for {f}", .{core.qa(dst)});
                };
            }
        }
        return c.setTimes(dst, st, fd) and good;
    }

    /// Owner before mode: a change of owner clears the set-id bits.
    fn dress(c: *Copier, dst: []const u8, fd: sys.fd_t, a: Install) bool {
        if (a.uid != sys.keep or a.gid != sys.keep) sys.fchown(fd, a.uid, a.gid) catch |e|
            return c.failed(e, "cannot change ownership of {f}", .{core.qa(dst)});
        sys.fchmod(fd, a.mode) catch |e|
            return c.failed(e, "cannot change permissions of {f}", .{core.qa(dst)});
        return true;
    }

    fn setMode(_: *Copier, dst: []const u8, fd: ?sys.fd_t, m: u32) sys.Error!void {
        return if (fd) |f| sys.fchmod(f, m) else sys.chmodAt(sys.cwd, dst, m);
    }

    fn setTimes(c: *Copier, dst: []const u8, st: Stat, fd: ?sys.fd_t) bool {
        if (!c.o.times) return true;
        const a: sys.SetTime = .{ .at = st.atime };
        const m: sys.SetTime = .{ .at = st.mtime };
        (if (fd) |f| sys.futimens(f, a, m) else sys.utimensAt(sys.cwd, dst, a, m, .nofollow)) catch |e|
            return c.failed(e, "preserving times for {f}", .{core.qa(dst)});
        return true;
    }
};

fn allZero(b: []const u8) bool {
    return std.mem.allEqual(u8, b, 0);
}

fn inCurrentDir(dst: []const u8) bool {
    const k = std.mem.lastIndexOfScalar(u8, dst, '/') orelse return true;
    const a = sys.stat(".") catch return false;
    const b = sys.stat(dst[0 .. k + 1]) catch return false;
    return a.same(b);
}

/// The last component of a path without trailing slashes; "/" for the root.
pub fn baseName(p: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, p, "/");
    if (t.len == 0) return if (p.len > 0) "/" else "";
    return t[if (std.mem.lastIndexOfScalar(u8, t, '/')) |k| k + 1 else 0..];
}

fn dirPart(p: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, p, "/");
    const k = std.mem.lastIndexOfScalar(u8, t, '/') orelse return ".";
    return t[0 .. k + 1];
}

fn isDots(p: []const u8) bool {
    const b = baseName(p);
    return std.mem.eql(u8, b, ".") or std.mem.eql(u8, b, "..");
}

/// Whether two paths are the same directory entry, however they are spelled.
fn samePath(a: []const u8, b: []const u8) bool {
    if (!std.mem.eql(u8, baseName(a), baseName(b))) return false;
    const x = sys.stat(dirPart(a)) catch return false;
    const y = sys.stat(dirPart(b)) catch return false;
    return x.same(y);
}

/// The name a backup of `dst` gets.
pub fn backupName(dst: []const u8, kind: Backup, suffix: []const u8) []const u8 {
    const d = std.mem.trimEnd(u8, dst, "/");
    if (kind != .simple) {
        const base = baseName(d);
        var top: u64 = 0;
        if (sys.Dir.open(sys.cwd, dirPart(d), .follow)) |x| {
            var it = x;
            defer it.deinit();
            while (it.nextChild() catch null) |e| {
                const n = e.name;
                if (n.len < base.len + 4 or !std.mem.startsWith(u8, n, base)) continue;
                const t = n[base.len..];
                if (t[0] != '.' or t[1] != '~' or t[t.len - 1] != '~') continue;
                top = @max(top, std.fmt.parseInt(u64, t[2 .. t.len - 1], 10) catch continue);
            }
        } else |_| {}
        if (kind == .numbered or top > 0) return std.fmt.allocPrint(core.arena, "{s}.~{d}~", .{ d, top + 1 }) catch core.oom();
    }
    return std.mem.concat(core.arena, u8, &.{ d, suffix }) catch core.oom();
}

/// The backup kind for --backup[=CONTROL] and VERSION_CONTROL.
pub fn backupKind(arg: ?[]const u8) Backup {
    const v = arg orelse core.getenv("VERSION_CONTROL") orelse return .existing;
    if (v.len == 0) return .existing;
    return core.opts.choice(Backup, if (arg != null) "backup type" else "$VERSION_CONTROL", v, &.{
        .{ "none", .none },     .{ "off", .none },
        .{ "simple", .simple }, .{ "never", .simple },
        .{ "existing", .existing }, .{ "nil", .existing },
        .{ "numbered", .numbered }, .{ "t", .numbered },
    }, 1);
}

/// The suffix for simple backups: the option, SIMPLE_BACKUP_SUFFIX, or "~".
pub fn backupSuffix(arg: ?[]const u8) []const u8 {
    const v = arg orelse core.getenv("SIMPLE_BACKUP_SUFFIX") orelse return "~";
    return if (v.len == 0 or std.mem.indexOfScalar(u8, v, '/') != null) "~" else v;
}

/// Where the operands of cp, mv and install go.
pub const Target = struct { dir: ?[]const u8 = null, files: []const []const u8, last: []const u8 = "" };

/// Work out the destination from -t, -T and the operands, with GNU's messages.
/// `dir` is set when they go into a directory, else `last` is the new name.
pub fn target(files: []const []const u8, t: ?[]const u8, no_dir: bool) Target {
    if (files.len == 0) core.usageErr(1, "missing file operand", .{});
    if (no_dir) {
        if (t != null) core.die(1, "cannot combine --target-directory (-t) and --no-target-directory (-T)", .{});
        if (files.len == 1) core.usageErr(1, "missing destination file operand after {f}", .{core.qa(files[0])});
        if (files.len > 2) core.usageErr(1, "extra operand {f}", .{core.qa(files[2])});
        return .{ .files = files[0..1], .last = files[1] };
    }
    if (t) |d| {
        const st = sys.stat(d) catch |e| core.dieErr(1, e, "target directory {f}", .{core.qa(d)});
        if (!st.isDir()) core.dieErr(1, error.ENOTDIR, "target directory {f}", .{core.qa(d)});
        return .{ .dir = d, .files = files };
    }
    if (files.len == 1) core.usageErr(1, "missing destination file operand after {f}", .{core.qa(files[0])});
    const last = files[files.len - 1];
    if (sys.stat(last)) |st| {
        if (st.isDir()) return .{ .dir = last, .files = files[0 .. files.len - 1] };
        if (files.len > 2) core.dieErr(1, error.ENOTDIR, "target {f}", .{core.qa(last)});
    } else |e| {
        if (files.len > 2) core.dieErr(1, e, "target {f}", .{core.qa(last)});
        if (e != error.ENOENT and e != error.ENOTDIR) core.dieErr(1, e, "failed to access {f}", .{core.qa(last)});
    }
    return .{ .files = files[0..1], .last = last };
}

/// The path of `src` inside the directory `dir`.
pub fn into(dir: []const u8, src: []const u8) []const u8 {
    const b = baseName(src);
    if (std.mem.eql(u8, b, ".") or std.mem.eql(u8, b, "..")) return dir;
    return core.join(dir, b);
}

test "an installed file gets the mode asked for, not its source's" {
    core.arena = std.heap.page_allocator;
    const base = core.getenvTest("TMPDIR") orelse "/tmp";
    const dir = core.join(base, try std.fmt.allocPrint(core.arena, "zcu-inst-{d}-{d}", .{ sys.getpid(), sys.now(.mono).nsec }));
    try sys.mkdirAt(sys.cwd, dir, 0o700);
    defer {
        var r: core.remove.Remover = .{ .o = .{ .recursive = true, .force = true } };
        r.remove(dir);
    }
    const src = core.join(dir, "a");
    const fd = try sys.open(src, .{ .mode = .w, .create = true, .perm = 0o644 });
    try sys.writeAll(fd, "data");
    try sys.fchmod(fd, 0o644);
    sys.close(fd);
    var c: Copier = .init(.{ .contents = true, .install = .{ .uid = sys.keep, .gid = sys.keep, .mode = 0o711 } });
    c.operand(src, core.join(dir, "b"));
    try std.testing.expect(c.ok);
    try std.testing.expectEqual(0o711, (try sys.stat(core.join(dir, "b"))).perm());
}

test "a file that claims to be one hole is copied with what it holds" {
    // On macOS this program is stored compressed: it has few blocks and no extents.
    if (sys.is_linux) return error.SkipZigTest;
    core.arena = std.heap.page_allocator;
    const base = core.getenvTest("TMPDIR") orelse "/tmp";
    const dst = core.join(base, try std.fmt.allocPrint(core.arena, "zcu-comp-{d}-{d}", .{ sys.getpid(), sys.now(.mono).nsec }));
    var c: Copier = .init(.{ .contents = true });
    c.operand("/usr/bin/true", dst);
    defer sys.unlinkAt(sys.cwd, dst) catch {};
    try std.testing.expect(c.ok);
    const in = core.input;
    try std.testing.expect(std.mem.eql(u8, try in.readFile("/usr/bin/true"), try in.readFile(dst)));
}

test "a copy counts as whole only with all of the source, unchanged" {
    core.arena = std.heap.page_allocator;
    const base = core.getenvTest("TMPDIR") orelse "/tmp";
    const dir = core.join(base, try std.fmt.allocPrint(core.arena, "zcu-whole-{d}-{d}", .{ sys.getpid(), sys.now(.mono).nsec }));
    try sys.mkdirAt(sys.cwd, dir, 0o700);
    defer {
        var r: core.remove.Remover = .{ .o = .{ .recursive = true, .force = true } };
        r.remove(dir);
    }
    const a = try sys.open(core.join(dir, "a"), .{ .mode = .rw, .create = true });
    defer sys.close(a);
    const b = try sys.open(core.join(dir, "b"), .{ .mode = .rw, .create = true });
    defer sys.close(b);
    try sys.writeAll(a, "0123456789");
    const st = try sys.fstat(a);
    try sys.writeAll(b, "01234");
    try std.testing.expect(!try Copier.whole(a, b, st, true));
    try sys.writeAll(b, "56789");
    try std.testing.expect(try Copier.whole(a, b, st, true));
    // Data that arrives after the copy must not be lost with the source.
    _ = try sys.seek(a, 0, .end);
    try sys.writeAll(a, "x");
    try std.testing.expect(!try Copier.whole(a, b, st, true));
}

test "holes stay holes and data between them is copied" {
    core.arena = std.heap.page_allocator;
    const base = core.getenvTest("TMPDIR") orelse "/tmp";
    const dir = core.join(base, try std.fmt.allocPrint(core.arena, "zcu-holes-{d}-{d}", .{ sys.getpid(), sys.now(.mono).nsec }));
    try sys.mkdirAt(sys.cwd, dir, 0o700);
    defer {
        var r: core.remove.Remover = .{ .o = .{ .recursive = true, .force = true } };
        r.remove(dir);
    }
    const src = core.join(dir, "a");
    const a = try sys.open(src, .{ .mode = .rw, .create = true });
    defer sys.close(a);
    try sys.truncate(a, 8 << 20);
    _ = try sys.seek(a, 3 << 20, .set);
    // Still in memory when it is copied, not on the disk.
    try sys.writeAll(a, "data");
    var c: Copier = .init(.{ .contents = true });
    c.operand(src, core.join(dir, "b"));
    try std.testing.expect(c.ok);
    const in = core.input;
    try std.testing.expect(std.mem.eql(u8, try in.readFile(src), try in.readFile(core.join(dir, "b"))));
    const s = try sys.stat(core.join(dir, "b"));
    try std.testing.expectEqual(8 << 20, s.size);
    // APFS fills holes of this size itself.
    if (sys.is_linux) try std.testing.expect(s.blocks < 2048);
}
