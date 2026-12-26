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
};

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
    /// The path when `FileConflict`.
    conflict: []const u8 = "",
    /// Configuration files that found no place in /etc.
    skipped: std.ArrayList([]const u8) = .empty,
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
        const db = try c.writeGeneration(&.{});
        const s: State = .{ .target = db };
        // The first makes it set up. Twice, so that both files exist from now on.
        try c.saveState(s);
        try c.saveState(s);
    }

    pub fn loadState(c: *Client) Error!State {
        const second = try c.fs.lstat(state.path ++ ".1") != null;
        if (!second and try c.fs.lstat(state.path ++ ".0") == null) return error.NotSetUp;
        // The first file alone and unreadable: setting up was cut off while writing it.
        const d = try c.statePair().read(c.arena) orelse return if (second) error.StateDamaged else error.NotSetUp;
        return State.decode(d.payload) orelse error.StateDamaged;
    }

    fn saveState(c: *Client, s: State) Error!void {
        try c.statePair().write(c.arena, &s.encode());
    }

    // ---- the database ----

    pub fn loadDatabase(c: *Client, g: state.Generation) Error!Database {
        const text = try c.fs.readFile(c.arena, try c.print(base ++ "/gen/{d}/db.json", .{g.number}), limits.max_db) orelse return error.DatabaseDamaged;
        if (!std.mem.eql(u8, &json.hexDigest(text), &std.fmt.bytesToHex(g.db_sha256, .lower))) return error.DatabaseDamaged;
        return c.parseDatabase(text) catch |e| if (e == error.OutOfMemory) e else error.DatabaseDamaged;
    }

    fn parseDatabase(c: *Client, text: []const u8) Error!Database {
        const o = try json.object(try json.parse(c.arena, text));
        if (try json.getInt(o, "format", 1) != 1) return error.DatabaseDamaged;
        const items = try json.getArray(o, "packages");
        const out = try c.arena.alloc(Package, items.len);
        for (items, out) |v, *p| {
            const po = try json.object(v);
            const store = try json.getString(po, "store");
            if (!tar.safePath(store) or std.mem.indexOfScalar(u8, store, '/') != null) return error.DatabaseDamaged;
            p.* = .{
                .info = try manifest.Info.parse(c.arena, po),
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
    fn writeGeneration(c: *Client, packages: []const Package) Error!state.Generation {
        const number = try c.nextNumber(base ++ "/gen");
        const dir = try c.print(base ++ "/gen/{d}", .{number});
        const tree = try c.print("{s}/tree", .{dir});
        try c.fs.mkdirNew(dir);
        errdefer c.fs.removeTree(c.arena, dir, limits.max_path_depth + 2) catch {};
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
        const old = try c.configOf(from);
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

    /// Write the plan down, flushed, and enter it in `s`.
    fn recordPlan(c: *Client, s: *State, plan: Plan) Error!void {
        const number = try c.nextNumber(base ++ "/plan");
        const text = try json.stringify(c.arena, plan);
        if (text.len > limits.max_plan) return error.TooLarge;
        try c.fs.writeNew(try c.print(base ++ "/plan/{d}.json", .{number}), 0o644, text);
        try c.fs.syncDir(base ++ "/plan");
        s.plan = number;
        s.plan_sha256 = try json.unhex(32, &json.hexDigest(text));
    }

    /// Carry out the plan the state names, from the start, whether or not some of it was done. What /etc
    /// has no place for is left out and listed in `skipped`: the generation runs already, and every
    /// later operation begins here.
    fn finishPlan(c: *Client, s: State) Error!State {
        // Whatever comes next builds on this state, /etc and gc included.
        try c.statePair().settle(c.arena);
        if (s.plan == 0) return s;
        const plan = try c.loadPlan(s);
        for (plan.actions) |a| {
            const path = if (a.do == .beside) try c.print("{s}" ++ beside, .{a.path}) else a.path;
            const did = if (a.do == .delete) c.dropConfig(path) else c.putConfig(a, path);
            did catch |e| switch (e) {
                error.FileNotFound, error.PathAlreadyExists, error.NotDir, error.IsDir, error.NotPermitted => try c.skipped.append(c.arena, path),
                else => return e,
            };
        }
        var done = s;
        done.plan = 0;
        done.plan_sha256 = @splat(0);
        done.config = plan.to;
        try c.saveState(done);
        return done;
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

    fn putConfig(c: *Client, a: Action, path: []const u8) Error!void {
        const bytes = try c.fs.readFile(c.arena, try c.print(base ++ "/store/{s}", .{a.from}), limits.max_config) orelse return error.DatabaseDamaged;
        try c.fs.mkdirAll(vfs.parentOf(path));
        const h = c.fs.openWrite(path) catch |e| switch (e) {
            error.FileNotFound => try c.fs.createNew(path, a.mode),
            else => return e,
        };
        defer c.fs.close(h);
        try c.fs.write(h, 0, bytes);
        try c.fs.setLen(h, bytes.len);
        try c.fs.sync(h);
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
        const old = try c.loadDatabase(s.target);
        const new = try c.loadDatabase(g);
        var next = s;
        next.good = s.target;
        next.target = g;
        next.failed = 0;
        const running: Database = if (s.booted == 0 or s.booted == old.number) old else c.databaseOf(s.booted) catch old;
        // Only a boot loader that reads the state writes `booted`. Without one there are no trials
        // and `system` packages are like others.
        const other_system = !c.sameSystem(running, new);
        if (other_system and s.booted == 0 and c.config.has_loader) return error.LoaderNotSeen;
        const restart = other_system and s.booted != 0;
        var kept: []const []const u8 = &.{};
        if (restart) {
            next.status = .trial;
            next.tries = state.max_tries;
            try c.saveState(next);
        } else {
            const plan = try c.makePlan(s.config, g.number);
            kept = try c.keptBy(plan);
            try c.recordPlan(&next, plan);
            try c.saveState(next); // the commit
            try c.link(g.number);
            _ = try c.finishPlan(next);
        }
        return .{ .generation = g.number, .changes = try c.diff(old, new), .kept = kept, .skipped = c.skipped.items, .restart = restart };
    }

    /// Of a generation the state names by its number only, without its digest.
    pub fn databaseOf(c: *Client, number: u64) Error!Database {
        const text = try c.fs.readFile(c.arena, try c.print(base ++ "/gen/{d}/db.json", .{number}), limits.max_db) orelse return error.DatabaseDamaged;
        const db = try c.parseDatabase(text);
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

    /// The packages of the last refresh, for looking at only.
    pub fn stored(c: *Client) Error!tuf.Updater {
        var u: tuf.Updater = .{ .arena = c.arena, .fetcher = undefined, .store = c.metaStore(), .now = c.now, .policy = c.config.policy };
        try u.loadStored();
        return u;
    }

    /// Every package for this machine that the top-level targets role signs for. `id` is the
    /// target's place in the metadata.
    pub fn available(c: *Client, u: *const tuf.Updater) Error![]resolve.Candidate {
        var out: std.ArrayList(resolve.Candidate) = .empty;
        for (u.targets.targets.values(), 0..) |t, i| {
            const custom = t.custom orelse continue;
            const info = try manifest.Info.parse(c.arena, try json.object(custom.get("zpkg") orelse continue));
            if (!std.mem.eql(u8, info.arch, "any") and !std.mem.eql(u8, info.arch, c.config.arch)) continue;
            try out.append(c.arena, .{ .info = info, .version = version.parse(info.version) catch return error.InvalidManifest, .id = i });
        }
        return out.items;
    }

    // ---- what a person asks for ----

    /// The state and the packages an operation starts from, after finishing an interrupted one.
    fn begin(c: *Client) Error!struct { s: State, db: Database } {
        const s = try c.finishPlan(try c.loadState());
        if (s.status == .trial) return error.UpdatePending;
        return .{ .s = s, .db = try c.loadDatabase(s.target) };
    }

    fn installedCandidates(c: *Client, db: Database) Error![]resolve.Candidate {
        const out = try c.arena.alloc(resolve.Candidate, db.packages.len);
        for (db.packages, out) |p, *o| o.* = .{ .info = p.info, .version = version.parse(p.info.version) catch return error.DatabaseDamaged, .id = null };
        return out;
    }

    pub fn install(c: *Client, u: *tuf.Updater, requests: []const Request) Error!Result {
        const at = try c.begin();
        return c.solveAndSwitch(at.s, at.db, u, requests, false);
    }

    /// Everything installed, to the newest versions that go together.
    pub fn upgrade(c: *Client, u: *tuf.Updater) Error!Result {
        const at = try c.begin();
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
        var fetched: std.ArrayList([]const u8) = .empty;
        // Until the generation is written nothing refers to them; after that they stay whatever happens.
        errdefer for (fetched.items) |store| c.fs.removeTree(c.arena, store, limits.max_path_depth + 2) catch {};
        for (chosen, packages) |pick, *p| {
            const before = db.find(pick.info.name);
            p.* = if (pick.id) |id| try c.fetch(u, id, pick.info) else before.?;
            if (pick.id != null) try fetched.append(c.arena, try c.print(base ++ "/store/{s}", .{p.store}));
            p.explicit = if (before) |b| b.explicit else false;
            for (requests) |r| if (std.mem.eql(u8, r.name, p.info.name)) {
                p.explicit = true;
            };
        }
        const g = try c.generationOf(db, packages) orelse return .{};
        fetched = .empty;
        return c.switchTo(s, g);
    }

    /// A new generation with these packages, or null when it would be the same as `db`.
    fn generationOf(c: *Client, db: Database, packages: []Package) Error!?state.Generation {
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
        return try c.writeGeneration(packages);
    }

    /// Download, check, and unpack into a new place in the store.
    fn fetch(c: *Client, u: *tuf.Updater, id: usize, info: manifest.Info) Error!Package {
        const path = u.targets.targets.keys()[id];
        const target = u.targets.targets.values()[id];
        if (target.length > limits.max_package) return error.TooLarge;
        const file = try c.print(base ++ "/dl/{d}.zpk", .{try c.nextNumber(base ++ "/dl")});
        // What was made just now can go again: a mirror could fill the disk with what is refused. After
        // a power cut it stays for `gc`.
        errdefer c.fs.unlink(file) catch {};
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
        errdefer c.fs.removeTree(c.arena, place, limits.max_path_depth + 2) catch {};
        const h = try c.fs.openRead(file);
        var buf: [4096]u8 = undefined;
        var r: vfs.FileReader = .init(c.fs, h, &buf);
        const got = package.unpack(c.arena, c.fs, &r.interface, place);
        c.fs.close(h);
        const unpacked = try got;
        if (!unpacked.manifest.info.eql(info)) return error.SignedInfoMismatch;
        try c.fs.syncDir(base ++ "/store");
        try c.fs.unlink(file);
        return .{ .info = info, .explicit = false, .store = store, .manifest_sha256 = unpacked.manifest_sha256 };
    }

    /// Remove packages, and what only they needed.
    pub fn remove(c: *Client, names: []const []const u8) Error!Result {
        const at = try c.begin();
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
        return c.switchTo(at.s, try c.generationOf(at.db, packages) orelse return .{});
    }

    /// Back to the generation before, or to `to`. Drops an update that is not confirmed.
    pub fn rollback(c: *Client, to: ?u64) Error!Result {
        const s = try c.finishPlan(try c.loadState());
        if (s.status == .trial and (to == null or to.? == s.good.number)) {
            const old = try c.loadDatabase(s.target);
            const good = try c.loadDatabase(s.good);
            var next = s;
            next.status = .confirmed;
            next.tries = 0;
            next.target = s.good;
            // Its system may already be running; then the way back is a restart too.
            const restart = s.booted == s.target.number;
            try c.saveState(next);
            return .{ .generation = s.good.number, .changes = try c.diff(old, good), .restart = restart };
        }
        if (s.status == .trial) return error.UpdatePending;
        if (to == null or to.? == s.good.number) {
            if (s.good.number == 0 or s.good.number == s.target.number) return error.NoSuchGeneration;
            return c.switchTo(s, s.good);
        }
        return c.switchTo(s, try c.generation(to.?));
    }

    /// A generation that is on the disk but not in the state: its database and packages must hold up.
    fn generation(c: *Client, number: u64) Error!state.Generation {
        const text = try c.fs.readFile(c.arena, try c.print(base ++ "/gen/{d}/db.json", .{number}), limits.max_db) orelse return error.NoSuchGeneration;
        const db = c.parseDatabase(text) catch return error.NoSuchGeneration;
        if (db.number != number) return error.NoSuchGeneration;
        // An interrupted operation can have left it incomplete. Make it anew from its packages.
        for (db.packages) |p| if ((try c.checkPackage(p)).len != 0) return error.DatabaseDamaged;
        return c.writeGeneration(db.packages);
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
        const configured = c.configure(s, g.number);
        try c.link(g.number);
        configured catch |e| if (e != error.ReadOnly) return e;
        return g;
    }

    fn configure(c: *Client, from: State, number: u64) Error!void {
        var s = try c.finishPlan(from);
        if (s.config == number) return;
        try c.recordPlan(&s, try c.makePlan(s.config, number));
        try c.saveState(s);
        _ = try c.finishPlan(s);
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
        const s = try c.finishPlan(try c.loadState());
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
        // Then whatever else is there. One that cannot be read was never committed if it is the newest of
        // all: commits come in the order of the numbers. An older one may have been, and the disk damaged it.
        var above = @max(s.target.number, s.good.number, s.booted, s.config, s.failed);
        var broken: std.ArrayList(u64) = .empty;
        var used: std.array_hash_map.String(void) = .empty;
        for (try c.fs.list(c.arena, base ++ "/gen")) |e| {
            const n = ownNumber(e.name) orelse return c.leaveAlone(try c.print(base ++ "/gen/{s} is not zpkg's", .{e.name}));
            if (e.kind != .dir) return c.leaveAlone(try c.print(base ++ "/gen/{s} is no directory", .{e.name}));
            if (try c.unfinished(n)) {
                try broken.append(c.arena, n);
                continue;
            }
            const db = c.databaseOf(n) catch |err| return c.notUnderstood(err, n);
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

    /// `path` and what is below it. No link is followed, and `sound` is asked before each name goes:
    /// the kernel may have met damage since the last one.
    fn removeSound(c: *Client, sound: ?Sound, path: []const u8, depth: usize) Error!void {
        const st = try c.fs.lstat(path) orelse return;
        const folder = vfs.parentOf(path);
        if (st.kind == .dir) {
            if (depth == 0) return error.IoFailed;
            for (try c.fs.list(c.arena, path)) |e| {
                if (!plainName(e.name)) return error.IoFailed;
                try c.removeSound(sound, try c.print("{s}/{s}", .{ path, e.name }), depth - 1);
            }
        }
        if (sound) |k| if (!k.maps(k.ctx, folder)) return error.NotSound;
        if (st.kind == .dir) try c.fs.rmdir(path) else try c.fs.unlink(path);
        // The leftover itself, once nothing is in it.
        if (std.mem.count(u8, path, "/") == 2) try c.fs.syncDir(folder);
    }

    /// Delete what no kept generation uses, the remains of interrupted operations included. Where the kernel
    /// can say whether the disk is sound, it has to, before each name.
    pub fn collect(c: *Client) Error!usize {
        const asks: ?Sound = if (c.even_if_damaged) null else switch (c.word()) {
            .sound => c.sound,
            .none => null,
            .not_sound => return error.NotSound,
        };
        const found = try c.loadState();
        const s = c.finishPlan(found) catch |e| full: {
            if (e != error.NoSpaceLeft) return e;
            // The plan waits until something is deleted: nothing else would make room for it. But a flush
            // too can fail for want of room, and nothing goes before the state is safe.
            try c.statePair().settle(c.arena);
            break :full found;
        };
        // An update may have been given up since; its plan still takes files from its packages.
        const plan_to = if (s.plan == 0) 0 else (try c.loadPlan(s)).to;
        var keep: std.array_hash_map.String(void) = .empty;
        var gens: std.ArrayList(u64) = .empty;
        // If one of these cannot be read, it is not known what may go.
        for ([_]state.Generation{ s.target, s.good }) |g| {
            if (g.number == 0) continue;
            try gens.append(c.arena, g.number);
            for ((try c.loadDatabase(g)).packages) |p| try keep.put(c.arena, p.store, {});
        }
        for ([_]u64{ s.booted, s.config, plan_to }) |n| {
            if (n == 0) continue;
            try gens.append(c.arena, n);
            for ((try c.databaseOf(n)).packages) |p| try keep.put(c.arena, p.store, {});
        }
        var n: usize = 0;
        for (try c.fs.list(c.arena, base ++ "/gen")) |e| {
            const number = std.fmt.parseInt(u64, e.name, 10) catch 0;
            if (std.mem.indexOfScalar(u64, gens.items, number) != null) continue;
            try c.removeSound(asks, try c.print(base ++ "/gen/{s}", .{e.name}), limits.max_path_depth + 2);
            n += 1;
        }
        for (try c.fs.list(c.arena, base ++ "/store")) |e| {
            if (keep.contains(e.name)) continue;
            try c.removeSound(asks, try c.print(base ++ "/store/{s}", .{e.name}), limits.max_path_depth + 2);
            n += 1;
        }
        const plan = try c.print("{d}.json", .{s.plan});
        for ([_][]const u8{ "plan", "dl" }) |d| for (try c.fs.list(c.arena, try c.print(base ++ "/{s}", .{d}))) |e| {
            if (s.plan != 0 and std.mem.eql(u8, d, "plan") and std.mem.eql(u8, e.name, plan)) continue;
            try c.removeSound(asks, try c.print(base ++ "/{s}/{s}", .{ d, e.name }), limits.max_path_depth + 2);
            n += 1;
        };
        if (s.plan != 0) {
            c.skipped = .empty;
            _ = c.finishPlan(s) catch |e| if (e == error.NoSpaceLeft) {
                c.configuration_due = true;
            } else return e;
        }
        return n;
    }
};
