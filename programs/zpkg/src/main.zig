//! The `zpkg` command.

const std = @import("std");
const builtin = @import("builtin");
const zpkg = @import("zpkg");
const os = @import("os.zig");
const trial = @import("trial.zig");
const sound = @import("sound.zig");
const fetch = @import("fetch.zig");
const Io = std.Io;

const usage =
    \\usage: zpkg [--root DIR] [--repo URL] [--arch ARCH] COMMAND
    \\
    \\  init ROOT.json          start with an empty database and this trusted root
    \\  update                  refresh the signed metadata
    \\  install NAME[=VER]...   install packages and what they need
    \\  remove NAME...          remove packages and what only they needed
    \\  upgrade                 upgrade everything
    \\  rollback [GENERATION]   go back to an earlier generation
    \\  list                    installed packages
    \\  search [TEXT]           available packages, as of the last update
    \\  verify                  check every installed file
    \\  status                  generations, and whether an update waits
    \\  confirm                 keep the system update that is running
    \\  activate                link the running generation (run at boot)
    \\  gc [--even-if-damaged]  delete every generation but the current one and the one
    \\                          before it, and what interrupted operations left; run
    \\                          e2fsck first after a power cut
    \\
    \\The repository's address is the first line of /etc/zpkg/repo, or --repo:
    \\http://, https:// or file://, with metadata/ and targets/ below it.
    \\
;

const on_zigix = fetch.one_thread;

const Exit = error{Reported};

const App = struct {
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    err: *Io.Writer,
    root: []const u8 = "/",
    repo: ?[]const u8 = null,
    arch: []const u8 = @tagName(builtin.cpu.arch),
    /// The refresh's last network error.
    detail: ?anyerror = null,

    fn fail(app: *App, comptime fmt: []const u8, args: anytype) Exit {
        app.err.print("zpkg: " ++ fmt ++ "\n", args) catch {};
        return error.Reported;
    }
};

pub fn main(init: std.process.Init) u8 {
    var alone: Io.Threaded = .init_single_threaded;
    const io = if (fetch.one_thread) alone.io() else init.io;
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &out_buf);
    var err = Io.File.stderr().writerStreaming(io, &err_buf);
    var app: App = .{ .arena = init.arena.allocator(), .gpa = init.gpa, .io = io, .out = &out.interface, .err = &err.interface };
    const ran = run(&app, init);
    if (active) |c| aboutConfig(&app, c) catch {};
    const ok = if (ran) |_| true else |e| blk: {
        if (e != error.Reported) explain(&app, e);
        break :blk false;
    };
    out.interface.flush() catch return 1;
    err.interface.flush() catch {};
    return if (ok) 0 else 1;
}

fn run(app: *App, init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(app.arena);
    var i: usize = 1;
    while (i < args.len and std.mem.startsWith(u8, args[i], "--")) : (i += 2) {
        if (std.mem.eql(u8, args[i], "--help")) return app.out.writeAll(usage);
        if (i + 1 >= args.len) return app.fail("{s} needs a value", .{args[i]});
        const v = args[i + 1];
        if (std.mem.eql(u8, args[i], "--root")) app.root = v //
        else if (std.mem.eql(u8, args[i], "--repo")) app.repo = v //
        else if (std.mem.eql(u8, args[i], "--arch")) app.arch = v //
        else return app.fail("unknown option {s}", .{args[i]});
    }
    if (i >= args.len) {
        try app.err.writeAll(usage);
        return error.Reported;
    }
    const command = args[i];
    const rest = args[i + 1 ..];

    const dir = Io.Dir.cwd().openDir(app.io, app.root, .{ .iterate = true }) catch |e| return app.fail("{s}: {t}", .{ app.root, e });
    // `explain` still uses all of it after this has returned.
    const disk = try app.arena.create(os.OsFs);
    disk.* = .{ .io = app.io, .root = dir };
    const c = try app.arena.create(zpkg.client.Client);
    c.* = .{
        .arena = app.arena,
        .fs = disk.fs(),
        .now = @intCast(@divFloor(Io.Clock.real.now(app.io).nanoseconds, std.time.ns_per_s)),
        .config = .{ .arch = app.arch, .has_loader = on_zigix and std.mem.eql(u8, app.root, "/") },
    };
    active = c;
    const maps = try app.arena.create(sound.Maps);
    maps.* = .{ .root = dir.handle };
    c.sound = .{ .ctx = maps, .maps = sound.Maps.ask, .silent = sound.Maps.silent };

    const Command = enum { init, update, install, remove, upgrade, rollback, list, search, verify, status, confirm, activate, gc };
    const what = std.meta.stringToEnum(Command, command) orelse return app.fail("unknown command {s}", .{command});
    const max_args: usize = switch (what) {
        .install, .remove => std.math.maxInt(usize),
        .init, .rollback, .search, .gc => 1,
        else => 0,
    };
    if (rest.len > max_args or ((what == .init or what == .install or what == .remove) and rest.len == 0)) {
        try app.err.writeAll(usage);
        return error.Reported;
    }

    if (what == .init) {
        const root = Io.Dir.cwd().readFileAlloc(app.io, rest[0], app.arena, .limited(zpkg.limits.max_root)) catch |e| return app.fail("{s}: {t}", .{ rest[0], e });
        // Nothing is there yet that gc could delete.
        c.setUp(root) catch |e| return if (e == error.NoSpaceLeft) app.fail("the disk is full", .{}) else e;
        return app.out.print("repository: {s}\n", .{try c.repository() orelse "without a name"});
    }
    _ = try c.loadState(); // so that nobody makes a lock where there is no zpkg
    const reads = what == .list or what == .search or what == .verify or what == .status;
    if (!reads) {
        // Held until the process ends. A folder that is always there: on a disk without a free inode no file can be made.
        // For its owner only: whoever can open it can lock it, and so keep an update from being confirmed.
        const folder = dir.openFile(app.io, zpkg.client.base ++ "/dl", .{ .allow_directory = true, .follow_symlinks = false }) catch |e| return notLocked(app, e);
        try lockIt(app, folder);
        folder.setPermissions(app.io, .fromMode(0o700)) catch |e| if (e != error.ReadOnlyFileSystem) return notLocked(app, e);
        // An older zpkg, of a generation gone back to, locks this file.
        if (dir.openFile(app.io, zpkg.client.base ++ "/lock", .{ .mode = .read_write, .follow_symlinks = false })) |file| {
            try lockIt(app, file);
        } else |e| if (e != error.FileNotFound) return notLocked(app, e);
    }

    switch (what) {
        .init => unreachable,
        .update => {
            const u = try refresh(app, c);
            try app.out.print("{d} packages, targets version {d}\n", .{ (try c.available(&u)).len, u.targets.version });
        },
        .install => {
            const requests = try app.arena.alloc(zpkg.client.Request, rest.len);
            for (rest, requests) |text, *r| r.* = zpkg.client.Request.parse(text) catch return app.fail("not a package: {s}", .{text});
            try free(app, c);
            var u = try refresh(app, c);
            try show(app, try c.install(&u, requests));
        },
        .upgrade => {
            try free(app, c);
            var u = try refresh(app, c);
            try show(app, try c.upgrade(&u));
        },
        .remove => {
            const names = try app.arena.alloc([]const u8, rest.len);
            for (rest, names) |a, *n| n.* = a;
            try show(app, try c.remove(names));
        },
        .rollback => {
            const to: ?u64 = if (rest.len == 0) null else std.fmt.parseInt(u64, rest[0], 10) catch return app.fail("not a generation: {s}", .{rest[0]});
            try show(app, try c.rollback(to));
        },
        .list => for ((try c.list()).packages) |p|
            try app.out.print("{s} {s}{s}{s}\n", .{ p.info.name, p.info.version, if (p.explicit) "" else " (dependency)", if (p.info.system) " (system)" else "" }),
        .search => {
            const u = try c.stored();
            const all = try c.available(&u);
            std.mem.sort(zpkg.resolve.Candidate, all, {}, struct {
                fn lt(_: void, a: zpkg.resolve.Candidate, b: zpkg.resolve.Candidate) bool {
                    const o = std.mem.order(u8, a.info.name, b.info.name);
                    return if (o == .eq) zpkg.version.order(a.version, b.version) == .gt else o == .lt;
                }
            }.lt);
            for (all) |a| {
                if (rest.len == 1 and std.mem.indexOf(u8, a.info.name, rest[0]) == null and std.ascii.findIgnoreCase(a.info.description, rest[0]) == null) continue;
                try app.out.print("{s} {s}  {s}\n", .{ a.info.name, a.info.version, a.info.description });
            }
        },
        .verify => {
            const bad = try c.verify();
            for (bad) |line| try app.out.print("{s}\n", .{line});
            if (bad.len != 0) return app.fail("{d} problems", .{bad.len});
            try app.out.print("{d} packages verified\n", .{(try c.list()).packages.len});
        },
        .status => {
            const s = try c.loadState();
            if (c.repository()) |name| {
                try app.out.print("repository: {s}\n", .{name orelse "without a name"});
            } else |e| try app.out.print("repository: {t}\n", .{e});
            try app.out.print("generation {d}", .{s.live().number});
            if (s.good.number != 0 and s.good.number != s.live().number) try app.out.print(", before it {d}", .{s.good.number});
            try app.out.writeAll("\n");
            if (s.status == .trial) try app.out.print("update to {d}: {s}, {d} tries left\n", .{ s.target.number, if (s.booted == s.target.number) "running, not confirmed" else "waits for a restart", s.tries });
            if (s.failed != 0) try app.out.print("update to {d} was given up\n", .{s.failed});
            switch (try c.configDue(s)) {
                .no => {},
                .yes => try app.out.writeAll("configuration not finished: leave /etc as it is, then run zpkg activate\n"),
                .at_start => try app.out.writeAll("restart to go back; its configuration follows then\n"),
            }
            // Only for who may look.
            const saved = c.savedCount() catch 0;
            if (saved != 0) try app.out.print("{d} files that people changed are kept in /" ++ zpkg.client.saved_dir ++ "\n", .{saved});
        },
        .confirm => {
            var none: u8 = 0;
            if (on_zigix and std.mem.eql(u8, app.root, "/")) c.kernel_trial = .{ .ctx = &none, .end = endTrial };
            try app.out.print("generation {d} confirmed\n", .{try c.confirm()});
            if (c.kernel_trial_error) |e| app.err.print("zpkg: /dev/trial: {t}; until the next start the kernel restarts the machine if it fails\n", .{e}) catch {};
        },
        .activate => {
            try app.out.print("generation {d}\n", .{(try c.activate()).number});
        },
        .gc => {
            if (rest.len == 1) {
                if (!std.mem.eql(u8, rest[0], "--even-if-damaged")) return app.fail("unknown option {s}", .{rest[0]});
                c.even_if_damaged = true;
            } else if (c.word() == .none) app.err.writeAll("zpkg: this system does not say whether the disk is sound; after a power cut run e2fsck before gc\n") catch {};
            try app.out.print("{d} deleted\n", .{try c.collect()});
            for (c.unreadable.items) |n| try app.out.print("generation {d} cannot be read; it stays, and what may belong to it\n", .{n});
            if (c.configuration_due) return app.fail("the disk is still full, and configuration is not finished: leave /etc as it is, make room, then run zpkg activate", .{});
        },
    }
}

fn lockIt(app: *App, file: Io.File) !void {
    const got = file.tryLock(app.io, .exclusive) catch |e| return notLocked(app, e);
    if (!got) return app.fail("another zpkg is running", .{});
}

fn notLocked(app: *App, e: anyerror) anyerror {
    return switch (e) {
        error.ReadOnlyFileSystem => error.ReadOnly,
        error.AccessDenied, error.PermissionDenied => error.NotPermitted,
        else => app.fail("the lock: {t}", .{e}),
    };
}

fn endTrial(_: *anyopaque) anyerror!void {
    return (trial.Device{}).end();
}

var active: ?*zpkg.client.Client = null;

fn show(app: *App, r: zpkg.client.Result) !void {
    if (r.generation == 0) return app.out.writeAll("nothing to do\n");
    for (r.changes) |ch| {
        if (ch.from == null) try app.out.print("+ {s} {s}\n", .{ ch.name, ch.to.? }) //
        else if (ch.to == null) try app.out.print("- {s} {s}\n", .{ ch.name, ch.from.? }) //
        else try app.out.print("~ {s} {s} -> {s}\n", .{ ch.name, ch.from.?, ch.to.? });
    }
    if (r.unreadable != 0) try app.out.print("the database of generation {d} is damaged: not every change may be listed\n", .{r.unreadable});
    for (r.kept) |k| try app.out.print("kept your /{s}; the new one is /{s}.zpkg-new\n", .{ k, k });
    try app.out.print("generation {d}{s}\n", .{ r.generation, if (r.restart) ": restart to use it" else "" });
    if (r.running_unknown) try app.out.writeAll("it takes effect after a restart: the running system's database cannot be read\n");
}

/// Before the metadata is refreshed: that needs room too.
fn free(app: *App, c: *zpkg.client.Client) !void {
    const n = try c.freeLeftovers();
    if (n != 0) try app.out.print("{d} leftovers of interrupted operations deleted\n", .{n});
    if (c.left_alone.len != 0) try app.out.print("leftovers of interrupted operations stay: {s}; zpkg gc deletes them, after e2fsck\n", .{c.left_alone});
}

/// What became of /etc, whether or not the rest went well.
fn aboutConfig(app: *App, c: *zpkg.client.Client) !void {
    for (c.saved.items) |f| try app.out.print("/{s} was neither the old version nor the new one; what was there is now /{s}\n", .{ f.path, f.copy });
    for (c.unsaved.items) |p| try app.out.print("/{s} is neither the old version nor the new one and stays: it could not be saved in /" ++ zpkg.client.saved_dir ++ "\n", .{p});
    for (c.skipped.items) |p| try app.out.print("left out /{s}: something else is in its place\n", .{p});
}

fn refresh(app: *App, c: *zpkg.client.Client) !zpkg.tuf.Updater {
    const url = app.repo orelse url: {
        const text = try c.fs.readFile(app.arena, "etc/zpkg/repo", 4096) orelse return app.fail("no repository: /etc/zpkg/repo or --repo", .{});
        break :url std.mem.trim(u8, std.mem.sliceTo(text, '\n'), " \r\t");
    };
    if (std.mem.startsWith(u8, url, "file://")) {
        const f = try app.arena.create(fetch.DirFetcher);
        f.* = .{ .io = app.io, .dir = Io.Dir.cwd().openDir(app.io, url["file://".len..], .{}) catch |e| return app.fail("{s}: {t}", .{ url, e }) };
        return c.refresh(f.fetcher());
    }
    if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) return app.fail("not a repository address: {s}", .{url});
    const base = std.mem.trimEnd(u8, url, "/");
    const f = try app.arena.create(fetch.HttpFetcher);
    f.* = .init(app.gpa, app.io, try std.fmt.allocPrint(app.arena, "{s}/metadata", .{base}), try std.fmt.allocPrint(app.arena, "{s}/targets", .{base}));
    // It lives as long as the process: packages are fetched with it after this.
    return c.refresh(f.fetcher()) catch |e| {
        if (e == error.FetchFailed) app.detail = f.last_error;
        return e;
    };
}

fn isDue(c: *zpkg.client.Client) !bool {
    return try c.configDue(try c.loadState()) == .yes;
}

fn explain(app: *App, e: anyerror) void {
    const c = active;
    // `isDue` reads a database too.
    const refused = if (c) |x| x.refused else "";
    if (c) |x| if (isDue(x) catch false)
        app.err.writeAll("zpkg: configuration is not finished: leave /etc as it is until zpkg activate has run\n") catch {};
    const r: zpkg.resolve.Report = if (c) |x| x.report else .{};
    const by = if (r.needed_by.len != 0) r.needed_by else "you";
    const told: Exit = switch (e) {
        error.Unsatisfiable => app.fail("no version of {s} is what {s} asked for", .{ r.name, by }),
        error.NotInstalled => app.fail("{s} is not installed", .{r.name}),
        error.StillNeeded => app.fail("{s} is needed by {s}", .{ r.name, by }),
        error.FileConflict => app.fail("two packages have {s}", .{if (c) |x| x.conflict else ""}),
        error.NotSetUp => app.fail("not set up here: zpkg init ROOT.json", .{}),
        error.AlreadySetUp => app.fail("already set up", .{}),
        error.ClockWentBack => app.fail("the clock is behind the last update; set it first", .{}),
        error.Expired => app.fail("the repository's metadata has expired", .{}),
        error.Rollback => app.fail("the repository offers older metadata than seen before", .{}),
        error.OtherRepository => app.fail("the repository's new root is for another repository", .{}),
        error.Unsigned => app.fail("metadata without enough valid signatures", .{}),
        error.HashMismatch => app.fail("a file is not the one that was signed", .{}),
        error.FetchFailed => if (app.detail) |d| app.fail("download failed: {t}", .{d}) else app.fail("download failed", .{}),
        error.NotFound => app.fail("the repository lacks a file it lists", .{}),
        error.UpdatePending => app.fail("a system update waits: restart, then zpkg confirm; or zpkg rollback", .{}),
        error.NoUpdatePending => app.fail("no update to confirm", .{}),
        error.NotBootedYet => app.fail("the update is not running yet: restart first", .{}),
        error.LoaderNotSeen => app.fail("restart once before a system update: the boot loader has not seen zpkg yet", .{}),
        error.NoSpaceLeft => app.fail("the disk is full. zpkg gc makes room: it deletes every generation but the current one and the one before it, and what interrupted operations left. After a power cut run e2fsck first", .{}),
        error.NotSound => app.fail("the disk is not known to be sound, and deleting could destroy files in use: run e2fsck from another system, restart, then zpkg gc. zpkg gc --even-if-damaged deletes all the same", .{}),
        error.ReadOnly => app.fail("the disk is read-only; after a power cut it may need e2fsck", .{}),
        error.NotPermitted => app.fail("not permitted; zpkg changes the system as root", .{}),
        error.NotShowable => app.fail("the root has a repository name or a key id with characters that are not allowed", .{}),
        error.InvalidManifest => if (refused.len != 0) app.fail("the repository's list is refused for one package: {s}", .{refused}) else app.fail("{t}", .{e}),
        error.DatabaseDamaged => if (refused.len != 0) app.fail("the package database is refused for one package: {s}. zpkg rollback goes back to the generation before", .{refused}) else app.fail("the package database is damaged: zpkg rollback goes back to the generation before. After a power cut run e2fsck first", .{}),
        error.NoSuchGeneration => app.fail("no such generation", .{}),
        else => app.fail("{t}", .{e}),
    };
    std.debug.assert(told == error.Reported);
}
