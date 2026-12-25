//! Copying and moving files and trees, for cp, mv and install.
//!
//! A failed copy is always reported and never followed by removal of its source.
//!
//! A move to another file system copies to a private name beside the destination,
//! flushes that to the disk, compares it with the original and only then renames it
//! into place; until that moment whatever was at the destination stays. `taken` then
//! says what may be removed. Such a move keeps extended attributes and ACLs. So do cp
//! and install on macOS, as Apple's do; on Linux they do not.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");
const quote = @import("quote.zig");
const moved = @import("moved.zig");
const attrs = @import("attrs.zig");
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
    /// macOS: extended attributes with resource forks and tags; access control lists
    /// and flags, with the creation date if `times`.
    attrs: bool = false,
    rules: bool = false,
    /// For install: a new file is private to its maker until the copy is complete,
    /// then gets this owner and mode through its open handle.
    install: ?Install = null,
};

/// `uid` and `gid` may be `sys.keep`.
pub const Install = struct { uid: u32, gid: u32, mode: u32 };

const Id = moved.Id;
const idOf = moved.idOf;

pub const Copier = struct {
    o: Options,
    ok: bool = true,
    umask: u32,
    /// Where each multiply linked source file went, to link its other names to.
    linked: std.AutoHashMapUnmanaged(Id, Linked) = .empty,
    /// Files made for this command line, which it must not overwrite again.
    made: std.AutoHashMapUnmanaged(Id, Made) = .empty,
    /// Counts the operands.
    op: u32 = 0,
    /// Sources already named on the command line.
    seen: std.AutoHashMapUnmanaged(Id, []const u8) = .empty,
    /// Source directories being copied, to notice a copy into itself.
    root_dst: ?Id = null,
    top_src: []const u8 = "",
    top_dst: []const u8 = "",
    into_self: bool = false,
    /// The operand could not be renamed and was copied to another file system.
    crossed: bool = false,
    /// While that copy is being made, its private name and the one it will get.
    stage: ?Stage = null,
    /// What has been copied under the private name.
    list: std.ArrayListUnmanaged(Took) = .empty,
    /// The originals of this operand that may go, for `remove`.
    taken: moved.Moved = .{},
    /// The first file with an attribute that the other file system cannot hold.
    lost: ?[]const u8 = null,
    /// The folders that a move goes from and to, as they were at first.
    from: ?moved.Place = null,
    to: ?moved.Place = null,
    /// Set once a disk went away. Stop then.
    away: ?Away = null,
    /// All such files of this operand.
    short: std.StringHashMapUnmanaged(void) = .empty,
    /// The attributes of the file being copied, before that began.
    mark: ?attrs.Mark = null,

    /// Which of the two disks went, and its folder, or "" if that is not known.
    pub const Away = struct { side: enum { from, to, unknown }, path: []const u8 = "" };
    const Linked = struct { path: []const u8, op: u32, st: Stat };
    const Made = struct { op: u32, src: Id };
    const Stage = struct { temp: []const u8, final: []const u8 };
    const Took = struct { src: []const u8, dst: []const u8, st: Stat, companion: bool = false, mark: ?attrs.Mark = null };

    pub fn init(o: Options) Copier {
        return .{ .o = o, .umask = sys.getUmask() };
    }

    /// The name a path under the private name will have.
    fn shown(c: *const Copier, p: []const u8) []const u8 {
        const g = c.stage orelse return p;
        if (!std.mem.startsWith(u8, p, g.temp)) return p;
        return if (p.len == g.temp.len) g.final else std.mem.concat(core.arena, u8, &.{ g.final, p[g.temp.len..] }) catch core.oom();
    }

    /// Whether a disk of this move has gone, which makes the rest pointless.
    fn lostDisk(c: *Copier, e: anyerror) bool {
        if (!c.o.move or c.away != null) return c.away != null;
        if (c.to) |p| if (p.isGone()) {
            c.away = .{ .side = .to, .path = p.path };
        };
        if (c.away == null) if (c.from) |p| if (p.isGone()) {
            c.away = .{ .side = .from, .path = p.path };
        };
        // The device can be gone before its folder is.
        if (c.away == null and moved.Place.says(e)) c.away = .{ .side = .unknown };
        return c.away != null;
    }

    fn failed(c: *Copier, e: anyerror, comptime fmt: []const u8, args: anytype) bool {
        if (c.lostDisk(e)) {
            c.ok = false;
            return false;
        }
        if (c.stage == null or !moved.interrupted()) core.fail(e, fmt, args);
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
        c.op += 1;
        c.root_dst = null;
        c.into_self = false;
        if (c.onlyBackup(src, dst)) return;
        _ = c.one(src, dst, true, null, null);
        c.tellLost();
    }

    /// Move one operand. True when a copy was made and what `taken` lists must now go.
    pub fn move(c: *Copier, src: []const u8, dst: []const u8) bool {
        c.op += 1;
        c.root_dst = null;
        c.into_self = false;
        c.crossed = false;
        c.from = c.homeOf(src) orelse c.from;
        if (c.to == null) c.to = moved.Place.of(dirPart(dst));
        const done = c.one(src, dst, true, null, null);
        if (c.crossed) moved.releaseSignals();
        return done and c.crossed;
    }

    /// The folder that tells whether the disk with `src` is still there.
    fn homeOf(c: *const Copier, src: []const u8) ?moved.Place {
        const parent = dirPart(src);
        const known = if (c.from) |p| std.mem.eql(u8, p.path, parent) else false;
        const above = if (known) c.from else moved.Place.of(parent);
        const st = sys.lstat(src) catch return above;
        // The top folder of a disk is on another one than the folder above it.
        if (st.isDir() and (above == null or above.?.dev != st.dev())) return moved.Place.of(src) orelse above;
        return above;
    }

    /// Forget files that have been removed: others may get their numbers.
    pub fn settled(c: *Copier) void {
        for (c.taken.gone.items) |id| {
            _ = c.linked.remove(id);
            _ = c.seen.remove(id);
        }
        c.taken = .{};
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
        if (c.stage != null and moved.interrupted()) return c.failed(error.EINTR, "{f}", .{core.qa(src)});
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
            else => return c.failed(e, "cannot stat {f}", .{core.qa(c.shown(dst))}),
        };
        const old_link = old;
        if (old != null and old.?.isLink() and !on_link) {
            old = sys.stat(dst) catch |e| blk: {
                if (e == error.ENOENT and core.getenv("POSIXLY_CORRECT") == null)
                    return c.refuse("not writing through dangling symlink {f}", .{core.qa(c.shown(dst))});
                if (e != error.ENOENT) return c.failed(e, "cannot stat {f}", .{core.qa(c.shown(dst))});
                break :blk null;
            };
        }

        var backup: ?[]const u8 = null;
        if (old) |d| {
            if (o.move and !o.exchange and st.same(d) and !std.mem.eql(u8, baseName(src), baseName(dst)) and samePath(src, dst)) {
                // Another spelling of the same name, where case does not matter.
                sys.renameAt(sys.cwd, src, sys.cwd, dst, .replace) catch |e|
                    return c.failed(e, "cannot move {f} to {f}", .{ core.qa(src), core.qa(c.shown(dst)) });
                c.say("renamed ", src, dst, null);
                return true;
            }
            if (!c.mayMeet(src, dst, st, d, old_link.?, top, on_link, parents)) return false;
            if (o.overwrite == .skip and !st.isDir()) return true;
            switch (c.sameFile(src, dst, st, d, old_link.?, follow)) {
                .different => {},
                .same => return c.refuse("{f} and {f} are the same file", .{ core.qa(src), core.qa(c.shown(dst)) }),
                .nothing => return true,
            }
            const merge = st.isDir() and d.isDir() and !o.move;
            if (!merge and !c.mayReplace(dst, st, d)) return false;
            if (!o.exchange) {
                if (!st.isDir() and d.isDir()) {
                    if (o.backup == .none or !o.move)
                        return c.refuse("cannot overwrite directory {f} with non-directory {f}", .{ core.qa(c.shown(dst)), core.qa(src) });
                }
                if (st.isDir() and !d.isDir() and !(old_link.?.isLink() and d.isDir())) {
                    // `cp -r dir link-to-dir` keeps the link and fills its target.
                    const through = if (sys.stat(dst)) |t| t.isDir() else |_| false;
                    if (!(through and !o.move and old_link.?.isLink()) and (o.backup == .none or !o.move))
                        return c.refuse("cannot overwrite non-directory {f} with directory {f}", .{ core.qa(c.shown(dst)), core.qa(src) });
                }
                if (!st.isDir() and c.made.contains(idOf(old_link.?)) and o.backup != .numbered)
                    return c.refuse("will not overwrite just-created {f} with {f}", .{ core.qa(c.shown(dst)), core.qa(src) });
            }
            if (o.backup != .none and !merge and !isDots(dst)) {
                const b = backupName(dst, o.backup, o.suffix);
                const clash = if (sys.lstat(b)) |x| x.same(st) else |_| false;
                if (clash) return c.refuse("backing up {f} might destroy source;  {f} not {s}", .{ core.qa(c.shown(dst)), core.qa(src), if (o.move) "moved" else "copied" });
                if (o.move and !c.mayTakeName(dst, b)) return false;
                sys.renameAt(sys.cwd, dst, sys.cwd, b, .replace) catch |e|
                    return c.failed(e, "cannot backup {f}", .{core.qa(c.shown(dst))});
                backup = b;
                old = null;
            } else if (!merge and !d.isDir() and !o.move and !o.attributes_only and
                (o.remove_dest or (o.links and old_link.?.nlink > 1) or (!st.isReg() and !o.contents and !st.isDir())))
            {
                if (!(st.isDir())) {
                    sys.unlinkAt(sys.cwd, dst) catch |e| if (e != error.ENOENT)
                        return c.failed(e, "cannot remove {f}", .{core.qa(c.shown(dst))});
                    if (o.verbose) core.out.print("removed {f}\n", .{core.qa(c.shown(dst))});
                    old = null;
                }
            }
        }

        const done = c.make(src, dst, st, old, on_link, backup, top, dev, parents);
        if (!done) if (backup) |b| {
            // Put the original back when its replacement could not be made.
            // For install that goes even when part of the new file is there.
            sys.renameAt(sys.cwd, b, sys.cwd, dst, if (o.install != null) .replace else .noreplace) catch |e| switch (e) {
                error.EEXIST => {},
                error.ENOSYS, error.EINVAL => if (sys.lstat(dst)) |_| {} else |_| {
                    sys.renameAt(sys.cwd, b, sys.cwd, dst, .replace) catch |x| core.fail(x, "cannot un-backup {f}", .{core.qa(c.shown(dst))});
                },
                else => core.fail(e, "cannot un-backup {f}", .{core.qa(c.shown(dst))}),
            };
        };
        if (done) if (sys.lstat(dst)) |d| {
            const m: Made = .{ .op = c.op, .src = idOf(st) };
            c.made.put(core.arena, idOf(d), m) catch core.oom();
            // Written through a link that was there.
            if (d.isLink() and !st.isLink()) if (sys.stat(dst)) |t|
                c.made.put(core.arena, idOf(t), m) catch core.oom()
            else |_| {};
        } else |_| {};
        return done;
    }

    /// Whether `src` may go where `d` is, given what this command has made. Names that
    /// differ in case or in how letters are composed can be one name at the
    /// destination, where the second would destroy the first or be written through it.
    fn mayMeet(c: *Copier, src: []const u8, dst: []const u8, st: Stat, d: Stat, dl: Stat, top: bool, on_link: bool, parents: ?*const Parent) bool {
        const by_name = c.made.get(idOf(dl));
        if (dl.isLink() and by_name != null and (st.isDir() or !on_link))
            return c.refuse("will not copy {f} through just-created symlink {f}", .{ core.qa(src), core.qa(c.shown(dst)) });
        if (top) return true;
        const clash = "will not overwrite just-created {f} with {f}";
        // Whatever is in a directory made a moment ago was made from another name in
        // the same source. This needs no file numbers, which FAT changes.
        if (parents) |p| if (p.fresh) return c.refuse(clash, .{ core.qa(c.shown(dst)), core.qa(src) });
        const m = by_name orelse c.made.get(idOf(d)) orelse return true;
        // Trees named one after the other may be merged, as GNU's cp does.
        if (m.op != c.op) return true;
        // Two names at the destination that were linked before may both be written
        // from names that are linked too.
        if (!d.isDir() and d.nlink > 1 and std.meta.eql(m.src, idOf(st))) return true;
        return c.refuse(clash, .{ core.qa(c.shown(dst)), core.qa(src) });
    }

    fn say(c: *Copier, prefix: []const u8, src: []const u8, dst: []const u8, backup: ?[]const u8) void {
        if (!c.o.verbose) return;
        core.out.print("{s}{f} -> {f}", .{ prefix, core.qa(src), core.qa(c.shown(dst)) });
        if (backup) |b| core.out.print(" (backup: {f})", .{core.qa(b)});
        core.out.byte('\n');
    }

    /// Create `dst` from `src`. `old` is what is at `dst` and will be written over.
    fn make(c: *Copier, src: []const u8, dst: []const u8, st: Stat, old: ?Stat, on_link: bool, backup: ?[]const u8, top: bool, dev: ?u64, parents: ?*const Parent) bool {
        if (c.o.move and top) switch (c.rename(src, dst, st, old, backup)) {
            .done => return true,
            .failed => return false,
            .copy => return c.cross(src, dst, st, old, backup),
        };
        return c.create(src, dst, st, old, on_link, backup, top, dev, parents);
    }

    fn create(c: *Copier, src: []const u8, dst: []const u8, st: Stat, old: ?Stat, on_link: bool, backup: ?[]const u8, top: bool, dev: ?u64, parents: ?*const Parent) bool {
        const o = c.o;
        const linking = (o.links or o.move) and !st.isDir() and st.nlink > 1 or (o.links and top and !st.isDir());
        if (linking) if (c.linked.get(idOf(st))) |l| if (l.st.size == st.size and l.st.mtime.order(st.mtime) == .eq) {
            const first = if (c.stage != null and l.op == c.op)
                std.mem.concat(core.arena, u8, &.{ c.stage.?.temp, l.path[c.stage.?.final.len..] }) catch core.oom()
            else
                l.path;
            sys.linkAt(sys.cwd, first, sys.cwd, dst, .nofollow) catch |err| {
                const again = err == error.EEXIST and blk: {
                    const x = sys.lstat(first) catch break :blk false;
                    const y = sys.lstat(dst) catch break :blk false;
                    if (x.same(y)) break :blk true;
                    sys.unlinkAt(sys.cwd, dst) catch {};
                    sys.linkAt(sys.cwd, first, sys.cwd, dst, .nofollow) catch break :blk false;
                    break :blk true;
                };
                if (!again) return c.failed(err, "cannot create hard link {f} to {f}", .{ core.qa(c.shown(dst)), core.qa(l.path) });
            };
            if (c.stage != null and st.isReg() and !c.markOf(src)) return false;
            c.say("", src, dst, backup);
            c.took(src, dst, st);
            return true;
        };
        if (!c.build(src, dst, st, old, on_link, backup, dev, parents)) return false;
        // Only a file that is all there may be linked to.
        if (linking) c.linked.put(core.arena, idOf(st), .{ .path = core.dupe(c.shown(dst)), .op = c.op, .st = st }) catch core.oom();
        if (!st.isDir()) c.took(src, dst, st);
        return true;
    }

    fn build(c: *Copier, src: []const u8, dst: []const u8, st: Stat, old: ?Stat, on_link: bool, backup: ?[]const u8, dev: ?u64, parents: ?*const Parent) bool {
        const o = c.o;
        if (st.isDir()) return c.directory(src, dst, st, old, dev orelse st.dev(), parents);
        c.say(if (o.move) "copied " else "", src, dst, backup);
        if (o.symbolic) {
            // A relative target only works from the directory it is relative to.
            if (src[0] != '/' and !inCurrentDir(dst))
                return c.refuse("{f}: can make relative symbolic links only in current directory", .{core.qf(c.shown(dst))});
            return c.link(src, dst, .symbolic);
        }
        if (o.hard) return c.link(src, dst, .hard);
        if (st.isLink()) {
            var b: [4096]u8 = undefined;
            const t = sys.readlinkAt(sys.cwd, src, &b) catch |e|
                return c.failed(e, "cannot read symbolic link {f}", .{core.qa(src)});
            sys.symlinkAt(t, sys.cwd, dst) catch |e|
                return c.failed(e, "cannot create symbolic link {f}", .{core.qa(c.shown(dst))});
            if (c.takesAttrs()) sys.linkAttrs(src, dst) catch {
                c.lost = c.lost orelse src;
            };
            return c.finish(dst, st, true, null);
        }
        if (st.isReg() or o.contents) return c.regular(src, dst, st, old, on_link);
        const m = st.mode & (sys.S.IFMT | 0o777);
        sys.mknodAt(sys.cwd, dst, if (c.needsLateMode()) st.mode & (sys.S.IFMT | 0o700) else m, st.rdev_major, st.rdev_minor) catch |e|
            return c.failed(e, "cannot create {s} {f}", .{ if (st.kind() == sys.S.IFIFO) "fifo" else "special file", core.qa(c.shown(dst)) });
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
                sys.unlinkAt(sys.cwd, dst) catch |x| return c.failed(x, "cannot remove {f}", .{core.qa(c.shown(dst))});
                if (S.go(src, dst, kind, f)) |_| return true else |_| {}
            }
            return c.failed(e, "cannot create {s} link {f} to {f}", .{ if (kind == .hard) "hard" else "symbolic", core.qa(c.shown(dst)), core.qa(src) });
        };
        return true;
    }

    // ── Moving ──────────────────────────────────────────────────────────────

    /// Whether nothing of others is lost if `src` gets the name `dst`.
    fn mayTakeName(c: *Copier, src: []const u8, dst: []const u8) bool {
        const beside = moved.besideOther(sys.cwd, std.mem.trimEnd(u8, dst, "/")) catch |e|
            return c.failed(e, "cannot look beside {f}", .{core.qa(dst)});
        if (beside) |other| if (!moved.isLeftOver(other))
            return c.refuse("cannot move {f} to {f}, as macOS would overwrite {f}, which is a file of its own", .{ core.qa(src), core.qa(dst), core.qa(other) });
        return true;
    }

    fn rename(c: *Copier, src: []const u8, dst: []const u8, st: Stat, old: ?Stat, backup: ?[]const u8) enum { done, copy, failed } {
        if (!c.mayTakeName(src, dst)) return .failed;
        const how: sys.Rename = if (c.o.exchange) .exchange else if (old == null) .noreplace else .replace;
        var r = sys.renameAt(sys.cwd, src, sys.cwd, dst, how);
        if (how == .noreplace) if (r) |_| {} else |e| switch (e) {
            // Kernels and file systems without the flag: the earlier look has to do.
            error.ENOSYS, error.EINVAL => r = sys.renameAt(sys.cwd, src, sys.cwd, dst, .replace),
            else => {},
        };
        r catch |e| {
            if (e == error.EXDEV and !c.o.no_copy and !c.o.exchange) return .copy;
            if (e == error.EINVAL and st.isDir() and !c.o.exchange) {
                _ = c.refuse("cannot move {f} to a subdirectory of itself, {f}", .{ core.qa(src), core.qa(c.shown(dst)) });
            } else if (c.o.exchange) {
                _ = c.failed(e, "cannot exchange {f} and {f}", .{ core.qa(src), core.qa(c.shown(dst)) });
            } else if ((e == error.ENOTEMPTY or e == error.EEXIST) and old != null) {
                _ = c.failed(e, "cannot overwrite {f}", .{core.qa(c.shown(dst))});
            } else _ = c.failed(e, "cannot move {f} to {f}", .{ core.qa(src), core.qa(c.shown(dst)) });
            return .failed;
        };
        c.say(if (c.o.exchange) "exchanged " else "renamed ", src, dst, backup);
        return .done;
    }

    const blocked = "inter-device move failed: {f} to {f}; unable to remove target";

    /// Copy an operand that is on another file system and put the copy in place.
    fn cross(c: *Copier, src: []const u8, dst: []const u8, st: Stat, old: ?Stat, backup: ?[]const u8) bool {
        if (!st.isDir() and dst.len > 0 and dst[dst.len - 1] == '/')
            return c.failed(error.ENOTDIR, "cannot create regular file {f}", .{core.qa(dst)});
        const parent = dirPart(dst);
        if (old) |d| {
            const no: ?sys.Error = if (d.isDir() and !isEmpty(dst)) error.ENOTEMPTY else if (sys.access(sys.cwd, parent, .{ .w = true, .x = true })) |_| null else |e| e;
            if (no) |e| return c.failed(e, blocked, .{ core.qa(src), core.qa(dst) });
        }
        // A folder that cannot be opened cannot be flushed, so better know it now.
        if (sys.open(parent, .{ .directory = true })) |d| sys.close(d) else |e|
            return c.failed(e, "cannot open {f}, which a move from another file system needs", .{core.qa(parent)});
        var r: [8]u8 = undefined;
        sys.random(&r) catch |e| return c.failed(e, "cannot choose a temporary name", .{});
        const temp = core.join(parent, std.fmt.allocPrint(core.arena, ".{s}-{x}", .{ core.name, std.mem.readInt(u64, &r, .little) }) catch core.oom());

        c.crossed = true;
        c.list.clearRetainingCapacity();
        c.taken = .{ .home = c.from, .to = c.to };
        c.lost = null;
        c.short = .empty;
        moved.holdSignals();
        c.stage = .{ .temp = temp, .final = std.mem.trimEnd(u8, dst, "/") };
        const good = c.create(src, temp, st, null, true, backup, true, null, null) and c.verify() and c.commit(src, dst, old);
        if (!good) c.discard();
        c.stage = null;
        if (good) c.tellLost();
        return good;
    }

    fn tellLost(c: *Copier) void {
        if (c.lost) |f| core.warn("warning: attributes or access rules of {f} have no place on the other file system and are not kept", .{core.qa(f)});
        c.lost = null;
    }

    fn markOf(c: *Copier, src: []const u8) bool {
        const fd = sys.open(src, .{ .nofollow = true, .nonblock = true }) catch |e| return c.failed(e, "cannot open {f} for reading", .{core.qa(src)});
        defer sys.close(fd);
        return c.markFd(src, fd);
    }

    fn markFd(c: *Copier, src: []const u8, fd: sys.fd_t) bool {
        c.mark = attrs.mark(fd) catch |e| return c.failed(e, "cannot read the attributes of {f}", .{core.qa(src)});
        return true;
    }

    /// Note a copy for `verify`.
    fn took(c: *Copier, src: []const u8, dst: []const u8, st: Stat) void {
        if (c.stage != null) c.list.append(core.arena, .{ .src = src, .dst = dst, .st = st, .mark = c.mark }) catch core.oom();
        c.mark = null;
    }

    /// Flush the copies to the disk and compare them with the originals, which must
    /// not have changed since they were read. Fills `taken`.
    fn verify(c: *Copier) bool {
        // Writing everything at once first makes the flushes one by one cheap. They
        // report errors on every kernel, which this does not.
        if (sys.is_linux) if (sys.open(dirPart(c.stage.?.temp), .{ .directory = true })) |d| {
            sys.syncfs(d) catch {};
            sys.close(d);
        } else |_| {};
        var checked: std.AutoHashMapUnmanaged(Id, Stat) = .empty;
        for (c.list.items) |t| {
            if (moved.interrupted()) return c.failed(error.EINTR, "{f}", .{core.qa(t.src)});
            const final = core.dupe(c.shown(t.dst));
            var now = t.st;
            if (t.st.isDir()) {
                sys.flushDirAs(t.dst, final) catch |e| return c.failed(e, "error writing {f}", .{core.qa(final)});
                const in = sys.open(t.src, .{ .directory = true, .nofollow = true }) catch |e|
                    return c.failed(e, "cannot open {f} for reading", .{core.qa(t.src)});
                defer sys.close(in);
                const out = sys.open(t.dst, .{ .directory = true, .nofollow = true }) catch |e|
                    return c.failed(e, "cannot check the copy of {f}", .{core.qa(t.src)});
                defer sys.close(out);
                if (!c.dressed(t.src, in, out)) return false;
            } else if (!t.st.isReg() or t.companion) {
                now = sys.lstat(t.src) catch |e| return c.failed(e, "cannot stat {f}", .{core.qa(t.src)});
                if (!c.quiet(t.src, now, t.st)) return c.changed(t.src);
            } else if (if (t.st.nlink > 1) checked.get(idOf(t.st)) else null) |x| {
                // Another name of a file that has been compared.
                now = x;
            } else {
                const in = sys.open(t.src, .{ .nofollow = true, .nonblock = true }) catch |e|
                    return c.failed(e, "cannot open {f} for reading", .{core.qa(t.src)});
                defer sys.close(in);
                const out = sys.open(t.dst, .{ .nofollow = true, .nonblock = true }) catch |e|
                    return c.failed(e, "cannot check the copy of {f}", .{core.qa(t.src)});
                defer sys.close(out);
                sys.fsync(out) catch |e| return c.failed(e, "error writing {f}", .{core.qa(final)});
                // What is compared should come from the disk.
                sys.dropCache(out, 0, 0);
                const equal = moved.sameContents(in, out) catch |e|
                    return c.failed(e, "cannot check the copy of {f}", .{core.qa(t.src)});
                now = sys.fstat(in) catch |e| return c.failed(e, "cannot fstat {f}", .{core.qa(t.src)});
                if (!c.quiet(t.src, now, t.st)) return c.changed(t.src);
                if (t.mark) |m| {
                    const x = attrs.mark(in) catch |e| return c.failed(e, "cannot read the attributes of {f}", .{core.qa(t.src)});
                    if (!std.mem.eql(u8, &m, &x)) return c.changed(t.src);
                }
                if (!c.dressed(t.src, in, out)) return false;
                if (!equal) return c.refuse("copy of {f} differs from it; the original is kept", .{core.qa(t.src)});
                checked.put(core.arena, idOf(now), now) catch core.oom();
            }
            c.taken.put(t.src, .{ .st = now, .dst = final, .companion = t.companion, .mark = t.mark });
        }
        return true;
    }

    /// Whether a copy has the attributes of its original, but for what the other file
    /// system cannot hold, which has been noted.
    fn dressed(c: *Copier, src: []const u8, in: sys.fd_t, out: sys.fd_t) bool {
        if (c.short.contains(src)) return true;
        const all = attrs.arrived(in, out) catch |e| return c.failed(e, "cannot check the attributes of the copy of {f}", .{core.qa(src)});
        return all or c.refuse("the copy of {f} lacks some of its attributes; the original is kept", .{core.qa(src)});
    }

    /// Whether nothing at all has happened to a file. Attributes are not compared
    /// again, but a change of one shows in the status time. Only FAT may have given
    /// the file another number.
    fn quiet(c: *Copier, path: []const u8, a: Stat, b: Stat) bool {
        return (a.same(b) or c.taken.renumbered(path)) and moved.unchanged(a, b) and a.ctime.order(b.ctime) == .eq;
    }

    fn changed(c: *Copier, src: []const u8) bool {
        return c.refuse("{f} changed while it was being copied; the original is kept", .{core.qa(src)});
    }

    /// Give the finished copy its name, replacing what is there only now.
    fn commit(c: *Copier, src: []const u8, dst: []const u8, old: ?Stat) bool {
        const g = c.stage.?;
        const unsure = "error writing {f}";
        if (old) |was| {
            // The old contents must not go before the new ones are safe.
            sys.flushDir(dirPart(g.temp)) catch |e| return c.failed(e, unsure, .{core.qa(dst)});
            const now = sys.lstat(g.final) catch |e| return c.failed(e, "cannot stat {f}", .{core.qa(dst)});
            if (!now.same(was)) return c.refuse("{f} was replaced in the meantime; {f} is kept", .{ core.qa(dst), core.qa(src) });
        }
        const how: sys.Rename = if (old == null) .noreplace else .replace;
        sys.renameAt(sys.cwd, g.temp, sys.cwd, g.final, how) catch |e| {
            const plain_rename = how == .noreplace and (e == error.ENOSYS or e == error.EINVAL);
            const x: sys.Error = if (!plain_rename)
                e
            else if (sys.lstat(g.final)) |_|
                error.EEXIST
            else |_| if (sys.renameAt(sys.cwd, g.temp, sys.cwd, g.final, .replace)) |_| return c.placed(src, dst) else |y| y;
            return if (old != null)
                c.failed(x, blocked, .{ core.qa(src), core.qa(dst) })
            else
                c.failed(x, "cannot move {f} to {f}", .{ core.qa(src), core.qa(dst) });
        };
        return c.placed(src, dst);
    }

    fn placed(c: *Copier, src: []const u8, dst: []const u8) bool {
        const g = c.stage.?;
        // From here on there is nothing left to discard.
        c.stage = null;
        if (!sys.is_linux) {
            // A list may forbid renaming, so the outermost one comes last.
            const st = sys.lstat(g.final) catch |e| return c.failed(e, "cannot stat {f}", .{core.qa(dst)});
            if ((st.isReg() or st.isDir()) and !c.carry(src, g.final, .rules)) return false;
        }
        sys.flushDir(dirPart(g.final)) catch |e| return c.failed(e, "error writing {f}", .{core.qa(dst)});
        // Two mounts can lead to one place, as an overlay and its upper layer do. Then
        // the name of the original leads to the copy that has just taken its place.
        if (c.taken.items.get(src)) |i| {
            // The copy is complete and flushed, even if a disk is gone by now.
            const a = sys.lstat(src) catch |e| return c.failed(e, "cannot stat {f}", .{core.qa(src)}) or c.away != null;
            const b = sys.lstat(g.final) catch |e| return c.failed(e, "cannot stat {f}", .{core.qa(dst)}) or c.away != null;
            if (!a.same(i.st) and !c.taken.renumbered(src) and a.ino == b.ino and moved.unchanged(a, b))
                return c.refuse("{f} and {f} are the same file; it stays", .{ core.qa(src), core.qa(dst) });
        }
        return true;
    }

    /// Remove an unfinished copy, unless its disk is gone, and forget what was made for it.
    fn discard(c: *Copier) void {
        const g = c.stage orelse return;
        if (c.away) |a| if (a.side == .to) return;
        for (c.list.items) |t| if (t.st.isDir()) sys.chmodNoFollowAt(sys.cwd, t.dst, 0o700) catch {};
        var r: core.remove.Remover = .{ .o = .{ .recursive = true, .force = true, .once = c.away != null } };
        r.remove(g.temp);
        // The maps are small next to the copy that failed.
        var again = true;
        while (again) {
            again = false;
            var l = c.linked.iterator();
            while (l.next()) |e| if (e.value_ptr.op == c.op) {
                _ = c.linked.remove(e.key_ptr.*);
                again = true;
                break;
            };
        }
        again = true;
        while (again) {
            again = false;
            var m = c.made.iterator();
            while (m.next()) |e| if (e.value_ptr.op == c.op) {
                _ = c.made.remove(e.key_ptr.*);
                again = true;
                break;
            };
        }
    }

    fn takesAttrs(c: *const Copier) bool {
        return c.stage != null or (!sys.is_linux and c.o.attrs);
    }

    /// The rules that `dst` gets from its original at this point, if any.
    fn takesRules(c: *const Copier, dst: []const u8) ?attrs.Part {
        if (c.stage) |g| {
            // The outermost copy gets them only once it is in place.
            return if (!sys.is_linux and std.mem.eql(u8, dst, g.temp)) null else .rules;
        }
        if (sys.is_linux or !c.o.rules) return null;
        return if (c.o.times) .rules else .rules_dateless;
    }

    /// Copy attributes between two files or directories by name.
    fn carry(c: *Copier, src: []const u8, dst: []const u8, part: attrs.Part) bool {
        const in = sys.open(src, .{ .nofollow = c.o.move, .nonblock = true }) catch |e| return c.failed(e, "cannot open {f} for reading", .{core.qa(src)});
        defer sys.close(in);
        const out = sys.open(dst, .{ .nofollow = c.o.move, .nonblock = true }) catch |e| return c.failed(e, "cannot open {f}", .{core.qa(c.shown(dst))});
        defer sys.close(out);
        return c.carryFd(src, in, out, part);
    }

    fn carryFd(c: *Copier, src: []const u8, in: sys.fd_t, out: sys.fd_t, part: attrs.Part) bool {
        const all = attrs.copy(in, out, part) catch |e| if (e == error.EPERM and moved.companionOf(baseName(src)) != null)
            // macOS gives a file with such a name no attributes of its own.
            true
        else
            return c.failed(e, "cannot copy the attributes of {f}{s}", .{ core.qa(src), if (c.o.move) "; the original is kept" else "" });
        if (!all) {
            c.lost = c.lost orelse src;
            c.short.put(core.arena, src, {}) catch core.oom();
        }
        return true;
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
            .skip_fail => return c.refuse("not replacing {f}", .{core.qa(c.shown(dst))}),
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
        const yes = if (protected) core.remove.ask("replace {f}, overriding mode {o:0>4} ({s})? ", .{ core.qa(c.shown(dst)), d.perm(), core.mode.text(d.perm()) }) else core.remove.ask("overwrite {f}? ", .{core.qa(c.shown(dst))});
        if (!yes) c.ok = false;
        return yes;
    }

    // ── Directories ─────────────────────────────────────────────────────────

    /// A source directory being copied. `fresh`: its copy was made for it.
    const Parent = struct { id: Id, up: ?*const Parent, fresh: bool };

    fn directory(c: *Copier, src: []const u8, dst: []const u8, st: Stat, old: ?Stat, dev: u64, parents: ?*const Parent) bool {
        var up = parents;
        while (up) |p| : (up = p.up) if (std.meta.eql(p.id, idOf(st)))
            return c.refuse("cannot copy cyclic symbolic link {f}", .{core.qa(src)});
        if (parents != null and c.root_dst != null and std.meta.eql(c.root_dst.?, idOf(st))) {
            // The destination has turned up inside the source: stop here, or the copy
            // would never end.
            c.into_self = true;
            return c.refuse("cannot copy a directory, {f}, into itself, {f}", .{ core.qa(c.top_src), core.qa(c.shown(c.top_dst)) });
        }
        // Removing the original would empty whatever is mounted there.
        if (c.stage != null and st.dev() != dev)
            return c.refuse("cannot move {f}: another file system is mounted there", .{core.qa(src)});
        const fresh = old == null;
        if (fresh) {
            // The owner needs full access while the contents arrive.
            sys.mkdirAt(sys.cwd, dst, if (c.needsLateMode()) 0o700 else (st.mode & 0o777) | 0o700) catch |e|
                return c.failed(e, "cannot create directory {f}", .{core.qa(c.shown(dst))});
            if (c.o.move) {
                if (c.o.verbose) core.out.print("created directory {f}\n", .{core.qa(c.shown(dst))});
            } else c.say("", src, dst, null);
        }
        if (c.stage != null and !c.markOf(src)) return false;
        c.took(src, dst, st);
        const made = sys.stat(dst) catch |e| return c.failed(e, "cannot stat {f}", .{core.qa(c.shown(dst))});
        if (parents == null) {
            c.root_dst = idOf(made);
            c.top_src = src;
            c.top_dst = dst;
        }
        var good = true;
        if (!(c.o.one_fs and st.dev() != dev)) {
            const here: Parent = .{ .id = idOf(st), .up = parents, .fresh = fresh };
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
                if (c.stage) |g| if (std.mem.eql(u8, n.s, baseName(g.temp))) {
                    // Another mount leads from the destination back into the source.
                    c.into_self = true;
                    return c.refuse("cannot move a directory, {f}, into itself, {f}", .{ core.qa(c.top_src), core.qa(g.final) });
                };
                if (moved.companionOf(n.s)) |of| if (c.takesAttrs() and !c.o.hard and !c.o.symbolic) {
                    const p = core.join(src, n.s);
                    const beside = for (names.items) |o| {
                        if (std.mem.eql(u8, o.s, of)) break true;
                    } else false;
                    if (beside and moved.besideFiles(p) and moved.holdsAttributes(p, core.join(src, of))) {
                        // The file it belongs to takes along what it holds.
                        if (c.stage == null) continue;
                        const x = sys.lstat(p) catch |e| {
                            good = c.failed(e, "cannot stat {f}", .{core.qa(p)});
                            continue;
                        };
                        c.list.append(core.arena, .{ .src = p, .dst = core.join(dst, n.s), .st = x, .companion = true }) catch core.oom();
                        continue;
                    }
                };
                if (!c.one(core.join(src, n.s), core.join(dst, n.s), false, dev, &here)) good = false;
                if (c.into_self or c.away != null) return false;
            }
        }
        if (!good and c.stage != null) return false;
        if (c.takesAttrs() and !c.carry(src, dst, .contents)) good = false;
        if (!c.finish(dst, st, fresh, null)) good = false;
        if (c.takesRules(dst)) |p| if (!c.carry(src, dst, p)) {
            good = false;
        };
        return good;
    }

    /// Whether a later step sets the mode, so that creation should be restrictive.
    fn needsLateMode(c: *Copier) bool {
        return c.o.mode or c.o.owner or c.takesAttrs();
    }

    // ── Regular files ───────────────────────────────────────────────────────

    fn regular(c: *Copier, src: []const u8, dst: []const u8, st0: Stat, old: ?Stat, on_link: bool) bool {
        const o = c.o;
        const in = sys.open(src, .{ .nofollow = !o.contents and o.deref == .never }) catch |e|
            return c.failed(e, "cannot open {f} for reading", .{core.qa(src)});
        defer sys.close(in);
        const st = sys.fstat(in) catch |e| return c.failed(e, "cannot fstat {f}", .{core.qa(src)});
        if (!st.same(st0) and !(c.stage != null and c.quiet(src, st, st0)))
            return c.refuse("skipping file {f}, as it was replaced while being copied", .{core.qa(src)});

        var fresh = old == null;
        var out: sys.fd_t = -1;
        if (old) |was| {
            // Emptied only once it is known to be the file that was looked at.
            out = sys.open(dst, .{ .mode = .w, .nofollow = on_link }) catch |e| blk: {
                if (!o.force) return c.failed(e, "cannot create regular file {f}", .{core.qa(c.shown(dst))});
                sys.unlinkAt(sys.cwd, dst) catch |x| return c.failed(x, "cannot remove {f}", .{core.qa(c.shown(dst))});
                if (o.verbose) core.out.print("removed {f}\n", .{core.qa(c.shown(dst))});
                fresh = true;
                break :blk -1;
            };
            if (!fresh) if (sys.fstat(out)) |now| {
                if (now.isReg() or was.isReg()) {
                    if (!now.same(was)) {
                        sys.close(out);
                        return c.refuse("not writing to {f}, as it was replaced in the meantime", .{core.qa(c.shown(dst))});
                    }
                    if (!o.attributes_only) sys.truncate(out, 0) catch |e| {
                        sys.close(out);
                        return c.failed(e, "cannot create regular file {f}", .{core.qa(c.shown(dst))});
                    };
                }
            } else |_| {};
        }
        if (fresh) {
            const perm: u32 = if (o.install != null) 0o600 else if (o.default_mode) 0o666 else if (c.takesAttrs()) st.mode & 0o700 | 0o600 else if (c.needsLateMode()) st.mode & 0o700 else st.mode & 0o777;
            out = sys.open(dst, .{ .mode = .w, .create = true, .excl = true, .perm = perm }) catch |e| {
                const why: sys.Error = if (e == error.EISDIR and dst.len > 0 and dst[dst.len - 1] == '/') error.ENOTDIR else e;
                return c.failed(why, "cannot create regular file {f}", .{core.qa(c.shown(dst))});
            };
        }
        if (!o.attributes_only) switch (c.data(in, out, st)) {
            .ok => {},
            .clone => |e| {
                _ = c.failed(e, "failed to clone {f} from {f}", .{ core.qa(c.shown(dst)), core.qa(src) });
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
                return c.failed(e, "error writing {f}", .{core.qa(c.shown(dst))});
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
        const file = st.isReg() and (sys.fstat(out) catch |e| {
            sys.close(out);
            return c.failed(e, "cannot fstat {f}", .{core.qa(c.shown(dst))});
        }).isReg();
        if (c.stage != null and !c.markFd(src, in)) {
            sys.close(out);
            return false;
        }
        var good = !(file and c.takesAttrs()) or c.carryFd(src, in, out, .contents);
        if (!c.finish(dst, st, fresh, out)) good = false;
        if (o.install) |a| if (!c.dress(dst, out, a)) {
            good = false;
        };
        if (file) if (c.takesRules(dst)) |p| if (!c.carryFd(src, in, out, p)) {
            good = false;
        };
        sys.closeChecked(out) catch |e| return c.failed(e, "failed to close {f}", .{core.qa(c.shown(dst))});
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
            if (c.stage != null and moved.interrupted()) return .{ .read = error.EINTR };
            const n = sys.copyRange(in, out, if (o.move) 64 << 20 else 1 << 30) catch |e| switch (e) {
                error.ENOSPC, error.EDQUOT, error.EFBIG, error.EIO => return .{ .write = e },
                else => break,
            };
            // Files such as those in /proc have contents but report none here.
            if (n == 0) break;
        };
        return c.plain(in, out);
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

    fn plain(c: *Copier, in: sys.fd_t, out: sys.fd_t) Result {
        while (true) {
            if (c.stage != null and moved.interrupted()) return .{ .read = error.EINTR };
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
        // A move reads all in any case: some systems have been wrong about holes.
        const extents = sys.is_linux and !c.o.move and if (sys.seek(in, 0, .data)) |_| true else |e| e == error.ENXIO and st.blocks == 0;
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
                if (c.stage != null and moved.interrupted()) return .{ .read = error.EINTR };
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
                    good = c.failed(e, "failed to preserve ownership for {f}", .{core.qa(c.shown(dst))});
                (if (fd) |f| sys.fchown(f, sys.keep, st.gid) else sys.chownAt(sys.cwd, dst, sys.keep, st.gid, .nofollow)) catch {};
                if (o.mode and st.mode & 0o6000 != 0 and !st.isLink()) {
                    c.setMode(dst, fd, st.mode & 0o1777) catch |x| {
                        good = c.failed(x, "preserving permissions for {f}", .{core.qa(c.shown(dst))});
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
                    good = c.failed(e, "setting permissions for {f}", .{core.qa(c.shown(dst))});
                };
            }
        }
        return c.setTimes(dst, st, fd) and good;
    }

    /// Owner before mode: a change of owner clears the set-id bits.
    fn dress(c: *Copier, dst: []const u8, fd: sys.fd_t, a: Install) bool {
        if (a.uid != sys.keep or a.gid != sys.keep) sys.fchown(fd, a.uid, a.gid) catch |e|
            return c.failed(e, "cannot change ownership of {f}", .{core.qa(c.shown(dst))});
        sys.fchmod(fd, a.mode) catch |e|
            return c.failed(e, "cannot change permissions of {f}", .{core.qa(c.shown(dst))});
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
            return c.failed(e, "preserving times for {f}", .{core.qa(c.shown(dst))});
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
    const x = sys.stat(dirPart(a)) catch return false;
    const y = sys.stat(dirPart(b)) catch return false;
    if (!x.same(y)) return false;
    if (std.mem.eql(u8, baseName(a), baseName(b))) return true;
    // Where case does not matter, one entry answers to several names. Two entries
    // that are links to one file are both listed.
    const s = sys.lstat(a) catch return false;
    const t = sys.lstat(b) catch return false;
    return s.same(t) and !(isListed(a) and isListed(b));
}

/// Whether the directory has exactly this name.
fn isListed(p: []const u8) bool {
    var d = sys.Dir.open(sys.cwd, dirPart(p), .follow) catch return false;
    defer d.deinit();
    while (d.nextChild() catch null) |e| if (std.mem.eql(u8, e.name, baseName(p))) return true;
    return false;
}

fn isEmpty(p: []const u8) bool {
    var d = sys.Dir.open(sys.cwd, p, .nofollow) catch return false;
    defer d.deinit();
    return (d.nextChild() catch return false) == null;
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
