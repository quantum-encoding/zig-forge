//! The package client: generations, the database, configuration, and the one write that commits.
//! DECISIONS.md sections 6 to 8 say why it is built this way.

const std = @import("std");
const vfs = @import("vfs.zig");
const tar = @import("tar.zig");
const tuf = @import("tuf.zig");
const json = @import("json.zig");
const slots = @import("slots.zig");
const state = @import("state.zig");
const limits = @import("limits.zig");
const package = @import("package.zig");
const resolve = @import("resolve.zig");
const version = @import("version.zig");
const manifest = @import("manifest.zig");
const Allocator = std.mem.Allocator;
const State = state.State;

pub const base = "zpkg";
pub const current_link = "run/zpkg/current";
const beside = ".zpkg-new";
/// Where a person's version of a configuration file goes when /etc has to have another one: /N/path below
/// it. Nothing reads these as configuration, as programs do with everything in a conf.d.
pub const saved_dir = "var/lib/zpkg/saved";
/// The latest time at which metadata was accepted; "+" as `tuf.MetaStore` says.
const clock = "+clock";

pub const Error = package.Error || tuf.Error || tuf.FetchError || tuf.StoreError || resolve.Error || error{
    /// No /zpkg here yet.
    NotSetUp,
    AlreadySetUp,
    /// Neither copy of the state, or the database it names, is readable.
    StateDamaged,
    DatabaseDamaged,
    /// The clock says less than when metadata was last accepted.
    ClockWentBack,
    /// The archive's manifest is not what the signed metadata says about the package.
    SignedInfoMismatch,
    /// Two packages with one file.
    FileConflict,
    NotInstalled,
    StillNeeded,
    /// An update waits for its restart or its confirmation.
    UpdatePending,
    NoUpdatePending,
    NotBootedYet,
    /// The boot loader has not read the state yet, so a system update could not be tried first.
    LoaderNotSeen,
    NoSuchGeneration,
    KernelPathTooLong,
    /// The filesystem is not known to be sound, or no longer.
    NotSound,
};

pub const Config = struct {
    /// "x86_64" or "aarch64".
    arch: []const u8,
    policy: tuf.Policy = .strict,
    /// The boot loader here reads the state, so `system` packages are refused until it has.
    has_loader: bool = false,
};

pub const Package = struct {
    info: manifest.Info,
    /// Asked for by name, rather than needed by another.
    explicit: bool,
    /// Directory in /zpkg/store.
    store: []const u8,
    manifest_sha256: [32]u8,

    fn same(a: Package, b: Package) bool {
        return a.explicit == b.explicit and std.mem.eql(u8, a.store, b.store);
    }
};

pub const Database = struct {
    number: u64,
    packages: []const Package,

    pub fn find(d: Database, name: []const u8) ?Package {
        for (d.packages) |p| if (std.mem.eql(u8, p.info.name, name)) return p;
        return null;
    }
};

pub const Request = struct {
    name: []const u8,
    constraint: version.Constraint = .any,

    /// "name", "name=1.2.3" or "name>=1,<2".
    pub fn parse(text: []const u8) error{InvalidManifest}!Request {
        const end = std.mem.indexOfAny(u8, text, "=<>") orelse text.len;
        if (!manifest.validName(text[0..end])) return error.InvalidManifest;
        if (end == text.len) return .{ .name = text };
        return .{ .name = text[0..end], .constraint = version.Constraint.parse(text[end..]) catch return error.InvalidManifest };
    }
};

pub const Change = struct { name: []const u8, from: ?[]const u8, to: ?[]const u8 };

pub const Result = struct {
    /// 0 when there was nothing to do.
    generation: u64 = 0,
    changes: []const Change = &.{},
    /// Configuration files a person had changed; the new version is beside them.
    kept: []const []const u8 = &.{},
    /// Configuration files that could not be put in place, because something else is there.
    skipped: []const []const u8 = &.{},
    /// The change is tried at the next boot.
    restart: bool = false,
    /// The generation gone back from, if it cannot be read: then `changes` does not say all.
    unreadable: u64 = 0,
    /// The database of the system that runs until the restart cannot be read.
    running_unknown: bool = false,
};

pub const Saved = struct { path: []const u8, copy: []const u8 };

const Action = struct {
    path: []const u8,
    do: enum { write, beside, delete },
    /// Below /zpkg/store.
    from: []const u8 = "",
    mode: u16 = 0,
};

const Plan = struct { to: u64, actions: []const Action };

pub const Client = struct {
    /// Everything returned lives here.
    arena: Allocator,
    fs: vfs.Fs,
    /// Seconds since 1970.
    now: i64,
    config: Config,
    /// Filled when `resolve` fails.
    report: resolve.Report = .{},
    /// The package and field for which a list of packages, offered or installed, is refused.
    refused: []const u8 = "",
    /// The path when `FileConflict`.
    conflict: []const u8 = "",
    /// Configuration files that found no place in /etc.
    skipped: std.ArrayList([]const u8) = .empty,
    /// Files in /etc that a person changed while configuration was due, and where their versions are.
    saved: std.ArrayList(Saved) = .empty,
    /// Such files whose versions could not be saved: they are as the person left them.
    unsaved: std.ArrayList([]const u8) = .empty,
    /// Below `saved_dir`, for this run.
    save_number: u64 = 0,
    /// Names may have been deleted, by this run or by one that was killed, and not flushed.
    unflushed: bool = true,
    /// What this operation has made and no state names, newest last.
    made: std.ArrayList([]const u8) = .empty,
    /// The kernel's side of an update on trial, where it has one.
    kernel_trial: ?KernelTrial = null,
    /// Why `confirm` could not end it. The update is confirmed all the same.
    kernel_trial_error: ?anyerror = null,
    /// Whether the filesystem is known to be sound. Without it only `collect` deletes.
    sound: ?Sound = null,
    /// `collect` deletes although the kernel does not call the filesystem sound. A person's decision.
    even_if_damaged: bool = false,
    /// Why `freeLeftovers` left something where it is, for people.
    left_alone: []const u8 = "",
    /// Generations that `collect` kept without being able to read them.
    unreadable: std.ArrayList(u64) = .empty,
    /// `collect` freed what it could, and there is still no room for the configuration that is due.
    configuration_due: bool = false,

    pub const KernelTrial = struct { ctx: *anyopaque, end: *const fn (*anyopaque) anyerror!void };

    /// Says whether no block of the filesystem that `folder` is on belongs to two files or is marked as
    /// free while a file has it, as of now. "No" also when that is not known.
    pub const Sound = struct {
        ctx: *anyopaque,
        maps: *const fn (*anyopaque, folder: []const u8) bool,
        /// Whether the kernel is one that never says anything about it.
        silent: *const fn (*anyopaque, folder: []const u8) bool = never,

        fn never(_: *anyopaque, _: []const u8) bool {
            return false;
        }
    };

    fn print(c: *Client, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(c.arena, fmt, args);
    }

    // ---- the state ----

    fn statePair(c: *Client) slots.Pair {
        return .{ .fs = c.fs, .path = state.path, .max = State.encoded_len, .fixed = state.file_size };
    }

    /// Make /zpkg with an empty database. `root` is the trusted root.json, checked here.
    pub fn setUp(c: *Client, root: []const u8) Error!void {
        _ = try tuf.loadRoot(c.arena, root, c.config.policy);
        if (c.loadState()) |_| return error.AlreadySetUp else |e| switch (e) {
            error.NotSetUp => {},
            error.StateDamaged => return error.AlreadySetUp,
            else => return e,
        }
        for ([_][]const u8{ "", "/meta", "/store", "/gen", "/plan", "/dl" }) |d| {
            const dir = try c.print(base ++ "{s}", .{d});
            try c.fs.mkdir(dir);
        }
        try c.fs.syncDir(base);
        try c.fs.syncDir("");
        const meta = c.metaStore();
        try meta.save(meta.ctx, "root", root);
        const db = try c.writeGeneration(.{}, &.{});
        const s: State = .{ .target = db, .config = db.number, .highest = db.number };
        // The first makes it set up. Twice, so that both files exist from now on.
        try c.saveState(s);
        try c.saveState(s);
    }

    pub fn loadState(c: *Client) Error!State {
        const second = try c.fs.lstat(state.path ++ ".1") != null;
        if (!second and try c.fs.lstat(state.path ++ ".0") == null) return error.NotSetUp;
        // The first file alone and unreadable: setting up was cut off while writing it.
        const d = try c.statePair().read(c.arena) orelse return if (second) error.StateDamaged else error.NotSetUp;
        var s = State.decode(d.payload) orelse return error.StateDamaged;
        // The one that cannot be read may have been the newer one, and name a higher generation.
        if (d.alone) s.or_higher = true;
        return s;
    }

    /// Of all generations on the disk and in the state.
    fn highestThere(c: *Client, s: State) Error!u64 {
        return @max(try c.nextNumber(base ++ "/gen") - 1, s.highest, s.target.number, s.good.number, s.booted, s.config, s.failed);
    }

    /// Before anything can be given blocks: a power cut could bring a deleted name back with blocks that are
    /// another file's by then.
    fn flushDeletions(c: *Client) Error!void {
        if (!c.unflushed) return;
        try c.fs.syncAll(&.{ base ++ "/gen", base ++ "/store", base ++ "/plan", base ++ "/dl" });
        c.unflushed = false;
    }

    fn saveState(c: *Client, s: State) Error!void {
        // It makes the second state file if that is gone.
        try c.flushDeletions();
        try c.statePair().write(c.arena, &s.encode());
    }

    // ---- the database ----

    pub fn loadDatabase(c: *Client, g: state.Generation) Error!Database {
        const text = try c.fs.readFile(c.arena, try c.print(base ++ "/gen/{d}/db.json", .{g.number}), limits.max_db) orelse return error.DatabaseDamaged;
        if (!std.mem.eql(u8, &json.hexDigest(text), &std.fmt.bytesToHex(g.db_sha256, .lower))) return error.DatabaseDamaged;
        return c.parseDatabase(text) catch |e| if (e == error.OutOfMemory) e else error.DatabaseDamaged;
    }

    fn parseInfo(c: *Client, o: json.ObjectMap) Error!manifest.Info {
        const info = try manifest.Info.read(c.arena, o);
        info.check() catch |e| {
            const field = info.refused();
            // Only what is known to be a name and a version is shown.
            c.refused = switch (field) {
                .name => "a package's name",
                .version, .arch => try c.print("{s}: {t}", .{ info.name, field }),
                .description, .depends => try c.print("{s} {s}: {t}", .{ info.name, info.version, field }),
            };
            return e;
        };
        return info;
    }

    fn parseDatabase(c: *Client, text: []const u8) Error!Database {
        c.refused = "";
        const o = try json.object(try json.parse(c.arena, text));
        if (try json.getInt(o, "format", 1) != 1) return error.DatabaseDamaged;
        const items = try json.getArray(o, "packages");
        const out = try c.arena.alloc(Package, items.len);
        for (items, out) |v, *p| {
            const po = try json.object(v);
            const store = try json.getString(po, "store");
            if (!tar.safePath(store) or std.mem.indexOfScalar(u8, store, '/') != null) return error.DatabaseDamaged;
            p.* = .{
                .info = try c.parseInfo(po),
                .explicit = try json.getBool(po, "explicit", false),
                .store = store,
                .manifest_sha256 = try json.unhex(32, try json.getString(po, "manifest_sha256")),
            };
        }
        return .{ .number = @intCast(try json.getInt(o, "number", 1)), .packages = out };
    }

    fn encodeDatabase(c: *Client, number: u64, packages: []const Package) Error![]const u8 {
        const JsonPackage = struct {
            name: []const u8,
            version: []const u8,
            arch: []const u8,
            description: []const u8,
            system: bool,
            depends: []const manifest.Depend,
            explicit: bool,
            store: []const u8,
            manifest_sha256: []const u8,
        };
        const items = try c.arena.alloc(JsonPackage, packages.len);
        for (packages, items) |p, *j| j.* = .{
            .name = p.info.name,
            .version = p.info.version,
            .arch = p.info.arch,
            .description = p.info.description,
            .system = p.info.system,
            .depends = p.info.depends,
            .explicit = p.explicit,
            .store = p.store,
            .manifest_sha256 = try c.arena.dupe(u8, &std.fmt.bytesToHex(p.manifest_sha256, .lower)),
        };
        return json.stringify(c.arena, .{ .format = 1, .number = number, .packages = items });
    }

    fn loadManifest(c: *Client, p: Package) Error!manifest.Manifest {
        const text = try c.fs.readFile(c.arena, try c.print(base ++ "/store/{s}/" ++ manifest.member, .{p.store}), limits.max_manifest) orelse return error.DatabaseDamaged;
        if (!std.mem.eql(u8, &json.hexDigest(text), &std.fmt.bytesToHex(p.manifest_sha256, .lower))) return error.DatabaseDamaged;
        return .parse(c.arena, text);
    }

    /// One more than any number in use in `dir`, whoever left it there: names are never used twice.
    fn nextNumber(c: *Client, dir: []const u8) Error!u64 {
        var max: u64 = 0;
        for (try c.fs.list(c.arena, dir)) |e| {
            var n: u64 = 0;
            for (e.name) |ch| {
                if (!std.ascii.isDigit(ch)) break;
                n = n *| 10 +| (ch - '0');
            }
            if (n < 1 << 60) max = @max(max, n);
        }
        return max + 1;
    }

    /// The links and the database of a new generation, flushed. Nothing refers to it yet.
    fn writeGeneration(c: *Client, s: State, packages: []const Package) Error!state.Generation {
        const number = try c.highestThere(s) + 1;
        const dir = try c.print(base ++ "/gen/{d}", .{number});
        const tree = try c.print("{s}/tree", .{dir});
        try c.made.append(c.arena, dir);
        try c.fs.mkdirNew(dir);
        try c.fs.mkdirNew(tree);
        var seen: std.array_hash_map.String(tar.Kind) = .empty;
        var kernel: state.Kernel = .{};
        for (packages) |p| {
            const m = try c.loadManifest(p);
            for (m.files) |f| {
                if (p.info.system and std.mem.eql(u8, f.path, manifest.kernel_path) and f.kind == .file) {
                    if (kernel.path.len != 0) return c.conflicts(f.path);
                    const path = try c.print(base ++ "/store/{s}/{s}", .{ p.store, f.path });
                    if (path.len > state.max_kernel_path) return error.KernelPathTooLong;
                    kernel = .{ .path = path, .size = f.size, .sha256 = f.sha256.? };
                }
                const entry = try seen.getOrPut(c.arena, f.path);
                if (entry.found_existing) {
                    if (f.kind == .dir and entry.value_ptr.* == .dir) continue;
                    return c.conflicts(f.path);
                }
                entry.value_ptr.* = f.kind;
                const at = try c.print("{s}/{s}", .{ tree, f.path });
                if (f.kind == .dir) {
                    try c.fs.mkdirNew(at);
                } else {
                    try c.fs.symlink(try c.linkInto(p.store, f.path), at);
                }
            }
        }
        for (seen.keys(), seen.values()) |path, kind|
            if (kind == .dir) try c.fs.syncDir(try c.print("{s}/{s}", .{ tree, path }));
        try c.fs.syncDir(tree);
        const text = try c.encodeDatabase(number, packages);
        try c.fs.writeNew(try c.print("{s}/db.json", .{dir}), 0o644, text);
        try c.fs.syncDir(dir);
        try c.fs.syncDir(base ++ "/gen");
        return .{ .number = number, .db_sha256 = try json.unhex(32, &json.hexDigest(text)), .kernel = kernel };
    }

    /// What a generation's link at `path` points to.
    fn linkInto(c: *Client, store: []const u8, path: []const u8) Allocator.Error![]const u8 {
        var up: std.ArrayList(u8) = .empty;
        for (0..std.mem.count(u8, path, "/") + 3) |_| try up.appendSlice(c.arena, "../");
        return c.print("{s}store/{s}/{s}", .{ up.items, store, path });
    }

    fn conflicts(c: *Client, path: []const u8) Error {
        c.conflict = path;
        return error.FileConflict;
    }

    // ---- configuration ----

    const ConfigFile = struct { file: manifest.File, store: []const u8 };

    fn configOf(c: *Client, number: u64) Error!std.array_hash_map.String(ConfigFile) {
        var map: std.array_hash_map.String(ConfigFile) = .empty;
        if (number == 0) return map;
        for ((try c.databaseOf(number)).packages) |p| {
            for ((try c.loadManifest(p)).files) |f|
                if (f.isConfig()) try map.put(c.arena, f.path, .{ .file = f, .store = p.store });
        }
        return map;
    }

    /// Decide what happens to each file in /etc on the way from one generation to another.
    fn makePlan(c: *Client, from: u64, to: u64) Error!Plan {
        // If it is not known what was there, all that differs counts as a person's.
        const old = c.configOf(from) catch |e| if (e == error.OutOfMemory) return e else std.array_hash_map.String(ConfigFile).empty;
        const new = try c.configOf(to);
        var actions: std.ArrayList(Action) = .empty;
        for (new.keys(), new.values()) |path, n| {
            const source = try c.print("{s}/{s}", .{ n.store, path });
            const want = n.file.sha256.?;
            const now_there = try c.contentOf(path);
            const before: ?[32]u8 = if (old.get(path)) |o| o.file.sha256.? else null;
            if (before) |b| if (std.mem.eql(u8, &b, &want)) continue;
            switch (now_there) {
                // Removed by a person if it had been there.
                .nothing => if (before == null) try actions.append(c.arena, .{ .path = path, .do = .write, .from = source, .mode = n.file.mode }),
                .file => |h| {
                    if (std.mem.eql(u8, &h, &want)) continue;
                    const untouched = if (before) |b| std.mem.eql(u8, &b, &h) else false;
                    try actions.append(c.arena, .{ .path = path, .do = if (untouched) .write else .beside, .from = source, .mode = n.file.mode });
                },
                .other => try actions.append(c.arena, .{ .path = path, .do = .beside, .from = source, .mode = n.file.mode }),
            }
        }
        for (old.keys(), old.values()) |path, o| {
            if (new.contains(path)) continue;
            switch (try c.contentOf(path)) {
                .file => |h| if (std.mem.eql(u8, &h, &o.file.sha256.?)) try actions.append(c.arena, .{ .path = path, .do = .delete }),
                else => {},
            }
        }
        return .{ .to = to, .actions = actions.items };
    }

    const Content = union(enum) { nothing, file: [32]u8, other };

    fn contentOf(c: *Client, path: []const u8) Error!Content {
        const st = try c.fs.lstat(path) orelse return .nothing;
        if (st.kind != .file) return .other;
        return .{ .file = (try package.hashFile(c.fs, path)).sha256 };
    }

    /// Write the plan down, flushed, and enter it in `s`. One without actions is as good as carried out.
    fn recordPlan(c: *Client, s: *State, plan: Plan) Error!void {
        if (plan.actions.len == 0) {
            s.config = plan.to;
            return;
        }
        const number = try c.nextNumber(base ++ "/plan");
        const text = try json.stringify(c.arena, plan);
        if (text.len > limits.max_plan) return error.TooLarge;
        const path = try c.print(base ++ "/plan/{d}.json", .{number});
        try c.made.append(c.arena, path);
        try c.fs.writeNew(path, 0o644, text);
        try c.fs.syncDir(base ++ "/plan");
        s.plan = number;
        s.plan_sha256 = try json.unhex(32, &json.hexDigest(text));
    }

    pub const Due = enum {
        no,
        yes,
        /// The generation that runs is on its way out: the next start does it.
        at_start,
    };

    /// Whether /etc is still to become that of the generation that should be running.
    pub fn configDue(c: *Client, s: State) Error!Due {
        const live = s.live();
        if (s.plan == 0 and s.config == live.number) return .no;
        if (s.booted != 0 and s.booted != live.number) {
            const running = c.databaseOf(s.booted) catch |e| return if (e == error.OutOfMemory) e else .at_start;
            if (!c.sameSystem(running, try c.loadDatabase(live))) return .at_start;
        }
        return .yes;
    }

    /// Whatever comes next builds on this state and this /etc.
    fn settle(c: *Client, s: State) Error!State {
        try c.flushDeletions();
        try c.statePair().settle(c.arena);
        return if (try c.configDue(s) == .yes) c.configure(s) else s;
    }

    /// Make /etc that of the generation that should be running.
    fn configure(c: *Client, from: State) Error!State {
        try c.flushDeletions();
        var s = try c.settlePlan(from);
        const to = s.live().number;
        if (s.config == to) return s;
        errdefer c.takeBack();
        try c.recordPlan(&s, try c.makePlan(s.config, to));
        try c.commit(s);
        return c.settlePlan(s);
    }

    /// Deal with the plan the state names, from the start, whether or not some of it was done: carry it out
    /// if it leads to the generation that should be running, undo it if that one was given up. What /etc
    /// has no place for is left out and listed in `skipped`: the generation runs already, and every later
    /// operation begins here.
    fn settlePlan(c: *Client, s: State) Error!State {
        try c.statePair().settle(c.arena);
        if (s.plan == 0) return s;
        const plan = try c.loadPlan(s);
        const forward = plan.to == s.live().number;
        // Only what undoing puts back is needed; to know a person's changes there are copies.
        const before = c.configOf(s.config) catch |e| if (e == error.OutOfMemory or !forward) return e else std.array_hash_map.String(ConfigFile).empty;
        for (plan.actions) |a| {
            const path = if (a.do == .beside) try c.print("{s}" ++ beside, .{a.path}) else a.path;
            c.carryOut(a, path, before.get(a.path), forward) catch |e| switch (e) {
                error.FileNotFound, error.PathAlreadyExists, error.NotDir, error.IsDir, error.NotPermitted => try c.skipped.append(c.arena, path),
                else => return e,
            };
        }
        var done = s;
        done.plan = 0;
        done.plan_sha256 = @splat(0);
        if (forward) done.config = plan.to;
        try c.saveState(done);
        return done;
    }

    const Version = struct { bytes: []const u8, mode: u16 };

    fn carryOut(c: *Client, a: Action, path: []const u8, before: ?ConfigFile, forward: bool) Error!void {
        const new = if (a.do == .delete) null else try c.fromStore(a.from, a.mode, forward);
        const old = if (before) |b| try c.fromStore(try c.print("{s}/{s}", .{ b.store, a.path }), b.file.mode, !forward) else null;
        var left: Left = .as_it_is;
        if (a.do != .beside) if (try c.fs.lstat(path)) |st| {
            if (st.kind != .file) return error.PathAlreadyExists;
            left = try c.leftOf(path, st.size, old, new) orelse edited: {
                // Changed by a person since the plan was made. On removal such a file stays, as always.
                if (forward and new == null) return;
                c.save(path) catch |e| switch (e) {
                    error.FileNotFound, error.PathAlreadyExists, error.NotDir, error.IsDir, error.NotPermitted => return c.unsaved.append(c.arena, path),
                    else => return e,
                };
                break :edited .as_it_is;
            };
        };
        if (if (forward) new else old) |v| try c.putConfig(path, v, left) else try c.dropConfig(path);
    }

    /// One that is only compared with may be unreadable: then what is there counts as a person's.
    fn fromStore(c: *Client, from: []const u8, mode: u16, wanted: bool) Error!?Version {
        const bytes = try c.fs.readFile(c.arena, try c.print(base ++ "/store/{s}", .{from}), limits.max_config);
        return .{ .mode = mode, .bytes = bytes orelse return if (wanted) error.DatabaseDamaged else null };
    }

    /// How to make one whole version of it, before anything that needs room.
    const Left = union(enum) { as_it_is, length: usize, nothing };

    /// Null unless what is there is the old version, the new one, or what `putConfig` can leave of the two
    /// when the power fails, as far as that can be told from an edit.
    fn leftOf(c: *Client, path: []const u8, size: u64, old: ?Version, new: ?Version) Error!?Left {
        if (size > limits.max_config) return null;
        const is = try c.fs.readFile(c.arena, path, limits.max_config) orelse return null;
        for ([_]?Version{ old, new }) |v| if (v) |x| if (std.mem.eql(u8, is, x.bytes)) return .as_it_is;
        const n = (new orelse return null).bytes;
        const fresh = old == null;
        const o = if (old) |v| v.bytes else "";
        const short, const long = if (o.len < n.len) .{ o, n } else .{ n, o };
        // As long as the old one is as written over it, if both have one length; else nothing was added yet.
        const least = if (fresh or o.len == n.len) short.len else short.len + 1;
        if (is.len > long.len or is.len < least) return null;
        // The end of the longer one comes first, and goes last. What was not flushed can be zeros.
        const grown = try std.mem.concat(c.arena, u8, &.{ short, long[short.len..] });
        const zeros = try c.arena.dupe(u8, grown);
        @memset(zeros[short.len..], 0);
        var torn = is.len < long.len;
        var at: usize = 0;
        while (at < is.len) : (at += sector) {
            const part = is[at..@min(is.len, at + sector)];
            if (std.mem.eql(u8, grown[at..][0..part.len], part)) continue;
            if (std.mem.eql(u8, zeros[at..][0..part.len], part)) {
                torn = true;
            } else if (is.len != long.len or !std.mem.eql(u8, long[at..][0..part.len], part)) return null;
        }
        if (!torn) return .as_it_is;
        // The beginning is written once the end is safe.
        if (!std.mem.startsWith(u8, is, short)) return null;
        return if (fresh) .nothing else .{ .length = short.len };
    }

    /// The least that a disk writes whole.
    const sector = 512;

    /// Copy a person's file to a place of its own, flushed, for whoever could read it and nobody else.
    fn save(c: *Client, path: []const u8) Error!void {
        const hash = try package.hashFile(c.fs, path);
        try c.fs.mkdirAll(vfs.parentOf(saved_dir));
        if (try c.fs.lstat(saved_dir)) |st| {
            if (st.kind != .dir) return error.NotDir;
            if (st.mode & 0o077 != 0) return error.NotPermitted;
            // A run that was interrupted may have saved it already.
            for (try c.fs.list(c.arena, saved_dir)) |e| {
                const copy = try c.print(saved_dir ++ "/{s}/{s}", .{ e.name, path });
                const there = try c.fs.lstat(copy) orelse continue;
                if (there.kind != .file or !std.mem.eql(u8, &(try package.hashFile(c.fs, copy)).sha256, &hash.sha256)) continue;
                return c.saved.append(c.arena, .{ .path = path, .copy = copy });
            }
        } else {
            try c.fs.mkdirOwn(saved_dir);
            try c.fs.syncDir(vfs.parentOf(saved_dir));
        }
        if (c.save_number == 0) c.save_number = try c.nextNumber(saved_dir);
        const top = try c.print(saved_dir ++ "/{d}", .{c.save_number});
        const copy = try c.print("{s}/{s}", .{ top, path });
        var end = top.len;
        while (true) {
            const dir = copy[0..end];
            if (try c.fs.lstat(dir) == null) {
                try c.fs.mkdirOwn(dir);
                try c.fs.syncDir(vfs.parentOf(dir));
            }
            end = std.mem.indexOfScalarPos(u8, copy, end + 1, '/') orelse break;
        }
        {
            const from = try c.fs.openRead(path);
            defer c.fs.close(from);
            const to = try c.fs.createNew(copy, 0o600);
            defer c.fs.close(to);
            errdefer c.fs.unlink(copy) catch {};
            try c.fs.ownAs(from, to);
            var buf: [16384]u8 = undefined;
            var at: u64 = 0;
            while (true) {
                const n = try c.fs.read(from, at, &buf);
                if (n == 0) break;
                try c.fs.write(to, at, buf[0..n]);
                at += n;
            }
            try c.fs.sync(to);
        }
        try c.fs.syncDir(vfs.parentOf(copy));
        try c.saved.append(c.arena, .{ .path = path, .copy = copy });
    }

    fn loadPlan(c: *Client, s: State) Error!Plan {
        const text = try c.fs.readFile(c.arena, try c.print(base ++ "/plan/{d}.json", .{s.plan}), limits.max_plan) orelse return error.StateDamaged;
        if (!std.mem.eql(u8, &json.hexDigest(text), &std.fmt.bytesToHex(s.plan_sha256, .lower))) return error.StateDamaged;
        return std.json.parseFromSliceLeaky(Plan, c.arena, text, .{}) catch return error.StateDamaged;
    }

    fn dropConfig(c: *Client, path: []const u8) Error!void {
        // Gone already: perhaps by a run that ended before it could flush that.
        c.fs.unlink(path) catch |e| if (e != error.FileNotFound) return e;
        if (try c.fs.lstat(vfs.parentOf(path)) == null) return;
        try c.fs.syncDir(vfs.parentOf(path));
    }

    /// Whole or not at all, whatever room the disk has: that there is not enough is found out behind the end of
    /// what is there, and taken back. A power cut can leave some of each version, but only at
    /// the longer one's length, where neither needs more room; and the plan is carried out again before
    /// anything reads it.
    fn putConfig(c: *Client, path: []const u8, v: Version, left: Left) Error!void {
        try c.fs.mkdirAll(vfs.parentOf(path));
        if (left == .nothing) try c.fs.unlink(path);
        if (c.fs.openWrite(path)) |h| {
            defer c.fs.close(h);
            if (left == .length) {
                try c.fs.setLen(h, left.length);
                try c.fs.sync(h);
            }
            const has: usize = @intCast((try c.fs.lstat(path) orelse return error.FileNotFound).size);
            if (v.bytes.len > has) {
                errdefer c.fs.setLen(h, has) catch {};
                try c.fs.write(h, has, v.bytes[has..]);
                try c.fs.sync(h);
            }
            try c.fs.write(h, 0, v.bytes[0..@min(has, v.bytes.len)]);
            try c.fs.sync(h);
            try c.fs.setLen(h, v.bytes.len);
            try c.fs.sync(h);
        } else |e| {
            if (e != error.FileNotFound) return e;
            const h = try c.fs.createNew(path, v.mode);
            defer c.fs.close(h);
            errdefer c.fs.unlink(path) catch {};
            try c.fs.write(h, 0, v.bytes);
            try c.fs.sync(h);
        }
        // All the way up: a run that was interrupted may have made the directories, and not flushed them.
        var dir = path;
        while (dir.len != 0) {
            dir = vfs.parentOf(dir);
            try c.fs.syncDir(dir);
        }
    }

    // ---- switching ----

    fn link(c: *Client, number: u64) Error!void {
        try c.fs.mkdirAll(vfs.parentOf(current_link));
        try c.fs.replaceLink(try c.print("/" ++ base ++ "/gen/{d}/tree", .{number}), current_link);
    }

    /// Whether `a` and `b` boot the same system.
    fn sameSystem(c: *Client, a: Database, b: Database) bool {
        _ = c;
        for ([_][2]Database{ .{ a, b }, .{ b, a } }) |pair| for (pair[0].packages) |p| {
            if (!p.info.system) continue;
            const q = pair[1].find(p.info.name) orelse return false;
            if (!std.mem.eql(u8, p.store, q.store)) return false;
        };
        return true;
    }

    /// Make `g` the generation of this machine: now, or on trial at the next boot.
    fn switchTo(c: *Client, s: State, g: state.Generation) Error!Result {
        const readable = try c.readableOf(s.target);
        const old = readable orelse Database{ .number = s.target.number, .packages = &.{} };
        const new = try c.loadDatabase(g);
        var next = s;
        next.good = s.target;
        next.target = g;
        next.failed = 0;
        if (readable == null) {
            // Nobody can go back to it, and `gc` could not tell what it needs.
            next.failed = s.target.number;
            next.good = if (s.good.number != 0 and try c.readableOf(s.good) != null) s.good else g;
        }
        next.highest = if (s.highest == 0 or s.or_higher) try c.highestThere(s) else @max(s.highest, g.number);
        next.or_higher = false;
        const running: ?Database = if (s.booted == 0 or s.booted == old.number) readable else c.databaseOf(s.booted) catch null;
        // Only a boot loader that reads the state writes `booted`. Without one there are no trials
        // and `system` packages are like others.
        // One that cannot be read counts as another system, if there can be one.
        const other_system = if (running) |r| !c.sameSystem(r, new) else s.booted != 0;
        if (other_system and s.booted == 0 and c.config.has_loader) return error.LoaderNotSeen;
        const restart = other_system and s.booted != 0;
        var kept: []const []const u8 = &.{};
        if (restart) {
            // A trial needs another one to fall back on.
            if (next.good.number != g.number) {
                next.status = .trial;
                next.tries = state.max_tries;
            }
            try c.commit(next);
        } else {
            // One that `settle` left for the next start.
            const now = try c.settlePlan(s);
            next.plan = now.plan;
            next.plan_sha256 = now.plan_sha256;
            next.config = now.config;
            const plan = try c.makePlan(next.config, g.number);
            kept = try c.keptBy(plan);
            try c.recordPlan(&next, plan);
            try c.commit(next);
            try c.link(g.number);
            _ = try c.settlePlan(next);
        }
        return .{ .generation = g.number, .changes = try c.diff(old, new), .kept = kept, .skipped = c.skipped.items, .restart = restart, .unreadable = if (readable == null) old.number else 0, .running_unknown = running == null and restart };
    }

    /// The database of a generation that another one takes the place of. Damage to it must not keep
    /// anybody from going back; what builds on it has read it before.
    fn readableOf(c: *Client, g: state.Generation) Error!?Database {
        return c.loadDatabase(g) catch |e| if (e == error.OutOfMemory) e else null;
    }

    /// The state from now on. Whether or not this fails, what was made for it may be named by it.
    fn commit(c: *Client, s: State) Error!void {
        c.made = .empty;
        try c.saveState(s);
    }

    /// Nothing names what this operation has made. A generation goes before the packages in it. On a disk
    /// that the kernel does not call sound it stays, a leftover like any other.
    fn takeBack(c: *Client) void {
        const asks = c.asking() catch return;
        while (c.made.pop()) |path| c.removeSound(asks, path, limits.max_path_depth + 2) catch return;
    }

    /// Of a generation the state names by its number only, without its digest.
    pub fn databaseOf(c: *Client, number: u64) Error!Database {
        const text = try c.fs.readFile(c.arena, try c.print(base ++ "/gen/{d}/db.json", .{number}), limits.max_db) orelse return error.DatabaseDamaged;
        const db = c.parseDatabase(text) catch |e| return if (e == error.OutOfMemory) e else error.DatabaseDamaged;
        return if (db.number == number) db else error.DatabaseDamaged;
    }

    fn keptBy(c: *Client, plan: Plan) Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (plan.actions) |a| if (a.do == .beside) try out.append(c.arena, a.path);
        return out.items;
    }

    fn diff(c: *Client, old: Database, new: Database) Error![]const Change {
        var out: std.ArrayList(Change) = .empty;
        for (new.packages) |p| {
            const o = old.find(p.info.name);
            if (o) |q| if (std.mem.eql(u8, q.store, p.store)) continue;
            try out.append(c.arena, .{ .name = p.info.name, .from = if (o) |q| q.info.version else null, .to = p.info.version });
        }
        for (old.packages) |p| if (new.find(p.info.name) == null)
            try out.append(c.arena, .{ .name = p.info.name, .from = p.info.version, .to = null });
        return out.items;
    }

    // ---- metadata ----

    fn metaStore(c: *Client) tuf.MetaStore {
        return .{ .ctx = c, .load = metaLoad, .save = metaSave, .delete = metaDelete };
    }

    fn metaPair(c: *Client, role: []const u8) Allocator.Error!slots.Pair {
        return .{ .fs = c.fs, .path = try c.print(base ++ "/meta/{s}", .{role}), .max = limits.max_targets };
    }

    fn metaLoad(ctx: *anyopaque, arena: Allocator, role: []const u8) tuf.StoreError!?[]u8 {
        const c: *Client = @ptrCast(@alignCast(ctx));
        const d = (try c.metaPair(role)).read(arena) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.StoreFailed;
        const found = d orelse return null;
        return if (found.payload.len == 0) null else try arena.dupe(u8, found.payload);
    }

    fn metaSave(ctx: *anyopaque, role: []const u8, bytes: []const u8) tuf.StoreError!void {
        const c: *Client = @ptrCast(@alignCast(ctx));
        (try c.metaPair(role)).write(c.arena, bytes) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.NoSpaceLeft => error.NoSpaceLeft,
            else => error.StoreFailed,
        };
    }

    /// A deleted role is an empty one: no file is removed.
    fn metaDelete(ctx: *anyopaque, role: []const u8) tuf.StoreError!void {
        const c: *Client = @ptrCast(@alignCast(ctx));
        if (try metaLoad(ctx, c.arena, role) != null) try metaSave(ctx, role, "");
    }

    /// Bring the signed metadata up to date.
    pub fn refresh(c: *Client, fetcher: tuf.Fetcher) Error!tuf.Updater {
        try c.flushDeletions();
        const meta = c.metaStore();
        if (try meta.load(meta.ctx, c.arena, clock)) |text| {
            const last = std.fmt.parseInt(i64, text, 10) catch return error.StateDamaged;
            if (c.now < last) return error.ClockWentBack;
        }
        var u: tuf.Updater = .{ .arena = c.arena, .fetcher = fetcher, .store = meta, .now = c.now, .policy = c.config.policy };
        try u.refresh();
        try meta.save(meta.ctx, clock, try c.print("{d}", .{c.now}));
        return u;
    }

    /// What the root this machine trusts calls its repository.
    pub fn repository(c: *Client) Error!?[]const u8 {
        const meta = c.metaStore();
        const bytes = try meta.load(meta.ctx, c.arena, "root") orelse return error.NoTrustedRoot;
        return (try tuf.loadRoot(c.arena, bytes, c.config.policy)).repository;
    }

    /// The packages of the last refresh, for looking at only.
    pub fn stored(c: *Client) Error!tuf.Updater {
        var u: tuf.Updater = .{ .arena = c.arena, .fetcher = undefined, .store = c.metaStore(), .now = c.now, .policy = c.config.policy };
        try u.loadStored();
        return u;
    }

    /// Every package for this machine that the top-level targets role signs for. `id` is the
    /// target's place in the metadata.
    pub fn available(c: *Client, u: *const tuf.Updater) Error![]resolve.Candidate {
        c.refused = "";
        var out: std.ArrayList(resolve.Candidate) = .empty;
        for (u.targets.targets.values(), 0..) |t, i| {
            const custom = t.custom orelse continue;
            const info = try c.parseInfo(try json.object(custom.get("zpkg") orelse continue));
            if (!std.mem.eql(u8, info.arch, "any") and !std.mem.eql(u8, info.arch, c.config.arch)) continue;
            try out.append(c.arena, .{ .info = info, .version = version.parse(info.version) catch return error.InvalidManifest, .id = i });
        }
        return out.items;
    }

    // ---- what a person asks for ----

    /// The state and the packages an operation starts from, after finishing an interrupted one.
    fn begin(c: *Client) Error!struct { s: State, db: Database } {
        c.made = .empty;
        const s = try c.settle(try c.loadState());
        if (s.status == .trial) return error.UpdatePending;
        const db = try c.loadDatabase(s.target);
        // All that will be read later is read once before anything is written.
        for (db.packages) |p| _ = try c.loadManifest(p);
        return .{ .s = s, .db = db };
    }

    fn installedCandidates(c: *Client, db: Database) Error![]resolve.Candidate {
        const out = try c.arena.alloc(resolve.Candidate, db.packages.len);
        for (db.packages, out) |p, *o| o.* = .{ .info = p.info, .version = version.parse(p.info.version) catch return error.DatabaseDamaged, .id = null };
        return out;
    }

    pub fn install(c: *Client, u: *tuf.Updater, requests: []const Request) Error!Result {
        const at = try c.begin();
        errdefer c.takeBack();
        return c.solveAndSwitch(at.s, at.db, u, requests, false);
    }

    /// Everything installed, to the newest versions that go together.
    pub fn upgrade(c: *Client, u: *tuf.Updater) Error!Result {
        const at = try c.begin();
        errdefer c.takeBack();
        return c.solveAndSwitch(at.s, at.db, u, &.{}, true);
    }

    fn solveAndSwitch(c: *Client, s: State, db: Database, u: *tuf.Updater, requests: []const Request, up: bool) Error!Result {
        var wants: std.ArrayList(resolve.Want) = .empty;
        // The new ones first, so that they are what is reported when nothing fits.
        for (requests) |r| try wants.append(c.arena, .{ .name = r.name, .constraint = r.constraint });
        for (db.packages) |p| if (p.explicit) try wants.append(c.arena, .{ .name = p.info.name, .constraint = .any });
        const chosen = try resolve.resolve(c.arena, .{
            .wants = wants.items,
            .available = try c.available(u),
            .installed = try c.installedCandidates(db),
            .upgrade = up,
        }, &c.report);

        // `switchTo` would refuse it too, after the download.
        if (s.booted == 0 and c.config.has_loader)
            for (chosen) |pick| if (pick.id != null and pick.info.system) return error.LoaderNotSeen;

        const packages = try c.arena.alloc(Package, chosen.len);
        for (chosen, packages) |pick, *p| {
            const before = db.find(pick.info.name);
            p.* = if (pick.id) |id| try c.fetch(u, id, pick.info) else before.?;
            p.explicit = if (before) |b| b.explicit else false;
            for (requests) |r| if (std.mem.eql(u8, r.name, p.info.name)) {
                p.explicit = true;
            };
        }
        return c.switchTo(s, try c.generationOf(s, db, packages) orelse return .{});
    }

    /// A new generation with these packages, or null when it would be the same as `db`.
    fn generationOf(c: *Client, s: State, db: Database, packages: []Package) Error!?state.Generation {
        std.mem.sort(Package, packages, {}, struct {
            fn lt(_: void, a: Package, b: Package) bool {
                return std.mem.order(u8, a.info.name, b.info.name) == .lt;
            }
        }.lt);
        if (packages.len == db.packages.len) {
            for (packages, db.packages) |a, b| {
                if (!a.same(b)) break;
            } else return null;
        }
        return try c.writeGeneration(s, packages);
    }

    /// Download, check, and unpack into a new place in the store.
    fn fetch(c: *Client, u: *tuf.Updater, id: usize, info: manifest.Info) Error!Package {
        const path = u.targets.targets.keys()[id];
        const target = u.targets.targets.values()[id];
        if (target.length > limits.max_package) return error.TooLarge;
        const file = try c.print(base ++ "/dl/{d}.zpk", .{try c.nextNumber(base ++ "/dl")});
        // What was made just now can go again: a mirror could fill the disk with what is refused. After
        // a power cut it stays for `gc`.
        try c.made.append(c.arena, file);
        {
            const h = try c.fs.createNew(file, 0o600);
            defer c.fs.close(h);
            var buf: [16384]u8 = undefined;
            var w: vfs.FileWriter = .init(c.fs, h, &buf);
            // Whatever the fetcher makes of it, a disk that cannot be written is not the network's fault.
            u.download(path, target, &w.interface) catch |e| return w.err orelse e;
            w.interface.flush() catch |e| return w.err orelse e;
        }
        const store = try c.print("{d}-{s}-{s}", .{ try c.nextNumber(base ++ "/store"), info.name, info.version });
        const place = try c.print(base ++ "/store/{s}", .{store});
        try c.made.append(c.arena, place);
        const h = try c.fs.openRead(file);
        var buf: [4096]u8 = undefined;
        var r: vfs.FileReader = .init(c.fs, h, &buf);
        const got = package.unpack(c.arena, c.fs, &r.interface, place);
        c.fs.close(h);
        const unpacked = try got;
        if (!unpacked.manifest.info.eql(info)) return error.SignedInfoMismatch;
        try c.fs.syncDir(base ++ "/store");
        try c.fs.unlink(file);
        // Else a power cut could bring the name back when its blocks are another file's.
        try c.fs.syncDir(base ++ "/dl");
        return .{ .info = info, .explicit = false, .store = store, .manifest_sha256 = unpacked.manifest_sha256 };
    }

    /// Remove packages, and what only they needed.
    pub fn remove(c: *Client, names: []const []const u8) Error!Result {
        const at = try c.begin();
        errdefer c.takeBack();
        var wants: std.ArrayList(resolve.Want) = .empty;
        for (names) |n| if (at.db.find(n) == null) {
            c.report = .{ .name = n };
            return error.NotInstalled;
        };
        next: for (at.db.packages) |p| {
            for (names) |n| if (std.mem.eql(u8, n, p.info.name)) continue :next;
            if (p.explicit) try wants.append(c.arena, .{ .name = p.info.name, .constraint = .any });
        }
        const left = try resolve.resolve(c.arena, .{
            .wants = wants.items,
            .available = &.{},
            .installed = try c.installedCandidates(at.db),
        }, &c.report);
        for (left) |l| for (names) |n| if (std.mem.eql(u8, l.info.name, n)) {
            for (left) |q| for (q.info.depends) |d| if (std.mem.eql(u8, d.name, n)) {
                c.report = .{ .name = n, .needed_by = q.info.name };
            };
            return error.StillNeeded;
        };
        const packages = try c.arena.alloc(Package, left.len);
        for (left, packages) |l, *p| p.* = at.db.find(l.info.name).?;
        return c.switchTo(at.s, try c.generationOf(at.s, at.db, packages) orelse return .{});
    }

    /// Back to the generation before, or to `to`. Drops an update that is not confirmed.
    pub fn rollback(c: *Client, to: ?u64) Error!Result {
        var s = try c.loadState();
        c.made = .empty;
        errdefer c.takeBack();
        if (s.status == .trial and (to == null or to.? == s.good.number)) {
            const old = try c.readableOf(s.target);
            const good = try c.loadDatabase(s.good);
            var next = s;
            next.status = .confirmed;
            next.tries = 0;
            next.target = s.good;
            // Its system may already be running; then the way back is a restart too.
            const restart = s.booted == s.target.number;
            // A plan that is due stays so: it is undone at the next start, or the next time round.
            try c.statePair().settle(c.arena);
            try c.saveState(next);
            return .{
                .generation = s.good.number,
                .changes = try c.diff(old orelse .{ .number = s.target.number, .packages = &.{} }, good),
                .restart = restart,
                .unreadable = if (old == null) s.target.number else 0,
            };
        }
        if (s.status == .trial) return error.UpdatePending;
        // Where /etc cannot become that of a damaged generation, it becomes that of the one gone back to.
        s = c.settle(s) catch |e| if (e != error.OutOfMemory and try c.readableOf(s.target) == null) s else return e;
        if (to == null or to.? == s.good.number) {
            if (s.good.number == 0 or s.good.number == s.target.number) return error.NoSuchGeneration;
            return c.switchTo(s, s.good);
        }
        return c.switchTo(s, try c.generation(s, to.?));
    }

    /// A generation that is on the disk but not in the state: its database and packages must hold up.
    fn generation(c: *Client, s: State, number: u64) Error!state.Generation {
        const text = try c.fs.readFile(c.arena, try c.print(base ++ "/gen/{d}/db.json", .{number}), limits.max_db) orelse return error.NoSuchGeneration;
        const db = c.parseDatabase(text) catch return error.NoSuchGeneration;
        if (db.number != number) return error.NoSuchGeneration;
        // An interrupted operation can have left it incomplete. Make it anew from its packages.
        for (db.packages) |p| if ((try c.checkPackage(p)).len != 0) return error.DatabaseDamaged;
        return c.writeGeneration(s, db.packages);
    }

    pub fn list(c: *Client) Error!Database {
        const s = try c.loadState();
        return c.loadDatabase(s.live());
    }

    /// Everything that is not as it was installed, one line each. Configuration is a person's to
    /// change and is not looked at.
    pub fn verify(c: *Client) Error![]const []const u8 {
        var bad: std.ArrayList([]const u8) = .empty;
        const s = try c.loadState();
        const g = s.live();
        const db = try c.loadDatabase(g);
        var known: std.array_hash_map.String(void) = .empty;
        var whole = true;
        for (db.packages) |p| {
            try bad.appendSlice(c.arena, try c.checkPackage(p));
            const m = c.loadManifest(p) catch {
                whole = false;
                continue;
            };
            for (m.files) |f| {
                try known.put(c.arena, f.path, {});
                const at = try c.print(base ++ "/gen/{d}/tree/{s}", .{ g.number, f.path });
                const st = try c.fs.lstat(at);
                if (st == null or st.?.kind != @as(vfs.Kind, if (f.kind == .dir) .dir else .link)) {
                    try bad.append(c.arena, try c.print("missing {s}", .{at}));
                } else if (f.kind != .dir) {
                    if (!std.mem.eql(u8, try c.fs.readLink(c.arena, at), try c.linkInto(p.store, f.path))) try bad.append(c.arena, try c.print("changed {s}", .{at}));
                }
            }
        }
        // Of a package that cannot be read it is not known what belongs to it.
        if (whole) try c.findExtra(try c.print(base ++ "/gen/{d}/tree", .{g.number}), "", known, &bad, 0);
        return bad.items;
    }

    pub fn checkPackage(c: *Client, p: Package) Error![]const []const u8 {
        var bad: std.ArrayList([]const u8) = .empty;
        const dir = try c.print(base ++ "/store/{s}", .{p.store});
        const m = c.loadManifest(p) catch |e| {
            if (e == error.OutOfMemory) return e;
            try bad.append(c.arena, try c.print("damaged {s}/" ++ manifest.member, .{dir}));
            return bad.items;
        };
        for (m.files) |f| {
            const at = try c.print("{s}/{s}", .{ dir, f.path });
            const st = try c.fs.lstat(at) orelse {
                try bad.append(c.arena, try c.print("missing {s}", .{at}));
                continue;
            };
            const ok = switch (f.kind) {
                .dir => st.kind == .dir,
                .link => st.kind == .link and std.mem.eql(u8, try c.fs.readLink(c.arena, at), f.target),
                .file => st.kind == .file and st.mode & 0o777 == f.mode and st.size == f.size and
                    std.mem.eql(u8, &(try package.hashFile(c.fs, at)).sha256, &f.sha256.?),
            };
            if (!ok) try bad.append(c.arena, try c.print("changed {s}", .{at}));
        }
        var known: std.array_hash_map.String(void) = .empty;
        for (m.files) |f| try known.put(c.arena, f.path, {});
        try known.put(c.arena, manifest.reserved, {});
        try known.put(c.arena, manifest.member, {});
        try c.findExtra(dir, "", known, &bad, 0);
        return bad.items;
    }

    fn findExtra(c: *Client, dir: []const u8, below: []const u8, known: std.array_hash_map.String(void), bad: *std.ArrayList([]const u8), depth: usize) Error!void {
        if (depth > limits.max_path_depth) return;
        const here = if (below.len == 0) dir else try c.print("{s}/{s}", .{ dir, below });
        for (try c.fs.list(c.arena, here)) |e| {
            const path = if (below.len == 0) e.name else try c.print("{s}/{s}", .{ below, e.name });
            if (!known.contains(path)) {
                try bad.append(c.arena, try c.print("extra {s}/{s}", .{ dir, path }));
            } else if (e.kind == .dir) try c.findExtra(dir, path, known, bad, depth + 1);
        }
    }

    // ---- booting ----

    /// At boot, and after a power cut: the link and the configuration of the generation that runs.
    pub fn activate(c: *Client) Error!state.Generation {
        const s = try c.loadState();
        const g = s.live();
        _ = try c.loadDatabase(g);
        // Zigix mounts a damaged disk read-only. The programs are of use then too, and the state
        // still says which configuration is due. Nor is any other trouble with /etc a reason to
        // leave the machine without its programs.
        const configured = if (c.configure(s)) |_| {} else |e| e;
        try c.link(g.number);
        configured catch |e| if (e != error.ReadOnly) return e;
        return g;
    }

    /// How many versions of people's files are kept in `saved_dir`, which zpkg never deletes.
    pub fn savedCount(c: *Client) Error!usize {
        return if (try c.fs.lstat(saved_dir) == null) 0 else c.countFiles(saved_dir, limits.max_path_depth + 2);
    }

    fn countFiles(c: *Client, dir: []const u8, depth: usize) Error!usize {
        var n: usize = 0;
        for (try c.fs.list(c.arena, dir)) |e|
            n += if (e.kind == .dir and depth != 0) try c.countFiles(try c.print("{s}/{s}", .{ dir, e.name }), depth - 1) else 1;
        return n;
    }

    /// The system that is running works: keep it.
    pub fn confirm(c: *Client) Error!u64 {
        var s = try c.loadState();
        if (s.status != .trial) return error.NoUpdatePending;
        if (s.booted != s.target.number) return error.NotBootedYet;
        s.status = .confirmed;
        s.tries = 0;
        try c.saveState(s);
        // Only once a power cut cannot undo the confirmation: until then the kernel has to restart
        // the machine when it fails.
        if (c.kernel_trial) |t| t.end(t.ctx) catch |e| {
            c.kernel_trial_error = e;
        };
        return s.target.number;
    }

    // ---- the leftovers of interrupted operations ----

    /// Before an operation that needs room: delete what interrupted ones left, one at a time and each
    /// flushed. Much less than `collect` deletes, and only while `sound` says yes: where a block belongs to
    /// two files, deleting one of them breaks the other. Whatever is not as expected stays, and
    /// `left_alone` says why; the operation can go on all the same.
    pub fn freeLeftovers(c: *Client) Error!usize {
        c.left_alone = "";
        const sound = c.sound orelse return 0;
        if (!sound.maps(sound.ctx, base ++ "/dl")) return 0;
        const at = try c.loadState();
        // On a full disk the configuration may have to wait for what is deleted here.
        const s = c.settle(at) catch |e| if (e == error.NoSpaceLeft) try c.loadState() else return e;
        if (s.status == .trial) return 0;
        const found = c.findLeftovers(s) catch |e| {
            if (e == error.OutOfMemory) return e;
            if (c.left_alone.len == 0) c.left_alone = try c.print("{t}", .{e});
            return 0;
        };
        for (found, 0..) |path, n| {
            c.removeSound(sound, path, limits.max_path_depth + 2) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                c.left_alone = try c.print("{s}: {t}", .{ path, e });
                return n;
            };
        }
        return found.len;
    }

    /// Paths, in the order in which they may go.
    fn findLeftovers(c: *Client, s: State) Error![]const []const u8 {
        for ([_][]const u8{ "", "/dl", "/gen", "/store" }) |d| {
            const st = try c.fs.lstat(try c.print(base ++ "{s}", .{d}));
            if (st == null or st.?.kind != .dir) return c.leaveAlone(try c.print(base ++ "{s} is no directory", .{d}));
        }
        var out: std.ArrayList([]const u8) = .empty;
        for (try c.fs.list(c.arena, base ++ "/dl")) |e| {
            const number = std.mem.cutSuffix(u8, e.name, ".zpk") orelse continue;
            if (e.kind == .file and ownNumber(number) != null) try out.append(c.arena, try c.print(base ++ "/dl/{s}", .{e.name}));
        }

        // What the state names has to be there, as it was committed.
        for ([_]state.Generation{ s.target, s.good }) |g| if (g.number != 0) {
            _ = c.loadDatabase(g) catch |e| return c.notUnderstood(e, g.number);
        };
        for ([_]u64{ s.booted, s.config }) |n| if (n != 0) {
            _ = c.databaseOf(n) catch |e| return c.notUnderstood(e, n);
        };
        // Then whatever else is there. Commits come in the order of the numbers, so one above the highest that
        // was committed never was. Where that is not known, only one that cannot be read and is the newest of
        // all counts: an older one may have been committed, and the disk damaged it.
        var above = @max(s.target.number, s.good.number, s.booted, s.config, s.failed, s.highest);
        const linked = try c.linkedNumber();
        var broken: std.ArrayList(u64) = .empty;
        var used: std.array_hash_map.String(void) = .empty;
        for (try c.fs.list(c.arena, base ++ "/gen")) |e| {
            const n = ownNumber(e.name) orelse return c.leaveAlone(try c.print(base ++ "/gen/{s} is not zpkg's", .{e.name}));
            if (e.kind != .dir) return c.leaveAlone(try c.print(base ++ "/gen/{s} is no directory", .{e.name}));
            // What is left when the last step of a deletion did not happen; and `rmdir` takes nothing else.
            if ((try c.fs.list(c.arena, try c.print(base ++ "/gen/{d}", .{n}))).len == 0) {
                try out.append(c.arena, try c.print(base ++ "/gen/{d}", .{n}));
                continue;
            }
            if (try c.unfinished(n)) {
                try broken.append(c.arena, n);
                continue;
            }
            const db = c.databaseOf(n) catch |err| return c.notUnderstood(err, n);
            if (s.neverCommitted(n) and n != linked) {
                try out.append(c.arena, try c.print(base ++ "/gen/{d}", .{n}));
                continue;
            }
            for (db.packages) |p| {
                // Its packages are flushed before it is written: something else has gone wrong here.
                const there = try c.fs.lstat(try c.print(base ++ "/store/{s}", .{p.store}));
                if (there == null or there.?.kind != .dir) return c.notUnderstood(error.DatabaseDamaged, n);
                try used.put(c.arena, p.store, {});
            }
            above = @max(above, n);
        }
        for (broken.items) |n| {
            if (n <= above) return c.leaveAlone(try c.print("generation {d} cannot be read", .{n}));
            try out.append(c.arena, try c.print(base ++ "/gen/{d}", .{n}));
        }

        for (try c.fs.list(c.arena, base ++ "/store")) |e| {
            if (used.contains(e.name) or e.kind != .dir) continue;
            const dash = std.mem.indexOfScalar(u8, e.name, '-') orelse continue;
            if (ownNumber(e.name[0..dash]) != null and plainName(e.name)) try out.append(c.arena, try c.print(base ++ "/store/{s}", .{e.name}));
        }
        return out.items;
    }

    /// The generation that programs are found in now, or 0.
    fn linkedNumber(c: *Client) Error!u64 {
        const to = c.fs.readLink(c.arena, current_link) catch |e| return if (e == error.OutOfMemory) e else 0;
        const rest = std.mem.cutPrefix(u8, to, "/" ++ base ++ "/gen/") orelse return 0;
        return ownNumber(std.mem.sliceTo(rest, '/')) orelse 0;
    }

    fn notUnderstood(c: *Client, e: Error, number: u64) Error {
        if (e != error.OutOfMemory) c.left_alone = try c.print("generation {d} is not as this zpkg would have written it", .{number});
        return e;
    }

    fn leaveAlone(c: *Client, why: []const u8) Error {
        c.left_alone = why;
        return error.DatabaseDamaged;
    }

    /// Whether a generation has no database, or half of one. JSON that says something else than expected
    /// is not that: a newer zpkg may have written it.
    fn unfinished(c: *Client, number: u64) Error!bool {
        const path = try c.print(base ++ "/gen/{d}/db.json", .{number});
        const st = try c.fs.lstat(path) orelse return true;
        if (st.kind != .file or st.size > limits.max_db) return false;
        const text = try c.fs.readFile(c.arena, path, limits.max_db) orelse return false;
        return !try std.json.validate(c.arena, text);
    }

    /// A number as zpkg writes it.
    fn ownNumber(text: []const u8) ?u64 {
        if (text.len == 0 or text[0] == '0') return null;
        for (text) |ch| if (!std.ascii.isDigit(ch)) return null;
        return std.fmt.parseInt(u64, text, 10) catch null;
    }

    fn plainName(name: []const u8) bool {
        return name.len != 0 and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..") and std.mem.indexOfAny(u8, name, "/\x00") == null;
    }

    pub const Word = enum { sound, not_sound, none };

    /// What the kernel says of the disk, before anything goes.
    pub fn word(c: *Client) Word {
        const sound = c.sound orelse return .none;
        if (sound.maps(sound.ctx, base ++ "/dl")) return .sound;
        return if (sound.silent(sound.ctx, base ++ "/dl")) .none else .not_sound;
    }

    /// Whom to ask before each deletion that is not made by itself: nobody where no kernel ever says anything.
    fn asking(c: *Client) error{NotSound}!?Sound {
        return switch (c.word()) {
            .sound => c.sound,
            .none => null,
            .not_sound => error.NotSound,
        };
    }

    /// `path` and what is below it. No link is followed, and `sound` is asked before each name goes:
    /// the kernel may have met damage since the last one.
    fn removeSound(c: *Client, sound: ?Sound, path: []const u8, depth: usize) Error!void {
        const st = try c.fs.lstat(path) orelse return;
        const folder = vfs.parentOf(path);
        if (st.kind == .dir) {
            if (depth == 0) return error.IoFailed;
            // The database of a generation goes last, when the rest is gone for good: until then it can still be
            // gone back to, and after that its folder is empty.
            const db = try c.print("{s}/db.json", .{path});
            const last = std.mem.eql(u8, vfs.parentOf(path), base ++ "/gen") and try c.fs.lstat(db) != null;
            for (try c.fs.list(c.arena, path)) |e| {
                if (!plainName(e.name)) return error.IoFailed;
                if (last and std.mem.eql(u8, e.name, "db.json")) continue;
                try c.removeSound(sound, try c.print("{s}/{s}", .{ path, e.name }), depth - 1);
            }
            if (last) {
                try c.fs.syncDir(path);
                try c.removeSound(sound, db, depth - 1);
                try c.fs.syncDir(path);
            }
        }
        if (sound) |k| if (!k.maps(k.ctx, folder)) return error.NotSound;
        c.unflushed = true;
        if (st.kind == .dir) try c.fs.rmdir(path) else try c.fs.unlink(path);
        // The leftover itself, once nothing is in it.
        if (std.mem.count(u8, path, "/") == 2) try c.fs.syncDir(folder);
    }

    /// The packages that links in and below `dir` lead to; how many links there are.
    fn keepLinked(c: *Client, dir: []const u8, keep: *std.array_hash_map.String(void), depth: usize) Error!usize {
        if (depth == 0) return error.DatabaseDamaged;
        var n: usize = 0;
        for (try c.fs.list(c.arena, dir)) |e| {
            const path = try c.print("{s}/{s}", .{ dir, e.name });
            if (e.kind == .dir) {
                n += try c.keepLinked(path, keep, depth - 1);
            } else if (e.kind == .link) if (storeIn(try c.fs.readLink(c.arena, path))) |store| {
                try keep.put(c.arena, store, {});
                n += 1;
            };
        }
        return n;
    }

    /// The name behind "store/" in a path as zpkg writes it.
    fn storeIn(path: []const u8) ?[]const u8 {
        const rest = std.mem.cutPrefix(u8, path, base ++ "/store/") orelse rest: {
            var up = path;
            while (std.mem.cutPrefix(u8, up, "../")) |r| up = r;
            break :rest std.mem.cutPrefix(u8, up, "store/") orelse return null;
        };
        const store = std.mem.sliceTo(rest, '/');
        return if (store.len == 0) null else store;
    }

    /// Delete what no kept generation uses, the remains of interrupted operations included. Where the kernel
    /// can say whether the disk is sound, it has to, before each name.
    pub fn collect(c: *Client) Error!usize {
        const asks = if (c.even_if_damaged) null else try c.asking();
        try c.statePair().settle(c.arena);
        // On a full disk the configuration waits until something is deleted: nothing else would make room for it.
        const s = c.settle(try c.loadState()) catch |e| if (e == error.NoSpaceLeft) try c.loadState() else return e;
        // If it is undone, its files are still what a person's changes are told from.
        const plan_to = if (s.plan == 0) 0 else (try c.loadPlan(s)).to;
        var keep: std.array_hash_map.String(void) = .empty;
        var gens: std.ArrayList(u64) = .empty;
        // If this one cannot be read, there is another way first: `rollback`.
        try gens.append(c.arena, s.target.number);
        for ((try c.loadDatabase(s.target)).packages) |p| try keep.put(c.arena, p.store, {});
        c.unreadable = .empty;
        var judged = true;
        for ([_]u64{ s.good.number, s.booted, s.config, plan_to }) |n| {
            if (n == 0 or std.mem.indexOfScalar(u64, gens.items, n) != null) continue;
            try gens.append(c.arena, n);
            const readable = if (n == s.good.number) c.loadDatabase(s.good) else c.databaseOf(n);
            if (readable) |db| {
                for (db.packages) |p| try keep.put(c.arena, p.store, {});
            } else |e| {
                if (e == error.OutOfMemory) return e;
                try c.unreadable.append(c.arena, n);
                // The loader may still have to start its kernel, and programs may be running from its links.
                if (n == s.good.number) if (storeIn(s.good.kernel.path)) |store| try keep.put(c.arena, try c.arena.dupe(u8, store), {});
                const links = c.keepLinked(try c.print(base ++ "/gen/{d}/tree", .{n}), &keep, limits.max_path_depth + 2) catch |x| if (x == error.OutOfMemory) return x else 0;
                if (links == 0) judged = false;
            }
        }
        var n: usize = 0;
        for (try c.fs.list(c.arena, base ++ "/gen")) |e| {
            const number = std.fmt.parseInt(u64, e.name, 10) catch 0;
            if (std.mem.indexOfScalar(u64, gens.items, number) != null) continue;
            try c.removeSound(asks, try c.print(base ++ "/gen/{s}", .{e.name}), limits.max_path_depth + 2);
            n += 1;
        }
        // Where nothing says what such a generation needs, every package stays.
        if (judged) for (try c.fs.list(c.arena, base ++ "/store")) |e| {
            if (keep.contains(e.name)) continue;
            try c.removeSound(asks, try c.print(base ++ "/store/{s}", .{e.name}), limits.max_path_depth + 2);
            n += 1;
        };
        const plan = try c.print("{d}.json", .{s.plan});
        for ([_][]const u8{ "plan", "dl" }) |d| for (try c.fs.list(c.arena, try c.print(base ++ "/{s}", .{d}))) |e| {
            if (s.plan != 0 and std.mem.eql(u8, d, "plan") and std.mem.eql(u8, e.name, plan)) continue;
            try c.removeSound(asks, try c.print(base ++ "/{s}/{s}", .{ d, e.name }), limits.max_path_depth + 2);
            n += 1;
        };
        try c.flushDeletions();
        if (try c.configDue(s) == .yes) {
            for ([_]*std.ArrayList([]const u8){ &c.skipped, &c.unsaved }) |l| l.* = .empty;
            c.saved = .empty;
            _ = c.settle(s) catch |e| if (e == error.NoSpaceLeft) {
                c.configuration_due = true;
            } else return e;
        }
        return n;
    }
};
