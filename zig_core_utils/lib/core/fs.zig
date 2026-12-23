//! Helpers shared by the file utilities (ln, mkdir, touch, chmod, chown, install, stat, ...).

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");
const users = @import("users.zig");
const Stat = sys.Stat;

// ── Walking trees ───────────────────────────────────────────────────────────

/// Which symbolic links a walk looks through.
pub const Follow = enum { never, operands, always };

/// Visits operands and, with `recurse`, everything below them, in directory order.
///
/// Every step goes through the handle of the directory above, and a directory is
/// entered only if it is still the one that was examined, so a name swapped for a
/// link meanwhile cannot lead the walk elsewhere. Any depth works: the innermost 32
/// directories stay open and the ones above are reopened on the way back.
pub const Walk = struct {
    operands: []const []const u8,
    recurse: bool = false,
    follow: Follow = .never,
    /// Visit the names in a directory in byte order.
    sorted: bool = false,
    /// Chooses and orders the names of a directory that has just been read, in place of
    /// `sorted`.
    arrange: ?Arrange = null,

    i: usize = 0,
    path: std.ArrayListUnmanaged(u8) = .empty,
    /// The names still to visit in every open directory, each ending in 0.
    names: std.ArrayListUnmanaged(u8) = .empty,
    stack: std.ArrayListUnmanaged(Level) = .empty,
    pending: ?Pending = null,

    pub const Arrange = struct {
        context: *anyopaque,
        /// Given the open directory, its path and its names, returns the names to
        /// visit: the front of the same list, reordered. They are valid only during
        /// the call.
        call: *const fn (context: *anyopaque, dir: sys.fd_t, path: []const u8, names: [][]const u8) [][]const u8,
    };

    const max_open = 32;

    const Pending = struct { dir: sys.fd_t, name_at: usize, st: Stat, followed: bool };
    const Level = struct {
        /// Negative while closed.
        fd: sys.fd_t,
        st: Stat,
        /// The unvisited part of `names` that belongs to this directory.
        next: usize,
        start: usize,
        end: usize,
        path_len: usize,
        name_at: usize,
        followed: bool,
    };

    pub const Kind = enum {
        /// Anything but a directory.
        node,
        /// A directory, before its contents. The only visit without `recurse`.
        pre,
        /// The same directory after its contents; `st` is from the first visit.
        post,
        /// A directory that contains itself, through a link or a mount. Not entered.
        cycle,
        /// Its metadata cannot be read: see `err`; `st` is not set.
        no_stat,
        /// A directory whose names cannot be read. Follows `pre` in place of `post`.
        unreadable,
    };

    pub const Entry = struct {
        kind: Kind,
        /// `name` is relative to `dir`; `path` is for messages.
        dir: sys.fd_t,
        name: []const u8,
        path: []const u8,
        st: Stat = undefined,
        err: sys.Error = error.EUNKNOWN,
        /// 0 for operands.
        level: usize,
        /// Links are looked through here, so `st` describes a link only if it dangles.
        followed: bool,
    };

    /// The next visit. Its slices are valid until the following call.
    pub fn next(w: *Walk) ?Entry {
        if (w.pending) |p| {
            w.pending = null;
            if (w.enter(p)) |e| return e;
        }
        const top = w.stack.items.len;
        if (top == 0) {
            if (w.i == w.operands.len) return null;
            const op = w.operands[w.i];
            w.i += 1;
            w.path.clearRetainingCapacity();
            w.push(op);
            // One slash at the end is kept, as it asks for a directory.
            while (w.path.items.len > 1 and std.mem.endsWith(u8, w.path.items, "//")) w.path.items.len -= 1;
            return w.visit(sys.cwd, 0);
        }
        const l = &w.stack.items[top - 1];
        w.path.items.len = l.path_len;
        if (l.next < l.end) {
            const name = std.mem.sliceTo(w.names.items[l.next..l.end], 0);
            l.next += name.len + 1;
            if (l.path_len > 0 and w.path.items[l.path_len - 1] != '/') w.push("/");
            const at = w.path.items.len;
            w.push(name);
            return w.visit(l.fd, at);
        }
        return w.leave();
    }

    /// Do not enter the directory just returned as `pre`.
    pub fn skip(w: *Walk) void {
        w.pending = null;
    }

    fn push(w: *Walk, s: []const u8) void {
        w.path.appendSlice(core.arena, s) catch core.oom();
    }

    fn entry(w: *Walk, kind: Kind, dir: sys.fd_t, name_at: usize, followed: bool) Entry {
        const p = w.path.items;
        return .{ .kind = kind, .dir = dir, .name = p[name_at..], .path = p, .level = w.stack.items.len, .followed = followed };
    }

    fn visit(w: *Walk, dir: sys.fd_t, name_at: usize) Entry {
        const followed = w.follow == .always or (w.follow == .operands and w.stack.items.len == 0);
        var e = w.entry(.node, dir, name_at, followed);
        e.st = sys.statAt(dir, e.name, if (followed) .follow else .nofollow) catch |err| s: {
            if (followed and err == error.ENOENT) {
                if (sys.statAt(dir, e.name, .nofollow)) |x| break :s x else |_| {}
            }
            e.kind = .no_stat;
            e.err = err;
            return e;
        };
        if (!e.st.isDir()) return e;
        e.kind = .pre;
        if (!w.recurse) return e;
        for (w.stack.items) |l| if (l.st.same(e.st)) {
            e.kind = .cycle;
            return e;
        };
        w.pending = .{ .dir = dir, .name_at = name_at, .st = e.st, .followed = followed };
        return e;
    }

    /// Open a directory and read its names. Returns an entry only on failure.
    fn enter(w: *Walk, p: Pending) ?Entry {
        const start = w.names.items.len;
        const fd = w.load(p) catch |err| {
            w.names.items.len = start;
            var e = w.entry(.unreadable, p.dir, p.name_at, p.followed);
            e.st = p.st;
            e.err = err;
            return e;
        };
        const n = w.stack.items.len;
        if (n >= max_open) {
            const old = &w.stack.items[n - max_open];
            if (old.fd >= 0) sys.close(old.fd);
            old.fd = -1;
        }
        w.stack.append(core.arena, .{
            .fd = fd,
            .st = p.st,
            .next = start,
            .start = start,
            .end = w.names.items.len,
            .path_len = w.path.items.len,
            .name_at = p.name_at,
            .followed = p.followed,
        }) catch core.oom();
        return null;
    }

    fn load(w: *Walk, p: Pending) sys.Error!sys.fd_t {
        const start = w.names.items.len;
        var d = try sys.Dir.open(p.dir, w.path.items[p.name_at..], if (p.followed) .follow else .nofollow);
        errdefer d.deinit();
        if (!(try sys.fstat(d.fd)).same(p.st)) return error.ESTALE;
        while (try d.nextChild()) |x| {
            w.names.appendSlice(core.arena, x.name) catch core.oom();
            w.names.append(core.arena, 0) catch core.oom();
        }
        if (w.sorted or w.arrange != null) w.sort(d.fd, start);
        return d.fd;
    }

    /// Whether more names follow in the directory of the entry just returned.
    pub fn more(w: *const Walk) bool {
        const s = w.stack.items;
        return s.len > 0 and s[s.len - 1].next < s[s.len - 1].end;
    }

    /// Put the names from `start` on in order.
    fn sort(w: *Walk, dir: sys.fd_t, start: usize) void {
        const all = w.names.items[start..];
        if (all.len == 0) return;
        const a = std.heap.page_allocator;
        const text = a.dupe(u8, all) catch core.oom();
        defer a.free(text);
        const list = a.alloc([]const u8, std.mem.count(u8, all, "\x00")) catch core.oom();
        defer a.free(list);
        var it = std.mem.splitScalar(u8, text[0 .. text.len - 1], 0);
        for (list) |*n| n.* = it.next().?;
        if (w.arrange) |x| {
            const chosen = x.call(x.context, dir, w.path.items, list);
            w.names.items.len = start;
            for (chosen) |n| {
                w.names.appendSliceAssumeCapacity(n);
                w.names.appendAssumeCapacity(0);
            }
            return;
        }
        std.mem.sort([]const u8, list, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        var at: usize = 0;
        for (list) |n| {
            @memcpy(all[at..][0..n.len], n);
            all[at + n.len] = 0;
            at += n.len + 1;
        }
    }

    fn leave(w: *Walk) Entry {
        const l = w.stack.pop().?;
        w.names.items.len = l.start;
        defer sys.close(l.fd);
        var dir = sys.cwd;
        if (w.stack.items.len > 0) {
            const up = &w.stack.items[w.stack.items.len - 1];
            if (up.fd < 0) up.fd = w.reopen(l.fd) catch |err| {
                // The way back is lost: give up on this operand.
                w.path.items.len = up.path_len;
                for (w.stack.items) |x| if (x.fd >= 0) sys.close(x.fd);
                w.stack.items.len = 0;
                w.names.items.len = 0;
                var e = w.entry(.unreadable, sys.cwd, 0, false);
                e.err = err;
                return e;
            };
            dir = up.fd;
        }
        var e = w.entry(.post, dir, l.name_at, l.followed);
        e.st = l.st;
        return e;
    }

    /// Open the innermost directory of the stack again, given a handle on its child.
    fn reopen(w: *Walk, child: sys.fd_t) sys.Error!sys.fd_t {
        const s = w.stack.items;
        if (sys.openAt(child, "..", .{ .directory = true, .nofollow = true })) |fd| {
            if (sys.fstat(fd)) |st| {
                if (st.same(s[s.len - 1].st)) return fd;
            } else |_| {}
            sys.close(fd);
        } else |_| {}
        // ".." of a directory reached through a link is elsewhere: come from the top.
        var fd = sys.cwd;
        for (s) |l| {
            const up = fd;
            defer if (up != sys.cwd) sys.close(up);
            fd = try sys.openAt(up, w.path.items[l.name_at..l.path_len], .{ .directory = true, .nofollow = !l.followed, .nonblock = true });
            errdefer sys.close(fd);
            if (!(try sys.fstat(fd)).same(l.st)) return error.ESTALE;
        }
        return fd;
    }
};

/// Refusal to work through "/" as --preserve-root asks.
pub fn warnRoot(path: []const u8) void {
    if (std.mem.eql(u8, path, "/"))
        core.warn("it is dangerous to operate recursively on '/'", .{})
    else
        core.warn("it is dangerous to operate recursively on {f} (same as '/')", .{core.qa(path)});
    core.warn("use --no-preserve-root to override this failsafe", .{});
}

/// What GNU says about a directory loop that no symbolic link explains.
pub fn warnCycle(path: []const u8) void {
    core.warn("WARNING: Circular directory structure.\n" ++
        "This almost certainly means that you have a corrupted file system.\n" ++
        "NOTIFY YOUR SYSTEM MANAGER.\n" ++
        "The following directory is part of the cycle:\n  {f}\n", .{core.qf(path)});
}

/// The -m option of mkfifo and mknod, or null without one. Reports and exits when
/// it is not a mode or has more than permission bits.
pub fn nodeMode(text: ?[]const u8) ?u32 {
    const t = text orelse return null;
    const m = core.mode.Mode.parse(t) orelse core.die(1, "invalid mode", .{});
    const r = m.apply(0o666, false, sys.getUmask());
    if (r & ~@as(u32, 0o777) != 0) core.die(1, "mode must specify only file permission bits", .{});
    return r;
}

// ── Owners ──────────────────────────────────────────────────────────────────

/// Owner and group to set or to require; null means either will do. The names are
/// as given, for messages.
pub const Owner = struct {
    uid: ?u32 = null,
    gid: ?u32 = null,
    user: ?[]const u8 = null,
    group: ?[]const u8 = null,

    pub const ParseError = error{ InvalidUser, InvalidGroup, InvalidSpec };

    /// "user", "user:group", "user:" (the user's login group) and ":group".
    /// `dotted` is set when "user.group" was accepted as the old spelling.
    pub fn parse(s: []const u8, dotted: *bool) ParseError!Owner {
        const colon = std.mem.indexOfScalar(u8, s, ':');
        return split(s, colon) catch |e| {
            // A dot separates only when the whole is not a user name.
            if (colon == null) if (std.mem.indexOfScalar(u8, s, '.')) |dot| {
                const r = split(s, dot) catch return e;
                dotted.* = true;
                return r;
            };
            return e;
        };
    }

    fn split(s: []const u8, sep: ?usize) ParseError!Owner {
        const u = s[0 .. sep orelse s.len];
        const g = if (sep) |k| s[k + 1 ..] else "";
        const login = sep != null and g.len == 0;
        var r: Owner = .{};
        if (u.len > 0) {
            r.user = std.mem.trimStart(u8, u, "+");
            if (login) {
                const x = (if (u[0] == '+') null else users.byName(u)) orelse return error.InvalidSpec;
                r.uid = x.uid;
                r.gid = x.gid;
                r.group = groupLabel(x.gid);
            } else r.uid = users.uidOf(u) orelse spaced(u) orelse return error.InvalidUser;
        }
        if (g.len > 0) {
            r.gid = users.gidOf(g) orelse spaced(g) orelse return error.InvalidGroup;
            r.group = std.mem.trimStart(u8, g, "+");
        }
        return r;
    }

    /// GNU reads numbers with strtoul, which passes over space in front.
    fn spaced(s: []const u8) ?u32 {
        return users.number(std.mem.trimStart(u8, s, " \t\n\r\x0b\x0c"));
    }

    /// Parse an argument, or report it and exit.
    pub fn parseOrDie(s: []const u8) Owner {
        var dotted = false;
        const r = parse(s, &dotted) catch |e| core.die(1, "{s}: {f}", .{ switch (e) {
            error.InvalidUser => "invalid user",
            error.InvalidGroup => "invalid group",
            error.InvalidSpec => "invalid spec",
        }, core.q(s) });
        if (dotted) core.warn("warning: '.' should be ':': {f}", .{core.q(s)});
        return r;
    }

    fn matches(o: Owner, st: Stat) bool {
        return (o.uid orelse st.uid) == st.uid and (o.gid orelse st.gid) == st.gid;
    }
};

fn number(n: u32) []const u8 {
    return std.fmt.allocPrint(core.arena, "{d}", .{n}) catch core.oom();
}
pub fn userLabel(uid: u32) []const u8 {
    return if (users.byUid(uid)) |x| x.name else number(uid);
}
pub fn groupLabel(gid: u32) []const u8 {
    return if (users.groupByGid(gid)) |x| x.name else number(gid);
}

pub const Report = enum { off, changes, all };

/// The whole of chown and chgrp once their arguments are understood.
pub const Chown = struct {
    to: Owner = .{},
    from: Owner = .{},
    recurse: bool = false,
    follow: Follow = .never,
    /// Change what a symbolic link names, not the link.
    referent: bool = true,
    quiet: bool = false,
    report: Report = .off,
    root: ?Stat = null,
    names: users.Names = .{},
    ok: bool = true,

    pub fn run(c: *Chown, files: []const []const u8) bool {
        var w: Walk = .{ .operands = files, .recurse = c.recurse, .follow = c.follow };
        while (w.next()) |e| if (!c.one(&w, e)) {
            c.ok = false;
        };
        return c.ok;
    }

    fn failed(c: *Chown, e: sys.Error, comptime fmt: []const u8, args: anytype) void {
        if (!c.quiet) core.fail(e, fmt, args);
    }

    fn one(c: *Chown, w: *Walk, e: Walk.Entry) bool {
        const path = core.qa(e.path);
        var st: ?Stat = null;
        switch (e.kind) {
            .no_stat => c.failed(e.err, "cannot access {f}", .{path}),
            .unreadable => c.failed(e.err, "cannot read directory {f}", .{path}),
            .cycle => if (c.follow != .always) {
                warnCycle(e.path);
                return false;
            } else {
                st = e.st;
            },
            .node, .pre, .post => st = e.st,
        }
        if (st) |s| if (c.referent and s.isLink()) {
            st = sys.statAt(e.dir, e.name, .follow) catch |err| n: {
                c.failed(err, "cannot dereference {f}", .{path});
                break :n null;
            };
        };
        if (st) |s| if (c.root) |r| if (e.kind != .node and s.same(r)) {
            warnRoot(e.path);
            w.skip();
            return false;
        };
        // A directory is changed last, as its new owner may shut this process out.
        if (e.kind == .pre and c.recurse) return true;

        const s = st orelse {
            c.say(e.path, null, .failed);
            return false;
        };
        if (!c.from.matches(s)) {
            c.say(e.path, s, .kept);
            return true;
        }
        const done = c.change(e, s) catch |err| {
            if (c.to.uid != null)
                c.failed(err, "changing ownership of {f}", .{path})
            else
                c.failed(err, "changing group of {f}", .{path});
            c.say(e.path, s, .failed);
            return false;
        };
        const same = c.to.matches(s);
        c.say(e.path, s, switch (done) {
            .yes => if (same) .kept else .changed,
            .link => .link,
            .swapped => .failed,
        });
        return done != .swapped;
    }

    const Done = enum { yes, link, swapped };

    fn change(c: *Chown, e: Walk.Entry, st: Stat) sys.Error!Done {
        const uid = c.to.uid orelse sys.keep;
        const gid = c.to.gid orelse sys.keep;
        if (!c.referent) {
            sys.chownAt(e.dir, e.name, uid, gid, .nofollow) catch |err| {
                if (err == error.EOPNOTSUPP) return .link;
                return err;
            };
            return .yes;
        }
        // With --from, hold the file and look again, or a name swapped for a link
        // could hand over a file whose owner was never checked.
        if ((c.from.uid != null or c.from.gid != null) and (st.isReg() or st.isDir())) held: {
            const fd = sys.openAt(e.dir, e.name, .{ .nonblock = true, .noctty = true, .directory = st.isDir() }) catch |r|
                (if (r == error.EACCES and st.isReg())
                    sys.openAt(e.dir, e.name, .{ .mode = .w, .nonblock = true, .noctty = true }) catch |x| x
                else
                    r) catch |err| {
                    if (err == error.EACCES) break :held;
                    return err;
                };
            defer sys.close(fd);
            const now = try sys.fstat(fd);
            if (!now.same(st) or !c.from.matches(now)) return .swapped;
            try sys.fchown(fd, uid, gid);
            return .yes;
        }
        try sys.chownAt(e.dir, e.name, uid, gid, .follow);
        return .yes;
    }

    fn say(c: *Chown, path: []const u8, st: ?Stat, what: enum { changed, kept, failed, link }) void {
        if (c.report == .off or (c.report == .changes and what != .changed)) return;
        const o = core.out;
        const p = core.qa(path);
        if (what == .link) return o.print("neither symbolic link {f} nor referent has been changed\n", .{p});
        const user = c.to.user != null;
        const group = c.to.group != null;
        const noun: []const u8 = if (!user and group) "group" else "ownership";
        switch (what) {
            .changed => o.print("changed {s} of {f}", .{ noun, p }),
            .kept => o.print("{s} of {f} retained", .{ noun, p }),
            .failed => o.print("failed to change {s} of {f}", .{ noun, p }),
            .link => unreachable,
        }
        if (user or group) {
            if (st) |s| {
                o.write(if (what == .kept) " as " else " from ");
                c.spec(
                    if (user) c.names.user(s.uid) orelse number(s.uid) else null,
                    if (group) c.names.groupName(s.gid) orelse number(s.gid) else null,
                );
            }
            if (what != .kept) {
                o.write(" to ");
                c.spec(c.to.user, c.to.group);
            }
        }
        o.write("\n");
    }

    fn spec(_: *Chown, user: ?[]const u8, group: ?[]const u8) void {
        if (user) |u| core.out.write(u);
        if (user != null and group != null) core.out.write(":");
        if (group) |g| core.out.write(g);
    }
};

/// Read the options and operands chown and chgrp share, and do the work.
pub fn chownMain(args: []const []const u8, comptime group_only: bool) u8 {
    const O = enum { changes, quiet, verbose, deref, no_deref, from, root, no_root, reference, recurse, H, L, P, help, version };
    const Parser = core.opts.Parser(O);
    var p: Parser = .init(args, &.{
        .{ .id = .changes, .s = 'c', .l = "changes" },
        .{ .id = .quiet, .s = 'f', .l = "silent" },
        .{ .id = .quiet, .l = "quiet" },
        .{ .id = .verbose, .s = 'v', .l = "verbose" },
        .{ .id = .deref, .l = "dereference" },
        .{ .id = .no_deref, .s = 'h', .l = "no-dereference" },
        .{ .id = .from, .l = "from", .arg = .required },
        .{ .id = .no_root, .l = "no-preserve-root" },
        .{ .id = .root, .l = "preserve-root" },
        .{ .id = .reference, .l = "reference", .arg = .required },
        .{ .id = .recurse, .s = 'R', .l = "recursive" },
        .{ .id = .H, .s = 'H' },
        .{ .id = .L, .s = 'L' },
        .{ .id = .P, .s = 'P' },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var c: Chown = .{};
    var deref: ?bool = null;
    var follow: Follow = .never;
    var reference: ?[]const u8 = null;
    var keep_root = false;
    while (p.next()) |x| switch (x.id) {
        .changes => c.report = .changes,
        .quiet => c.quiet = true,
        .verbose => c.report = .all,
        .deref => deref = true,
        .no_deref => deref = false,
        .from => c.from = .parseOrDie(x.value.?),
        .root => keep_root = true,
        .no_root => keep_root = false,
        .reference => reference = x.value,
        .recurse => c.recurse = true,
        .H => follow = .operands,
        .L => follow = .always,
        .P => follow = .never,
        .help => core.help(),
        .version => core.version(),
    };
    if (c.recurse) {
        if (follow == .never) {
            if (deref == true) core.die(1, "-R --dereference requires either -H or -L", .{});
            deref = false;
        }
        c.follow = follow;
    }
    c.referent = deref orelse true;
    var files: []const []const u8 = p.operands.items;
    if (files.len < @as(usize, if (reference == null) 2 else 1)) {
        if (files.len == 0) core.usageErr(1, "missing operand", .{});
        core.usageErr(1, "missing operand after {f}", .{core.q(files[files.len - 1])});
    }
    if (reference) |r| {
        const st = sys.stat(r) catch |e| core.dieErr(1, e, "failed to get attributes of {f}", .{core.qa(r)});
        c.to = .{ .gid = st.gid, .group = groupLabel(st.gid) };
        if (!group_only) {
            c.to.uid = st.uid;
            c.to.user = userLabel(st.uid);
        }
    } else {
        if (group_only) {
            // An empty name asks for no change, as in GNU's.
            if (files[0].len > 0) c.to = .{
                .group = std.mem.trimStart(u8, files[0], "+"),
                .gid = users.gidOf(files[0]) orelse Owner.spaced(files[0]) orelse core.die(1, "invalid group: {f}", .{core.q(files[0])}),
            };
        } else c.to = .parseOrDie(files[0]);
        files = files[1..];
    }
    if (c.recurse and keep_root) c.root = sys.lstat("/") catch |e|
        core.dieErr(1, e, "failed to get attributes of '/'", .{});
    return if (c.run(files)) 0 else 1;
}

// ── Command lines and names ─────────────────────────────────────────────────

/// Operands of a program whose only options are --help and --version.
pub fn onlyOperands(args: []const []const u8) []const []const u8 {
    const O = enum { help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    while (p.next()) |x| switch (x.id) {
        .help => core.help(),
        .version => core.version(),
    };
    return p.operands.items;
}

/// --context and -Z, on systems without security contexts.
pub fn context(value: ?[]const u8) void {
    if (value != null) core.warn("warning: ignoring --context; it requires an SELinux/SMACK-enabled kernel", .{});
}

/// Append to a file name where the letters X stood: unpredictable, so that no one
/// can wait at the name.
pub fn randomName(x: []u8) sys.Error!void {
    const set = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    var i: usize = 0;
    while (i < x.len) {
        var b: [64]u8 = undefined;
        try sys.random(&b);
        for (b) |r| {
            // The bytes past the last whole multiple would favour some letters.
            if (r >= 256 - 256 % set.len) continue;
            if (i == x.len) break;
            x[i] = set[r % set.len];
            i += 1;
        }
    }
}

/// How much of a name must exist for `canonical`.
pub const Exist = enum { all, all_but_last, none };

/// The absolute name without links, "." and "..", as realpath gives. With `logical`
/// links are left alone and ".." drops the name before it.
pub fn canonical(path: []const u8, need: Exist, logical: bool) sys.Error![]const u8 {
    if (path.len == 0) return error.ENOENT;
    var done: std.ArrayListUnmanaged(u8) = .empty;
    if (path[0] != '/') {
        const buf = core.alloc(u8, 65536);
        add(&done, try sys.getcwd(buf));
    } else add(&done, "/");
    var todo = path;
    var links: usize = 0;
    while (true) {
        todo = std.mem.trimStart(u8, todo, "/");
        if (todo.len == 0) break;
        const n = std.mem.indexOfScalar(u8, todo, '/') orelse todo.len;
        const name = todo[0..n];
        todo = todo[n..];
        if (std.mem.eql(u8, name, ".")) continue;
        if (std.mem.eql(u8, name, "..")) {
            dropLast(&done);
            continue;
        }
        if (done.items[done.items.len - 1] != '/') add(&done, "/");
        add(&done, name);
        var why: sys.Error = error.EINVAL;
        if (!logical) {
            var b: [4096]u8 = undefined;
            // Past this many links it is a loop.
            if (links < 2000) {
                if (sys.readlinkAt(sys.cwd, done.items, &b)) |t| {
                    links += 1;
                    if (t.len > 0 and t[0] == '/') done.items.len = 1 else dropLast(&done);
                    todo = std.mem.concat(core.arena, u8, &.{ t, todo }) catch core.oom();
                    continue;
                } else |e| why = e;
            } else why = error.ELOOP;
        }
        if (need == .none) continue;
        const last = std.mem.trimStart(u8, todo, "/").len == 0;
        // EINVAL means it is there and is no link.
        if (why == error.EINVAL) {
            if (!logical and !asDirectory(todo)) continue;
            const probe = if (asDirectory(todo)) core.join(done.items, "") else done.items;
            if (sys.access(sys.cwd, probe, .{})) |_| continue else |e| why = e;
        }
        if (need == .all_but_last and last and why == error.ENOENT) continue;
        return why;
    }
    return done.items;
}

fn add(l: *std.ArrayListUnmanaged(u8), s: []const u8) void {
    l.appendSlice(core.arena, s) catch core.oom();
}

fn dropLast(l: *std.ArrayListUnmanaged(u8)) void {
    const k = std.mem.lastIndexOfScalar(u8, l.items, '/') orelse 0;
    l.items.len = @max(k, 1);
}

/// What follows a component is a slash, "." or "..": it must be a directory.
fn asDirectory(rest: []const u8) bool {
    if (rest.len == 0) return false;
    const r = std.mem.trimStart(u8, rest, "/");
    const n = std.mem.indexOfScalar(u8, r, '/') orelse r.len;
    return n == 0 or std.mem.eql(u8, r[0..n], ".") or std.mem.eql(u8, r[0..n], "..");
}

/// The way from the directory `dir` to `to`, both canonical.
pub fn relative(dir: []const u8, to: []const u8) []const u8 {
    var common: usize = 0;
    var i: usize = 0;
    while (i < dir.len and i < to.len and dir[i] == to[i]) : (i += 1) {
        if (dir[i] == '/') common = i + 1;
    }
    if ((i == dir.len or dir[i] == '/') and (i == to.len or to[i] == '/')) common = i;
    const d = std.mem.trimStart(u8, dir[common..], "/");
    const t = std.mem.trimStart(u8, to[common..], "/");
    var r: std.ArrayListUnmanaged(u8) = .empty;
    if (d.len > 0) {
        add(&r, "..");
        for (d) |c| if (c == '/') add(&r, "/..");
        if (t.len > 0) add(&r, "/");
    }
    add(&r, t);
    return if (r.items.len == 0) "." else r.items;
}

/// The directory part of a name, as dirname prints it.
pub fn dirName(p: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, p, "/");
    if (t.len == 0) return if (p.len > 0) "/" else ".";
    const k = std.mem.lastIndexOfScalar(u8, t, '/') orelse return ".";
    const d = std.mem.trimEnd(u8, t[0..k], "/");
    return if (d.len == 0) "/" else d;
}

// ── Sizes in units, for du and df ───────────────────────────────────────────

/// How amounts are shown: scaled to fit, or in blocks of a fixed size.
pub const Units = struct {
    /// -h or --si: the unit that suits each amount.
    scale: bool = false,
    si: bool = false,
    block: u64 = 1024,
    /// Written after every number when the size was given as a bare unit, "-BM".
    suffix: []const u8 = "",

    pub const human: Units = .{ .scale = true };
    pub const human_si: Units = .{ .scale = true, .si = true };

    pub fn default() Units {
        return .{ .block = if (core.getenv("POSIXLY_CORRECT") != null) 512 else 1024 };
    }

    /// From the first of $`own`, $BLOCK_SIZE and $BLOCKSIZE that is set; one that
    /// makes no sense counts for nothing.
    pub fn fromEnv(own: []const u8) Units {
        for ([_][]const u8{ own, "BLOCK_SIZE", "BLOCKSIZE" }) |k| if (core.getenv(k)) |v|
            return parse(v) catch default();
        return default();
    }

    /// The argument of -B or --block-size, or report it and exit. `option` is the
    /// option as typed.
    pub fn parseOrDie(v: []const u8, option: []const u8) Units {
        return parse(v) catch |e| switch (e) {
            error.Overflow => core.die(1, "{s} argument {f} too large", .{ option, core.q(v) }),
            error.Suffix => core.die(1, "invalid suffix in {s} argument {f}", .{ option, core.q(v) }),
            error.Invalid => core.die(1, "invalid {s} argument {f}", .{ option, core.q(v) }),
        };
    }

    fn parse(v0: []const u8) core.size.ParseError!Units {
        const v = if (v0.len > 0 and v0[0] == '\'') v0[1..] else v0;
        if (v.len > 0) {
            if (std.mem.startsWith(u8, "human-readable", v)) return .human;
            if (std.mem.startsWith(u8, "si", v)) return .human_si;
        }
        const n = try core.size.parse(v, &.{});
        if (n == 0) return error.Invalid;
        var r: Units = .{ .block = n };
        if (v.len > 0 and !std.ascii.isDigit(v[0])) {
            const thousand = v[v.len - 1] == 'B' and v[v.len - 2] != 'i';
            const letter = if (thousand and std.ascii.toUpper(v[0]) == 'K') 'k' else std.ascii.toUpper(v[0]);
            r.suffix = if (v[v.len - 1] != 'B')
                core.dupe(&.{letter})
            else if (thousand)
                core.dupe(&.{ letter, 'B' })
            else
                core.dupe(&.{ letter, 'i', 'B' });
        }
        return r;
    }

    /// `n` bytes, rounded up. The result is in `b` or in memory that stays.
    pub fn show(u: Units, b: *[64]u8, n: u128) []const u8 {
        if (u.scale) return core.size.human(b, n, u.si);
        const blocks = n / u.block + @intFromBool(n % u.block != 0);
        return std.fmt.bufPrint(b, "{d}{s}", .{ blocks, u.suffix }) catch unreachable;
    }
};

/// A name for output that is mostly read by programs: as it is, except that on a
/// terminal one with control characters is quoted, for they could give it orders.
pub fn shown(name: []const u8) []const u8 {
    const T = struct {
        var tty: ?bool = null;
    };
    for (name) |c| {
        if (c >= 0x20 and c != 0x7f and !(c >= 0x80 and c < 0xa0 and !core.utf8)) continue;
        if (T.tty == null) T.tty = sys.isatty(1);
        if (!T.tty.?) return name;
        return std.fmt.allocPrint(core.arena, "{f}", .{core.qa(name)}) catch core.oom();
    }
    return name;
}

// ── Mounts ──────────────────────────────────────────────────────────────────

pub const Mount = struct {
    source: []const u8,
    on: []const u8,
    type: []const u8,
    /// The part of the file system that is seen here; "/" unless bound.
    root: []const u8 = "/",
    /// major << 32 | minor, as `Stat.dev`; null where the list does not say.
    dev: ?u64 = null,
    remote: bool = false,
    /// Kept by the system for itself, without room for files.
    dummy: bool = false,
};

/// The mounted file systems, in the order the system lists them.
pub fn mounts() sys.Error![]Mount {
    var r: std.ArrayListUnmanaged(Mount) = .empty;
    if (sys.is_linux) {
        const text = try core.input.readFile("/proc/self/mountinfo");
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| if (mountLine(l)) |m| r.append(core.arena, m) catch core.oom();
    } else for (try sys.mounted()) |*m| {
        const S = struct {
            fn text(b: []const u8) []const u8 {
                return core.dupe(std.mem.sliceTo(b, 0));
            }
        };
        // MNT_LOCAL is 0x1000.
        r.append(core.arena, classify(.{ .source = S.text(&m.from), .on = S.text(&m.on), .type = S.text(&m.type_name), .remote = m.flags & 0x1000 == 0 })) catch core.oom();
    }
    return r.items;
}

/// "id parent major:minor root on options [tags] - type source options".
fn mountLine(l: []const u8) ?Mount {
    const dash = std.mem.indexOf(u8, l, " - ") orelse return null;
    var a = std.mem.splitScalar(u8, l[0..dash], ' ');
    var b = std.mem.splitScalar(u8, l[dash + 3 ..], ' ');
    _ = a.next();
    _ = a.next() orelse return null;
    const dev = a.next() orelse return null;
    const root = a.next() orelse return null;
    const on = a.next() orelse return null;
    const kind = b.next() orelse return null;
    const source = b.next() orelse return null;
    const colon = std.mem.indexOfScalar(u8, dev, ':') orelse return null;
    const major = std.fmt.parseInt(u32, dev[0..colon], 10) catch return null;
    const minor = std.fmt.parseInt(u32, dev[colon + 1 ..], 10) catch return null;
    return classify(.{
        .source = octal(source),
        .on = octal(on),
        .type = octal(kind),
        .root = octal(root),
        .dev = @as(u64, major) << 32 | minor,
    });
}

/// The list writes a space in a name as \040, and so on.
fn octal(s: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return core.dupe(s);
    const b = core.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) {
        const code = if (s[i] == '\\' and i + 4 <= s.len) std.fmt.parseInt(u8, s[i + 1 .. i + 4], 8) catch null else null;
        b[n] = code orelse s[i];
        i += if (code != null) 4 else 1;
    }
    return b[0..n];
}

fn classify(m0: Mount) Mount {
    var m = m0;
    const is = struct {
        fn in(s: []const u8, list: []const []const u8) bool {
            for (list) |x| if (std.mem.eql(u8, s, x)) return true;
            return false;
        }
    }.in;
    m.dummy = is(m.type, &.{ "autofs", "proc", "subfs", "debugfs", "devpts", "fusectl", "fuse.portal", "mqueue", "rpc_pipefs", "sysfs", "devfs", "kernfs", "ignore", "none" });
    m.remote = m.remote and !m.dummy or std.mem.indexOfScalar(u8, m.source, ':') != null or
        (std.mem.startsWith(u8, m.source, "//") and is(m.type, &.{ "smbfs", "smb3", "cifs" })) or
        is(m.type, &.{ "acfs", "afs", "coda", "fhgfs", "gpfs", "ibrix", "ocfs2", "vxfs" }) or std.mem.eql(u8, m.source, "-hosts");
    return m;
}

/// Whether a directory is where something is mounted.
pub fn isMounted(st: Stat) bool {
    for (mounts() catch return false) |m| {
        const x = sys.stat(m.on) catch continue;
        if (x.same(st)) return true;
    }
    return false;
}

// ── Making directories ──────────────────────────────────────────────────────

/// The directory a name is in, held open, and the name.
pub const Place = struct {
    dir: sys.fd_t,
    name: []const u8,

    pub fn close(p: Place) void {
        if (p.dir != sys.cwd) sys.close(p.dir);
    }
};

/// Open the directory `path` is in, first making those of its components that are
/// missing with mode `perm`. `made` hears of each. On failure `bad` is the part of
/// the path at fault. Links to directories are followed, except for what was just
/// made here.
pub fn enter(path: []const u8, perm: u32, made: ?*const fn ([]const u8) void, bad: *[]const u8) sys.Error!Place {
    const p = std.mem.trimEnd(u8, path, "/");
    var at = p.len - std.mem.trimStart(u8, p, "/").len;
    var dir = sys.cwd;
    bad.* = path;
    if (at > 0 or path.len > 0 and path[0] == '/') dir = try sys.open("/", .{ .directory = true });
    if (p.len == 0) return .{ .dir = dir, .name = "." };
    errdefer if (dir != sys.cwd) sys.close(dir);
    // `at` is the component being looked at, `base` where the name relative to `dir`
    // starts: the two part at a directory that may be used but not read.
    var base = at;
    while (std.mem.indexOfScalarPos(u8, p, at, '/')) |end| {
        const name = p[base..end];
        bad.* = p[0..end];
        const how: sys.Open = .{ .directory = true, .nonblock = true };
        const next: sys.Error!sys.fd_t = sys.openAt(dir, name, how) catch |e| next: {
            if (e != error.ENOENT) break :next e;
            sys.mkdirAt(dir, name, perm) catch |m| {
                // Someone else may have made it by now; a link to nowhere has not.
                if (m == error.EEXIST) break :next sys.openAt(dir, name, how) catch return m;
                return m;
            };
            if (made) |f| f(p[0..end]);
            var own = how;
            own.nofollow = true;
            break :next sys.openAt(dir, name, own);
        };
        at = end + (p.len - end) - std.mem.trimStart(u8, p[end..], "/").len;
        if (next) |fd| {
            if (dir != sys.cwd) sys.close(dir);
            dir = fd;
            base = at;
        } else |e| {
            if (e != error.EACCES or !(sys.statAt(dir, name, .follow) catch return e).isDir()) return e;
        }
    }
    bad.* = path;
    return .{ .dir = dir, .name = p[base..] };
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

/// A new directory for one test under $TMPDIR, as the process's working directory.
const Scratch = struct {
    old: sys.fd_t,
    path: []const u8,

    fn init() !Scratch {
        core.arena = std.heap.page_allocator;
        const base = core.getenvTest("TMPDIR") orelse "/tmp";
        const path = core.join(base, try std.fmt.allocPrint(core.arena, "zcu-fs-{d}-{d}", .{ sys.getpid(), sys.now(.mono).nsec }));
        try sys.mkdirAt(sys.cwd, path, 0o700);
        const old = try sys.open(".", .{ .directory = true });
        try sys.chdir(path);
        return .{ .old = old, .path = path };
    }
    fn deinit(s: Scratch) void {
        sys.fchdir(s.old) catch {};
        sys.close(s.old);
        var r: core.remove.Remover = .{ .o = .{ .recursive = true, .force = true } };
        r.remove(s.path);
    }
};

fn touch(path: []const u8) !void {
    sys.close(try sys.open(path, .{ .mode = .w, .create = true, .perm = 0o644 }));
}

fn trace(w: *Walk) ![]const u8 {
    var r: std.ArrayListUnmanaged(u8) = .empty;
    while (w.next()) |e| {
        try r.appendSlice(core.arena, @tagName(e.kind));
        try r.append(core.arena, ' ');
        try r.appendSlice(core.arena, e.path);
        try r.append(core.arena, '\n');
    }
    return r.items;
}

test "a walk visits directories before and after their contents and stops at links" {
    const s: Scratch = try .init();
    defer s.deinit();
    try sys.mkdirAt(sys.cwd, "out", 0o755);
    try touch("out/f");
    try sys.mkdirAt(sys.cwd, "d", 0o755);
    try sys.symlinkAt("../out", sys.cwd, "d/l");
    try sys.symlinkAt("d", sys.cwd, "top");
    var w: Walk = .{ .operands = &.{ "d//", "top", "none" }, .recurse = true };
    try testing.expectEqualStrings("pre d/\nnode d/l\npost d/\nnode top\nno_stat none\n", try trace(&w));
    w = .{ .operands = &.{"top"}, .recurse = true, .follow = .operands };
    try testing.expectEqualStrings("pre top\nnode top/l\npost top\n", try trace(&w));
    w = .{ .operands = &.{"top"}, .recurse = true, .follow = .always };
    try testing.expectEqualStrings("pre top\npre top/l\nnode top/l/f\npost top/l\npost top\n", try trace(&w));
    try sys.symlinkAt("../d", sys.cwd, "out/up");
    w = .{ .operands = &.{"out/up"}, .recurse = true, .follow = .always };
    try testing.expect(std.mem.indexOf(u8, try trace(&w), "cycle out/up/l/up\n") != null);
}

test "a directory swapped for a link after it was examined is not entered" {
    const s: Scratch = try .init();
    defer s.deinit();
    try sys.mkdirAt(sys.cwd, "out", 0o755);
    try touch("out/secret");
    try sys.mkdirAt(sys.cwd, "d", 0o755);
    var w: Walk = .{ .operands = &.{"d"}, .recurse = true };
    try testing.expectEqual(.pre, w.next().?.kind);
    try sys.rmdirAt(sys.cwd, "d");
    try sys.symlinkAt("out", sys.cwd, "d");
    try testing.expectEqual(.unreadable, w.next().?.kind);
    try testing.expectEqual(null, w.next());
}

test "a walk returns from any depth, also through links" {
    const s: Scratch = try .init();
    defer s.deinit();
    // r/0 links to t0, t0/1 to t1 and so on, so ".." never leads back.
    const n = 100;
    var b: [32]u8 = undefined;
    for (0..n) |i| {
        const d = try std.fmt.bufPrint(&b, "t{d}", .{i});
        try sys.mkdirAt(sys.cwd, d, 0o755);
        if (i + 1 < n) {
            var t: [32]u8 = undefined;
            const fd = try sys.open(d, .{ .directory = true });
            defer sys.close(fd);
            try sys.symlinkAt(try std.fmt.bufPrint(&t, "../t{d}", .{i + 1}), fd, "n");
        }
    }
    var w: Walk = .{ .operands = &.{"t0"}, .recurse = true, .follow = .always };
    var pre: usize = 0;
    var post: usize = 0;
    while (w.next()) |e| switch (e.kind) {
        .pre => pre += 1,
        .post => post += 1,
        else => return error.Unexpected,
    };
    try testing.expectEqual(n, pre);
    try testing.expectEqual(n, post);
}

test "owner specifications" {
    core.arena = std.heap.page_allocator;
    var dotted = false;
    const a = try Owner.parse("5:6", &dotted);
    try testing.expectEqual(5, a.uid);
    try testing.expectEqual(6, a.gid);
    try testing.expectEqual(null, (try Owner.parse(":6", &dotted)).uid);
    try testing.expectEqual(0, (try Owner.parse("root:", &dotted)).uid);
    try testing.expect(!dotted);
    try testing.expectEqual(7, (try Owner.parse("root.7", &dotted)).gid);
    try testing.expect(dotted);
    // The highest id means "leave it" to the kernel, so it cannot be asked for.
    try testing.expectError(error.InvalidUser, Owner.parse("4294967295", &dotted));
    try testing.expectError(error.InvalidGroup, Owner.parse(":4294967295", &dotted));
    try testing.expectError(error.InvalidUser, Owner.parse("99999999999", &dotted));
    try testing.expectError(error.InvalidUser, Owner.parse("-1", &dotted));
    try testing.expectError(error.InvalidSpec, Owner.parse("5:", &dotted));
}

test "canonical names and the way between them" {
    const s: Scratch = try .init();
    defer s.deinit();
    const here = try canonical(".", .all, false);
    try sys.mkdirAt(sys.cwd, "d", 0o755);
    try touch("f");
    try sys.symlinkAt("d", sys.cwd, "l");
    try sys.symlinkAt("loop", sys.cwd, "loop");
    try testing.expectEqualStrings(core.join(here, "f"), try canonical("l/.././f", .all, false));
    try testing.expectEqualStrings(core.join(here, "d/x"), try canonical("l/x", .all_but_last, false));
    try testing.expectEqualStrings(core.join(here, "no/x"), try canonical("no/x", .none, false));
    try testing.expectEqualStrings(core.join(here, "l"), try canonical("l", .all, true));
    try testing.expectError(error.ENOENT, canonical("no/x", .all_but_last, false));
    try testing.expectError(error.ENOENT, canonical("no", .all, false));
    try testing.expectError(error.ENOTDIR, canonical("f/", .all, false));
    try testing.expectError(error.ELOOP, canonical("loop", .all, false));
    try testing.expectError(error.ENOENT, canonical("", .none, false));
    try testing.expectEqualStrings("../b/c", relative("/a/x", "/a/b/c"));
    try testing.expectEqualStrings("../ab", relative("/a", "/ab"));
    try testing.expectEqualStrings(".", relative("/a/b", "/a/b"));
    try testing.expectEqualStrings("../..", relative("/a/b", "/"));
    try testing.expectEqualStrings("a", relative("/", "/a"));
}

test "missing directories above a name are made, and links among them followed" {
    const s: Scratch = try .init();
    defer s.deinit();
    try sys.mkdirAt(sys.cwd, "d", 0o755);
    try sys.symlinkAt("d", sys.cwd, "l");
    try sys.symlinkAt("nowhere", sys.cwd, "dang");
    try touch("f");
    var bad: []const u8 = "";
    const p = try enter("l//x/y/", 0o700, null, &bad);
    defer p.close();
    try testing.expectEqualStrings("y", p.name);
    try sys.mkdirAt(p.dir, p.name, 0o700);
    try testing.expect((try sys.lstat("d/x/y")).isDir());
    try testing.expectError(error.ENOTDIR, enter("f/x/y", 0o700, null, &bad));
    try testing.expectEqualStrings("f", bad);
    try testing.expectError(error.EEXIST, enter("d/../dang/x", 0o700, null, &bad));
    try testing.expectEqualStrings("d/../dang", bad);
}

test "block sizes and what they look like" {
    core.arena = std.heap.page_allocator;
    var b: [64]u8 = undefined;
    const Case = struct { []const u8, u64, []const u8 };
    // Wanted: GNU du 9.7's output for that -B and that many bytes.
    for ([_]Case{
        .{ "1", 5000, "5000" },     .{ "1K", 5000, "5" },    .{ "K", 5000, "5K" },   .{ "KB", 5000, "5kB" },
        .{ "KiB", 5000, "5KiB" },   .{ "M", 1, "1M" },       .{ "MB", 1000001, "2MB" }, .{ "human", 5000, "4.9K" },
        .{ "si", 5000, "5.0k" },    .{ "3", 10, "4" },
    }) |c| try testing.expectEqualStrings(c[2], (try Units.parse(c[0])).show(&b, c[1]));
    try testing.expectError(error.Invalid, Units.parse("0"));
    try testing.expectError(error.Invalid, Units.parse(""));
    try testing.expectError(error.Suffix, Units.parse("1x"));
}

test "the kernel's list of mounts" {
    core.arena = std.heap.page_allocator;
    const m = mountLine("36 35 98:0 /mnt1 /mnt\\0402 rw,noatime master:1 - ext3 /dev/root rw,errors=continue").?;
    try testing.expectEqualStrings("/mnt 2", m.on);
    try testing.expectEqualStrings("/mnt1", m.root);
    try testing.expectEqualStrings("ext3", m.type);
    try testing.expectEqualStrings("/dev/root", m.source);
    try testing.expectEqual(98 << 32, m.dev);
    try testing.expect(!m.dummy and !m.remote);
    try testing.expect(mountLine("1 2 0:5 / /p rw - proc proc rw").?.dummy);
    try testing.expect(mountLine("1 2 0:5 / /n rw - nfs4 host:/x rw").?.remote);
    try testing.expect(mountLine("nonsense") == null);
    var root = false;
    for (try mounts()) |x| if (std.mem.eql(u8, x.on, "/")) {
        root = true;
    };
    try testing.expect(root);
}
