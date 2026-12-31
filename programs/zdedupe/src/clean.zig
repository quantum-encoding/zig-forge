//! `zdedupe clean`: build leftovers under a set of roots, whose they are, and
//! which of them can go to the Trash
//!
//! Three questions, for the roots an agent or a person names (a scratch area,
//! a worktrees folder, a projects folder):
//!
//!   * **What is build output?** The core's own rule (buildrule.zig), the one
//!     Disk Space suggests from and protect.zig's temp-area exception asks: a
//!     folder by its name, a `target` or `.build` beside its manifest, a Zig
//!     cache or an Xcode derived-data folder by its layout, or any folder
//!     carrying a valid CACHEDIR.TAG that is not a Python virtual environment. The walk stays on the roots'
//!     filesystems, never follows a link, never enters a version-control store
//!     or a credential store, and does not look for build output inside build
//!     output. A root is the scope, never a finding.
//!   * **Which of it is the same?** Identical-folder analysis (dirs.zig) over
//!     the build folders: content-identical, not name-identical. A folder
//!     with anything unreadable in it is never called a copy.
//!   * **Whose is it?** Each build folder's project is the nearest folder
//!     above it holding `.git` or a manifest (`project_manifests`). Every
//!     checkout under the roots, and every outermost project (one inside no
//!     other), is a project too: each copy is reported, build output or not.
//!     A checkout inside build output (a package manager's) is part of it.
//!     gitinfo.zig says where its main code lives and whether this copy holds
//!     work found nowhere else.
//!
//! **What it may change: build output, to the Trash or (`permanently`)
//! deleted for good, nothing else.** A build
//! folder is eligible when nothing in it, the folders included, was modified
//! or had its status changed for `older_s` (default a day): a status change
//! is set by the system, so an unpacker that restores old modification
//! times still counts as fresh. It must also lie below a root (never be
//! one), not be or hold a protected location (protect.zig, on the real path,
//! with its exception for build output in temp areas such as `/private/tmp`
//! and `$TMPDIR`), not be inside a
//! version-control store, and have been read completely. Just before a move
//! each folder is checked again: the same folder (device and inode, not a
//! link), still build output by the same rule, still old enough, still on one
//! filesystem, and with no running process using it (inuse.zig): a server reads
//! its `node_modules` without writing it, so age alone would let it go. Whole
//! project copies are reported with their verdict and are never moved by this
//! module.

const std = @import("std");
const builtin = @import("builtin");
const libc = @import("sys.zig").c;
const types = @import("types.zig");
const fast_walker = @import("fast_walker.zig");
const dedupe = @import("dedupe.zig");
const buildrule = @import("buildrule.zig");
const realpath = @import("realpath.zig");
const protect = @import("protect.zig");
const filters = @import("filters.zig");
const pstat = @import("pstat.zig");
const session = @import("session.zig");
const gitinfo = @import("gitinfo.zig");
const trash_mod = @import("trash.zig");
const inuse = @import("inuse.zig");
const remove = @import("remove.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Names the JSON document; bumped only when a field changes meaning or goes.
pub const schema_version = "zdedupe-clean/1";
pub const default_older_s: i64 = 24 * std.time.s_per_hour;
/// Shortest `older_s` accepted: a build that is writing is never moved.
pub const min_older_s: i64 = 10 * std.time.s_per_min;

/// Besides `.git`, the files that make a folder a project root.
pub const project_manifests = [_][]const u8{
    "package.json", "Cargo.toml",    "build.zig",        "Package.swift",    "pyproject.toml",
    "setup.py",     "go.mod",        "pom.xml",          "build.gradle",     "build.gradle.kts",
    "Gemfile",      "composer.json", "deno.json",        "CMakeLists.txt",   "meson.build",
    "mix.exs",      "pubspec.yaml",  "svelte.config.js", "svelte.config.ts",
};

comptime {
    // Every manifest the build-output rule looks for marks a project.
    for (buildrule.beside) |b| for (b.manifests) |m| {
        for (project_manifests) |p| {
            if (std.mem.eql(u8, p, m)) break;
        } else @compileError("project_manifests lacks " ++ m);
    };
    std.debug.assert(project_manifests.len < 63);
}

/// Names the finding walk prunes: build output (each is then a finding),
/// version-control stores (each marks a checkout) and credential stores.
const walk_excludes = buildrule.names ++ protect.component_names ++ types.Config.credential_excludes;

const vcs_bit: u64 = 1 << 63;

/// Build folders the text report lists per root; the JSON lists them all.
const text_rows_per_root: usize = 25;

// ===========================================================================
// The report
// ===========================================================================

pub const Rule = buildrule.Rule;

pub const Root = struct {
    /// As given.
    given: []const u8,
    /// Real path (links resolved).
    path: []const u8,
    /// Why it was not scanned.
    err: ?[]const u8 = null,
    build_dirs: u64 = 0,
    bytes: u64 = 0,
    files: u64 = 0,
    /// Entries the walk could not read.
    unreadable: u64 = 0,
    /// Entries not read on purpose: credential stores, another app's
    /// library, another volume.
    left_out: u64 = 0,
};

/// What `trash` would do with a build folder now.
pub const Check = struct {
    eligible: bool = false,
    refusal: ?[]const u8 = null,
    /// Newest modification or status change inside, the folder included.
    newest_change: ?i64 = null,
};

pub const BuildDir = struct {
    path: []const u8,
    /// Its name.
    kind: []const u8,
    rule: Rule,
    root: usize,
    project: ?usize = null,
    dev: u64,
    ino: u64,
    /// On disk (allocated blocks); each inode once.
    bytes: u64 = 0,
    logical_bytes: u64 = 0,
    files: u64 = 0,
    /// Allocated bytes of files here with other hard links: removing the
    /// folder frees them only if every other link goes too.
    hardlinked_bytes: u64 = 0,
    newest_mtime: ?i64 = null,
    complete: bool = true,
    duplicate_set: ?usize = null,
    /// Found only by its CACHEDIR.TAG, and not a Cargo build folder (which
    /// keeps `.rustc_info.json` beside the tag): more likely a cache of
    /// downloads than build output, such as Hugging Face models or the
    /// Cargo, Gradle and uv package caches. Listed, but moved by
    /// `trashEligible` only with `Options.caches`, and picked by no Select
    /// rule in the apps.
    cache: bool = false,
    trash: Check = .{},
    /// Moved to the Trash or deleted from this report.
    removed: bool = false,
};

/// Whether the folder at `path` holds a Cargo build: Cargo writes
/// `.rustc_info.json` into every target folder, and never into its registry.
fn cargoBuild(a: Allocator, path: []const u8) bool {
    const info = std.fmt.allocPrintSentinel(a, "{s}/.rustc_info.json", .{path}, 0) catch return false;
    const st = pstat.lstat(info.ptr) catch return false;
    return st.isFile();
}

pub const DuplicateSet = struct {
    /// The members' name, or `mixed`.
    kind: []const u8,
    /// Build folder indices, by path.
    members: []const usize,
    bytes_each: u64,
    files_each: u64,
    /// What removing all but the largest copy frees.
    reclaimable: u64,
};

pub const Project = struct {
    path: []const u8,
    root: usize,
    markers: []const []const u8,
    build_dirs: u64 = 0,
    build_bytes: u64 = 0,
    /// Null when git is not available.
    facts: ?gitinfo.Facts = null,
};

/// `trashed_as` is null when the Trash that moved it did not say where (a
/// host's own, through `HostTrash`).
pub const Moved = struct { path: []const u8, bytes: u64, trashed_as: ?[]const u8 };
pub const Skipped = struct { path: []const u8, bytes: u64, reason: []const u8 };

pub const TrashRun = struct {
    moved: []const Moved = &.{},
    skipped: []const Skipped = &.{},
    bytes_moved: u64 = 0,
};

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    generated_at: i64 = 0,
    older_s: i64 = default_older_s,
    roots: []Root = &.{},
    main_roots: []const []const u8 = &.{},
    /// Largest first.
    build_dirs: []BuildDir = &.{},
    /// Most reclaimable first.
    duplicate_sets: []DuplicateSet = &.{},
    /// Largest build output first, then by path.
    projects: []Project = &.{},
    git_version: ?[]const u8 = null,
    trash: ?TrashRun = null,
    /// `trash` deleted the folders for good instead of moving them (the text
    /// report says so; the JSON's `trashed_as` is null for each either way).
    deleted: bool = false,

    pub fn deinit(self: *Report) void {
        self.arena.deinit();
    }

    pub fn eligibleBytes(self: *const Report) struct { count: u64, bytes: u64 } {
        var count: u64 = 0;
        var bytes: u64 = 0;
        for (self.build_dirs) |b| if (b.trash.eligible) {
            count += 1;
            bytes += b.bytes;
        };
        return .{ .count = count, .bytes = bytes };
    }
};

/// Moves one item to the Trash; tests substitute their own.
pub const TrashFn = *const fn (arena: Allocator, path: []const u8, is_dir: bool) trash_mod.Outcome;
/// True when a folder must not be moved; tests substitute their own.
pub const GuardFn = *const fn (ctx: ?*const anyopaque, path: []const u8) bool;
/// Which running process is using a folder; tests substitute their own.
pub const HolderFn = *const fn (arena: Allocator, path: []const u8) inuse.Answer;

/// A host's Trash (the callback every session delete takes), used instead of
/// `trash_fn` when set: a sandboxed app must move items through its own.
pub const HostTrash = struct {
    call: session.TrashFn,
    user: ?*anyopaque,
};

pub const Options = struct {
    roots: []const []const u8,
    /// Where main checkouts are looked for; empty is `~/work`.
    main_roots: []const []const u8 = &.{},
    older_s: i64 = default_older_s,
    threads: u32 = 0,
    git_exe: []const u8 = "git",
    /// Seconds since the epoch ages are measured from; null is now.
    now: ?i64 = null,
    trash_fn: TrashFn = trash_mod.moveToTrash,
    host_trash: ?HostTrash = null,
    /// Delete each folder for good (remove.zig) instead of moving it to the
    /// Trash; every check before it is the same.
    permanently: bool = false,
    /// `trashEligible` moves caches (`BuildDir.cache`) too; named folders
    /// (`trashSelected`) move whatever they are.
    caches: bool = false,
    /// Progress out and cancellation in, as for every scan.
    monitor: ?*types.Monitor = null,
    guard_fn: GuardFn = protectedByCore,
    guard_ctx: ?*const anyopaque = null,
    /// Who uses a folder. Null asks an `inuse.Snapshot` of every process,
    /// read again when older than `snapshot_max_age_ns`: reading them all
    /// takes a second or more, too long to repeat for each of thousands of
    /// folders. The age check (`checkFolder`) still runs on each folder
    /// just before it moves.
    holder_fn: ?HolderFn = null,
    snapshot_max_age_ns: u64 = 5 * std.time.ns_per_s,
};

/// protect.zig, with the real home folder from the user database and the
/// build-output rule on disk for its temp-area exception.
pub fn protectedByCore(_: ?*const anyopaque, path: []const u8) bool {
    // The home folder by its real path, as the roots and findings are.
    var buf: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const home = if (session.userHome()) |h| (realpath.of(fba.allocator(), filters.trimSep(h)) catch null) orelse filters.trimSep(h) else null;
    const guard: protect.Protection = .{ .home = home, .build_output = buildrule.on_disk };
    return guard.guardsFolder(path);
}

// ===========================================================================
// Scanning
// ===========================================================================

const Candidate = struct { path: []const u8, rule: Rule };

/// Find, measure, compare and judge. Moves nothing.
pub fn scan(gpa: Allocator, io: Io, opts: Options) !Report {
    var report: Report = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    errdefer report.deinit();
    const a = report.arena.allocator();
    report.generated_at = opts.now orelse realtimeSeconds();
    report.older_s = opts.older_s;

    report.roots = try resolveRoots(a, opts.roots);
    report.main_roots = try mainRoots(a, opts.main_roots);

    // --- find -------------------------------------------------------------
    var markers: std.StringHashMapUnmanaged(u64) = .empty;
    var candidates: std.ArrayListUnmanaged(Candidate) = .empty;
    {
        var fw = fast_walker.FastWalker.init(gpa);
        defer fw.deinit();
        fw.setIncludeHidden(true);
        fw.setOneFilesystem(true);
        fw.setSkipAppLibraries(true);
        fw.setFollowSymlinks(false);
        fw.enableTreeRecording();
        fw.setSizeFilter(0, 0);
        fw.disableHardLinkDetection();
        fw.setNoMaterialize(true);
        // Tagged folders are entered: a tag alone is not the rule (a tagged
        // Python virtual environment is not build output, and what is inside
        // one may be), so each is judged on disk below.
        fw.setExcludeCacheDirs(false);
        fw.setExcludes(&walk_excludes);
        // An agent's worktrees under <repo>/.claude/worktrees are checkouts
        // like any other, each with its own build output.
        fw.setAgentWorktrees(true);
        fw.setThreads(opts.threads);
        fw.setMonitor(opts.monitor);
        // From macOS `/`, the Data volume is walked through its firmlinks
        // only, as the duplicate scan walks it: under its mount point as well,
        // every build folder in it was listed a second time.
        var root_paths: std.ArrayListUnmanaged([]const u8) = .empty;
        for (report.roots) |root| if (root.err == null) try root_paths.append(a, root.path);
        if (realpath.dataVolumeUnder(root_paths.items)) |data| {
            try fw.allowDevice(data.dev);
            const excluded = try a.alloc([]const u8, 1);
            excluded[0] = data.path;
            fw.setExcludePaths(excluded);
        }
        for (report.roots) |*root| {
            if (root.err != null) continue;
            fw.walk(root.path) catch |err| switch (err) {
                error.OutOfMemory, error.Cancelled => return err,
                else => root.err = @errorName(err),
            };
        }
        try fw.finish();

        for (fw.files.items) |f| {
            const name = filters.baseName(f.path);
            const parent = filters.parentDir(f.path) orelse continue;
            // zig-lens-ignore: EQL-FOR-SECRETS file names, not secrets
            if (std.mem.eql(u8, name, "CACHEDIR.TAG") and buildrule.onDisk(parent) == .cachedir_tag) {
                try candidates.append(a, .{ .path = try a.dupe(u8, parent), .rule = .cachedir_tag });
            }
            const bit = manifestBit(name) orelse continue;
            try markDir(a, &markers, parent, bit);
        }
        for (fw.skips.items) |s| {
            const root = rootOf(report.roots, s.path) orelse continue;
            switch (s.reason) {
                .excluded => {
                    const name = filters.baseName(s.path);
                    if (isVcsName(name)) {
                        try markDir(a, &markers, filters.parentDir(s.path) orelse continue, vcs_bit);
                    } else if (buildrule.isName(name)) {
                        try candidates.append(a, .{ .path = try a.dupe(u8, s.path), .rule = .name });
                    }
                },
                .credentials, .other_volume, .app_library => report.roots[root].left_out += 1,
                .unreadable, .denied, .privacy, .partial => report.roots[root].unreadable += 1,
            }
        }
        // Each folder's children as the layouts need them, from the walk's
        // own records: folders it entered and regular files it listed.
        var listings: std.StringHashMapUnmanaged(buildrule.Seen) = .empty;
        defer listings.deinit(gpa);
        // Beside a manifest, waiting on their own listing for the layout check.
        var beside: std.ArrayListUnmanaged([]const u8) = .empty;
        defer beside.deinit(gpa);
        for (fw.dirs.items) |d| {
            const name = filters.baseName(d.path);
            const parent = filters.parentDir(d.path) orelse continue;
            if (buildrule.Seen.wants(name)) {
                const gop = try listings.getOrPut(gpa, parent);
                if (!gop.found_existing) gop.value_ptr.* = .{};
                gop.value_ptr.note(name, true);
            }
            const manifests = buildrule.manifestsFor(name) orelse continue;
            const have = markers.get(parent) orelse 0;
            for (manifests) |m| {
                if (have & manifestBit(m).? != 0) {
                    try beside.append(gpa, d.path);
                    break;
                }
            }
        }
        for (fw.files.items) |f| {
            const name = filters.baseName(f.path);
            if (!buildrule.Seen.wants(name)) continue;
            const seen = listings.getPtr(filters.parentDir(f.path) orelse continue) orelse continue;
            seen.note(name, false);
        }
        const nothing_listed: buildrule.Seen = .{};
        for (beside.items) |path| {
            const listed = listings.getPtr(path) orelse &nothing_listed;
            if (!buildrule.layoutHolds(filters.baseName(path), listed)) continue;
            try candidates.append(a, .{ .path = try a.dupe(u8, path), .rule = .beside_manifest });
        }
        var listing_it = listings.iterator();
        while (listing_it.next()) |kv| {
            const rule = buildrule.shapeOf(kv.value_ptr) orelse continue;
            try candidates.append(a, .{ .path = try a.dupe(u8, kv.key_ptr.*), .rule = rule });
        }
    }

    const found = try keepOutermost(a, report.roots, candidates.items);

    // --- whose -------------------------------------------------------------
    var projects: std.ArrayListUnmanaged(Project) = .empty;
    var project_of: std.StringHashMapUnmanaged(usize) = .empty;
    for (found.items) |*b| {
        const dir = nearestProject(&markers, b.path, report.roots[b.root].path) orelse continue;
        b.project = try projectIndex(a, &projects, &project_of, &markers, dir, b.root);
    }
    // Every checkout, and every outermost project: each copy of a project
    // under a root, whether or not it holds build output. One inside build
    // output (a package manager's checkout) belongs to that output.
    var build_paths: std.StringHashMapUnmanaged(void) = .empty;
    for (found.items) |b| try build_paths.put(a, b.path, {});
    var marker_it = markers.iterator();
    while (marker_it.next()) |kv| {
        const dir = kv.key_ptr.*;
        const root = rootOf(report.roots, dir) orelse continue;
        if (kv.value_ptr.* & vcs_bit == 0 and nearestProject(&markers, dir, report.roots[root].path) != null) continue;
        if (insideAny(&build_paths, dir, report.roots[root].path)) continue;
        _ = try projectIndex(a, &projects, &project_of, &markers, dir, root);
    }

    // --- measure and compare -----------------------------------------------
    var sets: std.ArrayListUnmanaged(DuplicateSet) = .empty;
    if (found.items.len > 0) {
        var finder = dedupe.DupeFinder.init(gpa, .{
            .include_hidden = true,
            .excludes = &types.Config.credential_excludes,
            .one_filesystem = true,
            .skip_app_libraries = true,
            .analyze_dirs = true,
            .threads = opts.threads,
            .monitor = opts.monitor,
        });
        defer finder.deinit();
        const paths = try a.alloc([]const u8, found.items.len);
        for (found.items, paths) |b, *p| p.* = b.path;
        try finder.scan(paths);
        if (opts.monitor) |m| m.enter(.checking, 0);

        var by_path: std.StringHashMapUnmanaged(u32) = .empty;
        for (found.items, 0..) |b, i| try by_path.put(a, b.path, @intCast(i));
        var owners: Owners = .{ .by_path = &by_path };
        defer owners.memo.deinit(gpa);
        for (finder.files.items) |*f| {
            const i = try owners.of(gpa, f.path) orelse continue;
            const b = &found.items[i];
            if (f.link_of == null) {
                b.files += 1;
                b.bytes += f.allocated;
                b.logical_bytes += f.size;
                if (f.nlink > 1) b.hardlinked_bytes += f.allocated;
            }
            b.newest_mtime = if (b.newest_mtime) |n| @max(n, f.mtime) else f.mtime;
        }
        for (finder.getSkips()) |s| {
            switch (s.reason) {
                .excluded, .credentials => continue,
                else => {},
            }
            const i = by_path.get(s.path) orelse (try owners.of(gpa, s.path)) orelse continue;
            found.items[i].complete = false;
        }

        // Largest first; every index below is into this order.
        std.sort.pdq(BuildDir, found.items, {}, largerFirst);
        by_path.clearRetainingCapacity();
        for (found.items, 0..) |b, i| try by_path.put(a, b.path, @intCast(i));

        if (finder.getDirAnalysis()) |analysis| {
            for (analysis.identical_sets) |set| {
                var members: std.ArrayListUnmanaged(usize) = .empty;
                for (set.dirs) |d| {
                    if (by_path.get(d.path)) |i| try members.append(a, i);
                }
                if (members.items.len < 2) continue;
                std.sort.pdq(usize, members.items, found.items, byPath);
                try sets.append(a, setOf(found.items, members.items));
            }
        }
    }
    std.sort.pdq(DuplicateSet, sets.items, {}, moreReclaimable);
    for (sets.items, 0..) |set, k| {
        for (set.members) |i| found.items[i].duplicate_set = k;
    }

    // --- tally ---------------------------------------------------------------
    for (found.items) |b| {
        const root = &report.roots[b.root];
        root.build_dirs += 1;
        root.bytes += b.bytes;
        root.files += b.files;
    }
    // Projects were numbered as found; renumber by size and point folders at them.
    for (found.items) |b| {
        const p = &projects.items[b.project orelse continue];
        p.build_dirs += 1;
        p.build_bytes += b.bytes;
    }
    const order = try a.alloc(usize, projects.items.len);
    for (order, 0..) |*o, i| o.* = i;
    std.sort.pdq(usize, order, projects.items, projectLess);
    const renumber = try a.alloc(usize, projects.items.len);
    const sorted = try a.alloc(Project, projects.items.len);
    for (order, 0..) |old, new| {
        renumber[old] = new;
        sorted[new] = projects.items[old];
    }
    for (found.items) |*b| {
        if (b.project) |p| b.project = renumber[p];
    }

    var starting: gitinfo.Mutex = .{};
    const git = gitinfo.Git.init(gpa, io, a, opts.git_exe, &starting);
    report.git_version = git.version;
    if (opts.monitor) |m| m.enter(.checking, found.items.len + if (git.available()) sorted.len else 0);

    // --- may it go -------------------------------------------------------------
    try checkFolders(gpa, opts, report.generated_at, found.items);

    // --- git -------------------------------------------------------------------
    if (git.available()) {
        const index = gitinfo.MainIndex.build(a, report.main_roots);
        try inspectProjects(a, opts, &git, &index, sorted);
    }

    report.build_dirs = found.items;
    report.duplicate_sets = sets.items;
    report.projects = sorted;
    return report;
}

/// Scan, then move every eligible build folder to the Trash, or with
/// `opts.permanently` delete each for good, after the same checks.
pub fn run(gpa: Allocator, io: Io, opts: Options, move: bool) !Report {
    var report = try scan(gpa, io, opts);
    errdefer report.deinit();
    if (move) {
        try trashEligible(gpa, &report, opts);
        report.deleted = opts.permanently;
    }
    return report;
}

/// Move the eligible build folders to the Trash, largest first, each checked
/// again immediately before it goes. Every other build folder is listed as
/// skipped, with the reason.
pub fn trashEligible(gpa: Allocator, report: *Report, opts: Options) !void {
    var run_: Mover = .{ .gpa = gpa, .a = report.arena.allocator(), .opts = opts, .now = opts.now orelse realtimeSeconds() };
    defer run_.deinit();
    var bytes: u64 = 0;
    for (report.build_dirs) |b| bytes +|= b.bytes;
    run_.start(report.build_dirs.len, bytes);
    for (report.build_dirs) |*b| {
        if (b.cache and !opts.caches) {
            try run_.skip(b, "is a cache of downloads, not build output (--caches moves it)");
            if (opts.monitor) |m| _ = m.done.fetchAdd(1, .monotonic);
            continue;
        }
        try run_.move(b);
    }
    report.trash = run_.result();
}

/// Move the build folders of `report` named in `paths` to the Trash, as
/// `trashEligible` would: each eligible when scanned and checked again just
/// before it goes. Only those are reported; a path that is not one of the
/// report's build folders is skipped and left alone.
pub fn trashSelected(gpa: Allocator, report: *Report, paths: []const []const u8, opts: Options) !void {
    var run_: Mover = .{ .gpa = gpa, .a = report.arena.allocator(), .opts = opts, .now = opts.now orelse realtimeSeconds() };
    defer run_.deinit();
    var by_path: std.StringHashMapUnmanaged(usize) = .empty;
    defer by_path.deinit(gpa);
    for (report.build_dirs, 0..) |b, i| try by_path.put(gpa, b.path, i);
    var done: std.StringHashMapUnmanaged(void) = .empty;
    defer done.deinit(gpa);
    // The folders this run will look at, and their size, for progress.
    var count: u64 = 0;
    var bytes: u64 = 0;
    {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        for (paths) |path| {
            if ((try seen.getOrPut(gpa, path)).found_existing) continue;
            count += 1;
            if (by_path.get(path)) |i| bytes +|= report.build_dirs[i].bytes;
        }
    }
    run_.start(count, bytes);
    for (paths) |path| {
        if ((try done.getOrPut(gpa, path)).found_existing) continue;
        const i = by_path.get(path) orelse {
            try run_.skipped.append(run_.a, .{ .path = try run_.a.dupe(u8, path), .bytes = 0, .reason = "is not a build folder in these results" });
            if (run_.opts.monitor) |m| _ = m.done.fetchAdd(1, .monotonic);
            continue;
        };
        try run_.move(&report.build_dirs[i]);
    }
    report.trash = run_.result();
}

/// Where an item went in the Trash (null when unknown), or why it stayed.
const MoveOutcome = union(enum) { moved: ?[]const u8, failed: []const u8 };

/// One Trash run: what moved, what stayed and why.
const Mover = struct {
    gpa: Allocator,
    a: Allocator,
    opts: Options,
    now: i64,
    moved: std.ArrayListUnmanaged(Moved) = .empty,
    skipped: std.ArrayListUnmanaged(Skipped) = .empty,
    bytes_moved: u64 = 0,
    /// See `Options.holder_fn`.
    snapshot: ?inuse.Snapshot = null,

    fn deinit(self: *Mover) void {
        if (self.snapshot) |*snap| snap.deinit();
    }

    /// Progress: `total` folders to look at holding `bytes`; `done` counts
    /// those looked at, moved or not, and `bytes_done` the bytes moved.
    fn start(self: *Mover, total: u64, bytes: u64) void {
        const m = self.opts.monitor orelse return;
        m.done.store(0, .release);
        m.total.store(total, .release);
        m.bytes_done.store(0, .release);
        m.bytes_total.store(bytes, .release);
    }

    fn skip(self: *Mover, b: *const BuildDir, reason: []const u8) !void {
        try self.skipped.append(self.a, .{ .path = b.path, .bytes = b.bytes, .reason = reason });
    }

    /// Why `path` must stay because of a running process, or null.
    fn inUse(self: *Mover, path: []const u8) !?[]const u8 {
        const answer = if (self.opts.holder_fn) |holder| holder(self.a, path) else answer: {
            const stale = if (self.snapshot) |*snap| snap.ageNs() > self.opts.snapshot_max_age_ns else true;
            if (stale) {
                if (self.snapshot) |*old| old.deinit();
                self.snapshot = inuse.Snapshot.current(self.gpa);
            }
            break :answer self.snapshot.?.holderOf(self.a, path);
        };
        return describeHolder(self.a, answer);
    }

    fn move(self: *Mover, b: *BuildDir) !void {
        if (self.opts.monitor) |m| m.begin(0, b.path);
        defer if (self.opts.monitor) |m| {
            m.end(0);
            _ = m.done.fetchAdd(1, .monotonic);
        };
        if (self.opts.monitor) |m| if (m.cancelled()) return self.skip(b, "the move was cancelled");
        if (!b.trash.eligible) return self.skip(b, b.trash.refusal orelse "not eligible");
        if (stillBuildOutput(self.a, b)) |reason| return self.skip(b, reason);
        const again = checkFolder(self.gpa, self.opts, self.now, b);
        if (!again.eligible) return self.skip(b, again.refusal orelse "not eligible");
        if (try self.inUse(b.path)) |reason| return self.skip(b, reason);
        const outcome: MoveOutcome = if (self.opts.permanently)
            deleteFolder(self.a, b.path)
        else if (self.opts.host_trash) |host|
            hostTrash(self.a, host, b.path)
        else switch (self.opts.trash_fn(self.a, b.path, true)) {
            .moved => |where| .{ .moved = where },
            .failed => |why| .{ .failed = why },
        };
        switch (outcome) {
            .moved => |where| {
                try self.moved.append(self.a, .{ .path = b.path, .bytes = b.bytes, .trashed_as = where });
                self.bytes_moved += b.bytes;
                b.removed = true;
                if (self.opts.monitor) |m| _ = m.bytes_done.fetchAdd(b.bytes, .monotonic);
            },
            .failed => |why| try self.skip(b, why),
        }
    }

    fn result(self: *const Mover) TrashRun {
        return .{ .moved = self.moved.items, .skipped = self.skipped.items, .bytes_moved = self.bytes_moved };
    }
};

/// Delete one folder for good.
fn deleteFolder(a: Allocator, path: []const u8) MoveOutcome {
    const z = a.dupeSentinel(u8, path, 0) catch return .{ .failed = "out of memory" };
    if (remove.tree(z.ptr)) |errno| return .{ .failed = remove.reason(errno) };
    return .{ .moved = null };
}

/// Move one folder through the host's Trash.
fn hostTrash(a: Allocator, host: HostTrash, path: []const u8) MoveOutcome {
    const z = a.dupeSentinel(u8, path, 0) catch return .{ .failed = "out of memory" };
    const paths = [_][*:0]const u8{z.ptr};
    var err_buf: [512]u8 = undefined;
    err_buf[0] = 0;
    if (host.call(host.user, &paths, 1, &err_buf, err_buf.len) == 0) return .{ .moved = null };
    const len = std.mem.indexOfScalar(u8, &err_buf, 0) orelse err_buf.len;
    if (len == 0) return .{ .failed = "could not be moved to the Trash" };
    return .{ .failed = a.dupe(u8, err_buf[0..len]) catch "could not be moved to the Trash" };
}

fn resolveRoots(a: Allocator, given: []const []const u8) ![]Root {
    const roots = try a.alloc(Root, given.len);
    const devs = try a.alloc(u64, given.len);
    for (given, roots, devs) |g, *r, *dev| {
        r.* = .{ .given = g, .path = g };
        dev.* = 0;
        const real = gitinfo.realPath(a, g) orelse {
            r.err = "cannot be read";
            continue;
        };
        r.path = filters.trimSep(real);
        const z = try a.dupeSentinel(u8, r.path, 0);
        const st = pstat.lstat(z.ptr) catch {
            r.err = "cannot be read";
            continue;
        };
        if (!st.isDir()) r.err = "not a folder";
        dev.* = st.dev;
    }
    // A root inside another (or given twice) would be reported twice, unless
    // the walk of the outer one never reaches it.
    for (roots, 0..) |*r, i| {
        if (r.err != null) continue;
        for (roots, 0..) |other, j| {
            if (i == j or other.err != null) continue;
            const same = std.mem.eql(u8, r.path, other.path);
            const inside = !same and filters.isAtOrUnder(r.path, other.path) and
                devs[i] == devs[j] and walkReaches(other.path, r.path);
            if ((same and j < i) or inside) {
                r.err = "inside another root";
                break;
            }
        }
    }
    return roots;
}

/// Whether the finding walk from root `outer` reaches `inner`, a folder on
/// the same volume below it: not when a folder on the way, `inner` itself
/// included, is one the walk prunes without a word, a credential store
/// (bar an agent's `.claude/worktrees`, which it enters) or another app's
/// library. Build output it prunes is a finding, so what lies inside that
/// is reported with it.
fn walkReaches(outer: []const u8, inner: []const u8) bool {
    var parts = std.mem.tokenizeScalar(u8, inner[filters.trimSep(outer).len..], '/');
    while (parts.next()) |part| {
        const credential = for (types.Config.credential_excludes) |c| {
            // zig-lens-ignore: EQL-FOR-SECRETS directory names, not secrets
            if (std.mem.eql(u8, c, part)) break true;
        } else false;
        if (credential) {
            const next = parts.peek() orelse return false;
            // zig-lens-ignore: EQL-FOR-SECRETS directory names, not secrets
            const agent = std.mem.eql(u8, part, fast_walker.agent_store) and std.mem.eql(u8, next, fast_walker.agent_worktrees);
            if (!agent) return false;
        }
        for (types.Config.app_library_suffixes) |suffix| {
            if (std.ascii.endsWithIgnoreCase(part, suffix)) return false;
        }
    }
    return true;
}

fn mainRoots(a: Allocator, given: []const []const u8) ![]const []const u8 {
    if (given.len > 0) return given;
    const home = session.userHome() orelse return &.{};
    const out = try a.alloc([]const u8, 1);
    out[0] = try std.fmt.allocPrint(a, "{s}/work", .{filters.trimSep(home)});
    return out;
}

fn manifestBit(name: []const u8) ?u64 {
    for (project_manifests, 0..) |m, i| {
        // zig-lens-ignore: EQL-FOR-SECRETS file names, not secrets
        if (std.mem.eql(u8, m, name)) return @as(u64, 1) << @intCast(i);
    }
    return null;
}

fn isVcsName(name: []const u8) bool {
    // zig-lens-ignore: EQL-FOR-SECRETS directory names, not secrets
    for (protect.component_names) |v| if (std.mem.eql(u8, v, name)) return true;
    return false;
}

fn markDir(a: Allocator, markers: *std.StringHashMapUnmanaged(u64), dir: []const u8, bit: u64) !void {
    const gop = try markers.getOrPut(a, dir);
    if (!gop.found_existing) {
        gop.key_ptr.* = try a.dupe(u8, dir);
        gop.value_ptr.* = 0;
    }
    gop.value_ptr.* |= bit;
}

fn rootOf(roots: []const Root, path: []const u8) ?usize {
    for (roots, 0..) |r, i| {
        if (r.err == null and filters.isAtOrUnder(path, r.path)) return i;
    }
    return null;
}

/// Candidates that are real folders below a root and inside no other
/// candidate, with their identity.
fn keepOutermost(a: Allocator, roots: []const Root, candidates: []Candidate) !std.ArrayListUnmanaged(BuildDir) {
    std.sort.pdq(Candidate, candidates, {}, struct {
        fn less(_: void, x: Candidate, y: Candidate) bool {
            return preorderLess(x.path, y.path);
        }
    }.less);
    var out: std.ArrayListUnmanaged(BuildDir) = .empty;
    var last: ?[]const u8 = null;
    for (candidates) |c| {
        // In preorder a folder's descendants follow it directly, so the last
        // folder kept is the only one that can hold this one.
        if (last) |l| if (filters.isAtOrUnder(c.path, l)) continue;
        const root = rootOf(roots, c.path) orelse continue;
        // A root is the scope, never a finding.
        if (std.mem.eql(u8, roots[root].path, c.path)) continue;
        const z = try a.dupeSentinel(u8, c.path, 0);
        const st = pstat.lstat(z.ptr) catch continue;
        if (!st.isDir()) continue;
        try out.append(a, .{
            .path = c.path,
            .kind = filters.baseName(c.path),
            .rule = c.rule,
            .root = root,
            .dev = st.dev,
            .ino = st.ino,
            .cache = c.rule == .cachedir_tag and !cargoBuild(a, c.path),
        });
        last = c.path;
    }
    return out;
}

/// Paths in preorder: `/` sorts below every other byte, so `/a/b/c` comes
/// between `/a/b` and `/a/b-c`.
fn preorderLess(x: []const u8, y: []const u8) bool {
    const n = @min(x.len, y.len);
    for (x[0..n], y[0..n]) |cx, cy| {
        if (cx == cy) continue;
        const rx: u16 = if (cx == '/') 0 else @as(u16, cx) + 1;
        const ry: u16 = if (cy == '/') 0 else @as(u16, cy) + 1;
        return rx < ry;
    }
    return x.len < y.len;
}

/// `path` lies inside one of `dirs` (strictly), below `root`.
fn insideAny(dirs: *const std.StringHashMapUnmanaged(void), path: []const u8, root: []const u8) bool {
    var dir = filters.parentDir(path) orelse return false;
    while (filters.isAtOrUnder(dir, root)) {
        if (dirs.contains(dir)) return true;
        if (std.mem.eql(u8, dir, root)) return false;
        dir = filters.parentDir(dir) orelse return false;
    }
    return false;
}

/// The nearest folder above `path`, up to `root`, holding a project marker.
fn nearestProject(markers: *const std.StringHashMapUnmanaged(u64), path: []const u8, root: []const u8) ?[]const u8 {
    var dir = filters.parentDir(path) orelse return null;
    while (true) {
        if (markers.get(dir)) |m| if (m != 0) return dir;
        if (std.mem.eql(u8, dir, root)) return null;
        dir = filters.parentDir(dir) orelse return null;
        if (!filters.isAtOrUnder(dir, root)) return null;
    }
}

fn projectIndex(
    a: Allocator,
    projects: *std.ArrayListUnmanaged(Project),
    index: *std.StringHashMapUnmanaged(usize),
    markers: *const std.StringHashMapUnmanaged(u64),
    dir: []const u8,
    root: usize,
) !usize {
    const gop = try index.getOrPut(a, dir);
    if (gop.found_existing) return gop.value_ptr.*;
    const path = try a.dupe(u8, dir);
    gop.key_ptr.* = path;
    gop.value_ptr.* = projects.items.len;
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    const mask = markers.get(dir) orelse 0;
    if (mask & vcs_bit != 0) try names.append(a, ".git");
    for (project_manifests, 0..) |m, i| {
        if (mask & (@as(u64, 1) << @intCast(i)) != 0) try names.append(a, m);
    }
    try projects.append(a, .{ .path = path, .root = root, .markers = names.items });
    return gop.value_ptr.*;
}

/// Which build folder each scanned path is in, by its nearest known folder.
const Owners = struct {
    by_path: *const std.StringHashMapUnmanaged(u32),
    /// Folder -> build folder index, or `none`.
    memo: std.StringHashMapUnmanaged(u32) = .empty,

    const none = std.math.maxInt(u32);

    fn of(self: *Owners, gpa: Allocator, path: []const u8) !?u32 {
        var chain: [32][]const u8 = undefined;
        var depth: usize = 0;
        var dir = filters.parentDir(path);
        const found: u32 = while (dir) |d| {
            if (self.by_path.get(d)) |i| break i;
            if (self.memo.get(d)) |i| break i;
            if (depth < chain.len) {
                chain[depth] = d;
                depth += 1;
            }
            dir = filters.parentDir(d);
        } else none;
        for (chain[0..depth]) |d| try self.memo.put(gpa, d, found);
        return if (found == none) null else found;
    }
};

fn largerFirst(_: void, x: BuildDir, y: BuildDir) bool {
    if (x.bytes != y.bytes) return x.bytes > y.bytes;
    return std.mem.order(u8, x.path, y.path) == .lt;
}

fn byPath(dirs: []const BuildDir, x: usize, y: usize) bool {
    return std.mem.order(u8, dirs[x].path, dirs[y].path) == .lt;
}

fn moreReclaimable(_: void, x: DuplicateSet, y: DuplicateSet) bool {
    if (x.reclaimable != y.reclaimable) return x.reclaimable > y.reclaimable;
    return x.members[0] < y.members[0];
}

fn projectLess(projects: []const Project, x: usize, y: usize) bool {
    const px = projects[x];
    const py = projects[y];
    if (px.build_bytes != py.build_bytes) return px.build_bytes > py.build_bytes;
    return std.mem.order(u8, px.path, py.path) == .lt;
}

fn setOf(dirs: []const BuildDir, members: []const usize) DuplicateSet {
    var total: u64 = 0;
    var largest: u64 = 0;
    var files: u64 = 0;
    var kind = dirs[members[0]].kind;
    for (members) |i| {
        total += dirs[i].bytes;
        largest = @max(largest, dirs[i].bytes);
        files = @max(files, dirs[i].files);
        if (!std.mem.eql(u8, kind, dirs[i].kind)) kind = "mixed";
    }
    return .{ .kind = kind, .members = members, .bytes_each = largest, .files_each = files, .reclaimable = total - largest };
}

// ===========================================================================
// May it go
// ===========================================================================

fn cancelled(monitor: ?*const types.Monitor) bool {
    return if (monitor) |m| m.cancelled() else false;
}

/// `checkFolder` for every folder. Each is read whole again, which is most of
/// a large scan's time, so the reading is spread over the workers.
fn checkFolders(gpa: Allocator, opts: Options, now: i64, dirs: []BuildDir) !void {
    const Reader = struct {
        gpa: Allocator,
        monitor: ?*types.Monitor,
        dirs: []const BuildDir,
        ages: []Age,
        next: std.atomic.Value(usize) = .init(0),

        fn work(self: *@This(), worker: usize) void {
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            // Reading must not download what is evicted to the cloud, as in the walk.
            const previous = fast_walker.noMaterializeThisThread();
            defer fast_walker.restoreMaterialize(previous);
            while (!cancelled(self.monitor)) {
                const i = self.next.fetchAdd(1, .monotonic);
                if (i >= self.dirs.len) return;
                const b = &self.dirs[i];
                if (self.monitor) |m| m.begin(worker, b.path);
                self.ages[i] = newestChange(arena_state.allocator(), b.path, b.dev, b.ino, self.monitor);
                _ = arena_state.reset(.retain_capacity);
                if (self.monitor) |m| {
                    m.end(worker);
                    _ = m.done.fetchAdd(1, .monotonic);
                }
            }
        }
    };
    if (dirs.len == 0) return;
    const ages = try gpa.alloc(Age, dirs.len);
    defer gpa.free(ages);
    var reader: Reader = .{ .gpa = gpa, .monitor = opts.monitor, .dirs = dirs, .ages = ages };

    var threads: [max_readers - 1]std.Thread = undefined;
    const wanted: usize = if (opts.threads != 0) opts.threads else std.Thread.getCpuCount() catch 4;
    var spawned: usize = 0;
    while (spawned < @min(wanted, max_readers, dirs.len) - 1) : (spawned += 1) {
        threads[spawned] = std.Thread.spawn(.{}, Reader.work, .{ &reader, spawned + 1 }) catch break;
    }
    reader.work(0);
    for (threads[0..spawned]) |t| t.join();
    if (cancelled(opts.monitor)) return error.Cancelled;

    for (dirs, ages) |*b, age| b.trash = judge(opts, now, b, age);
}

/// What git says of every project. Each takes a dozen or more git calls one
/// after another, so several projects are asked about at a time.
fn inspectProjects(arena: Allocator, opts: Options, git: *const gitinfo.Git, index: *const gitinfo.MainIndex, projects: []Project) !void {
    const Inspector = struct {
        arena: Allocator,
        monitor: ?*types.Monitor,
        git: *const gitinfo.Git,
        index: *const gitinfo.MainIndex,
        projects: []Project,
        checkouts: gitinfo.Checkouts = .{},
        next: std.atomic.Value(usize) = .init(0),

        fn work(self: *@This(), worker: usize) void {
            while (!cancelled(self.monitor)) {
                const i = self.next.fetchAdd(1, .monotonic);
                if (i >= self.projects.len) return;
                const p = &self.projects[i];
                if (self.monitor) |m| m.begin(worker, p.path);
                p.facts = gitinfo.inspect(self.git, self.arena, p.path, self.index, &self.checkouts);
                if (self.monitor) |m| {
                    m.end(worker);
                    _ = m.done.fetchAdd(1, .monotonic);
                }
            }
        }
    };
    if (projects.len == 0) return;
    var inspector: Inspector = .{ .arena = arena, .monitor = opts.monitor, .git = git, .index = index, .projects = projects };
    var threads: [max_inspectors - 1]std.Thread = undefined;
    const wanted: usize = if (opts.threads != 0) opts.threads else std.Thread.getCpuCount() catch 4;
    var spawned: usize = 0;
    while (spawned < @min(wanted, max_inspectors, projects.len) - 1) : (spawned += 1) {
        threads[spawned] = std.Thread.spawn(.{}, Inspector.work, .{ &inspector, spawned + 1 }) catch break;
    }
    inspector.work(0);
    for (threads[0..spawned]) |t| t.join();
    if (cancelled(opts.monitor)) return error.Cancelled;
}

/// `git status` reads a repository on several threads of its own.
const max_inspectors = 8;

/// Each reader holds a descriptor for every level it is down.
const max_readers = 16;

fn checkFolder(gpa: Allocator, opts: Options, now: i64, b: *const BuildDir) Check {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    return judge(opts, now, b, newestChange(arena_state.allocator(), b.path, b.dev, b.ino, null));
}

fn judge(opts: Options, now: i64, b: *const BuildDir, age: Age) Check {
    var check: Check = .{};
    check.newest_change = age.newest;
    check.refusal = refusal: {
        // Named by its own path: a folder reached through a link is not the
        // one that was found, and protection matched the path as spelled.
        if (!realpath.isReal(b.path)) break :refusal "is a link, or is reached through one";
        if (opts.guard_fn(opts.guard_ctx, b.path)) break :refusal "is, or holds, a protected location";
        if (insideVcs(b.path)) break :refusal "is inside a version-control store";
        if (!b.complete) break :refusal "parts of it could not be read";
        if (age.problem) |p| break :refusal p;
        const newest = age.newest orelse break :refusal "its age is unknown";
        if (now - newest < opts.older_s) break :refusal "changed too recently (see newest_change)";
        break :refusal null;
    };
    check.eligible = check.refusal == null;
    return check;
}

/// Why a folder must stay because of a running process, from `answer`, or
/// null when none is using it. Not being able to tell is a reason to leave it.
fn describeHolder(a: Allocator, answer: inuse.Answer) !?[]const u8 {
    return switch (answer) {
        .free => null,
        // Pid 0: Windows refused the folder to us without naming who holds it.
        .held => |h| if (h.pid == 0)
            try std.fmt.allocPrint(a, "in use by {s}", .{h.command})
        else
            try std.fmt.allocPrint(a, "in use by {d} {s}", .{ h.pid, h.command }),
        .unknown => "could not tell whether a running process is using it",
    };
}

/// Why `b` is no longer build output, or null when it still is (by any
/// part of the rule).
fn stillBuildOutput(a: Allocator, b: *const BuildDir) ?[]const u8 {
    if (buildrule.onDisk(b.path) != null) return null;
    const z = a.dupeSentinel(u8, b.path, 0) catch return "out of memory";
    const st = pstat.lstat(z.ptr) catch return "is no longer a folder (gone, or now a link)";
    if (!st.isDir()) return "is no longer a folder (gone, or now a link)";
    return switch (b.rule) {
        .name => "is no longer build output",
        .beside_manifest => "its manifest is gone or its layout changed, so it is no longer build output",
        .cachedir_tag => "its CACHEDIR.TAG is gone, so it is no longer build output",
        .zig_cache, .xcode_derived_data => "its layout changed, so it is no longer build output",
    };
}

fn insideVcs(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (isVcsName(part)) return true;
    return false;
}

const Age = struct {
    newest: ?i64 = null,
    problem: ?[]const u8 = null,
};

/// The newest modification or status change (on Windows, creation) of the
/// folder at `path` and of everything in it, read through descriptors from
/// the folder down (no path is resolved twice, no link or junction followed). The folder must still be the one
/// scanned (`dev`, `ino`), and everything in it on its filesystem and
/// readable; otherwise `problem` says what is wrong. Cancelling `monitor`
/// ends the reading early, with a problem.
fn newestChange(a: Allocator, path: []const u8, dev: u64, ino: u64, monitor: ?*const types.Monitor) Age {
    var age: Age = .{};
    const z = a.dupeSentinel(u8, path, 0) catch return .{ .problem = "out of memory" };
    const top_fd = libc.open(z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(libc.mode_t, 0));
    if (top_fd < 0) return .{ .problem = "is no longer a folder that can be opened (gone, or now a link)" };
    const top = pstat.fstat(top_fd) catch {
        _ = libc.close(top_fd);
        return .{ .problem = "cannot be read" };
    };
    if (top.dev != dev or top.ino != ino) {
        _ = libc.close(top_fd);
        return .{ .problem = "is not the folder that was scanned (it was replaced)" };
    }
    var newest = @max(top.mtime_sec, top.ctime_sec);

    // Each open folder with its descriptor, which the stream owns.
    const Open = struct { dir: *libc.DIR, fd: c_int };
    var stack: std.ArrayListUnmanaged(Open) = .empty;
    const first = libc.fdopendir(top_fd) orelse {
        _ = libc.close(top_fd);
        return .{ .problem = "cannot be read" };
    };
    stack.append(a, .{ .dir = first, .fd = top_fd }) catch {
        _ = libc.closedir(first);
        return .{ .problem = "out of memory" };
    };
    defer for (stack.items) |o| {
        _ = libc.closedir(o.dir);
    };
    while (stack.items.len > 0) {
        if (cancelled(monitor)) {
            age.problem = "the scan was cancelled";
            break;
        }
        const top_open = stack.items[stack.items.len - 1];
        const entry = libc.readdir(top_open.dir) orelse {
            _ = libc.closedir(top_open.dir);
            stack.items.len -= 1;
            continue;
        };
        const name_ptr: [*:0]const u8 = @ptrCast(&entry.name);
        const name = std.mem.span(name_ptr);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const fd = top_open.fd;
        const st = pstat.lstatAt(fd, name_ptr) catch {
            age.problem = "parts of it could not be read";
            break;
        };
        newest = @max(newest, @max(st.mtime_sec, st.ctime_sec));
        if (!st.isDir()) continue;
        if (st.dev != dev) {
            age.problem = "holds another volume's mount point";
            break;
        }
        const child_fd = libc.openat(fd, name_ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(libc.mode_t, 0));
        if (child_fd < 0) {
            age.problem = "parts of it could not be read";
            break;
        }
        const child = libc.fdopendir(child_fd) orelse {
            _ = libc.close(child_fd);
            age.problem = "parts of it could not be read";
            break;
        };
        stack.append(a, .{ .dir = child, .fd = child_fd }) catch {
            _ = libc.closedir(child);
            age.problem = "out of memory";
            break;
        };
    }
    age.newest = newest;
    return age;
}

fn realtimeSeconds() i64 {
    var ts: libc.timespec = undefined;
    _ = libc.clock_gettime(.REALTIME, &ts);
    return @intCast(ts.sec);
}

// ===========================================================================
// Ages on the command line
// ===========================================================================

/// `90s`, `30m`, `24h`, `3d`, `2w`; a bare number is seconds.
pub fn parseAge(text: []const u8) ?i64 {
    if (text.len == 0) return null;
    const unit: i64 = switch (text[text.len - 1]) {
        's' => 1,
        'm' => std.time.s_per_min,
        'h' => std.time.s_per_hour,
        'd' => std.time.s_per_day,
        'w' => std.time.s_per_week,
        '0'...'9' => return std.fmt.parseInt(i64, text, 10) catch null,
        else => return null,
    };
    const n = std.fmt.parseInt(i64, text[0 .. text.len - 1], 10) catch return null;
    if (n < 0) return null;
    return std.math.mul(i64, n, unit) catch null;
}

/// `3d`, `5h`, `12m`, `40s`.
fn formatAge(buf: []u8, seconds: i64) []const u8 {
    const s = @max(seconds, 0);
    const out = if (s >= std.time.s_per_day)
        std.fmt.bufPrint(buf, "{d}d", .{@divFloor(s, std.time.s_per_day)})
    else if (s >= std.time.s_per_hour)
        std.fmt.bufPrint(buf, "{d}h", .{@divFloor(s, std.time.s_per_hour)})
    else if (s >= std.time.s_per_min)
        std.fmt.bufPrint(buf, "{d}m", .{@divFloor(s, std.time.s_per_min)})
    else
        std.fmt.bufPrint(buf, "{d}s", .{s});
    return out catch "?";
}

// ===========================================================================
// Output
// ===========================================================================

/// The JSON document; its schema is in the README ("zdedupe clean").
pub fn writeJson(gpa: Allocator, report: *const Report, out: *Io.Writer) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
    const S = struct {
        fn path(j: *std.json.Stringify, al: Allocator, p: []const u8) !void {
            try j.write(try session.lossy(al, p));
        }
        fn optPath(j: *std.json.Stringify, al: Allocator, p: ?[]const u8) !void {
            if (p) |v| try path(j, al, v) else try j.write(null);
        }
        fn field(j: *std.json.Stringify, name: []const u8, value: anytype) !void {
            try j.objectField(name);
            try j.write(value);
        }
    };
    try json.beginObject();
    try S.field(&json, "schema", schema_version);
    try S.field(&json, "generated_at", report.generated_at);
    try S.field(&json, "older_than_s", report.older_s);

    try json.objectField("git");
    try json.beginObject();
    try S.field(&json, "available", report.git_version != null);
    try S.field(&json, "version", report.git_version);
    try json.endObject();

    try json.objectField("main_roots");
    try json.beginArray();
    for (report.main_roots) |m| try S.path(&json, a, m);
    try json.endArray();

    try json.objectField("roots");
    try json.beginArray();
    for (report.roots) |r| {
        try json.beginObject();
        try json.objectField("path");
        try S.path(&json, a, r.path);
        try json.objectField("given");
        try S.path(&json, a, r.given);
        try S.field(&json, "error", r.err);
        try S.field(&json, "build_dirs", r.build_dirs);
        try S.field(&json, "bytes", r.bytes);
        try S.field(&json, "files", r.files);
        try S.field(&json, "unreadable", r.unreadable);
        try S.field(&json, "left_out", r.left_out);
        try json.endObject();
    }
    try json.endArray();

    try json.objectField("build_dirs");
    try json.beginArray();
    for (report.build_dirs) |b| {
        try json.beginObject();
        try json.objectField("path");
        try S.path(&json, a, b.path);
        try json.objectField("kind");
        try S.path(&json, a, b.kind);
        try S.field(&json, "rule", @tagName(b.rule));
        try json.objectField("root");
        try S.path(&json, a, report.roots[b.root].path);
        try json.objectField("project");
        try S.optPath(&json, a, if (b.project) |p| report.projects[p].path else null);
        try S.field(&json, "bytes", b.bytes);
        try S.field(&json, "logical_bytes", b.logical_bytes);
        try S.field(&json, "files", b.files);
        try S.field(&json, "hardlinked_bytes", b.hardlinked_bytes);
        try S.field(&json, "newest_mtime", b.newest_mtime);
        try S.field(&json, "complete", b.complete);
        try S.field(&json, "duplicate_set", b.duplicate_set);
        try S.field(&json, "cache", b.cache);
        try json.objectField("trash");
        try json.beginObject();
        try S.field(&json, "eligible", b.trash.eligible);
        try S.field(&json, "refusal", b.trash.refusal);
        try S.field(&json, "newest_change", b.trash.newest_change);
        try json.endObject();
        try json.endObject();
    }
    try json.endArray();

    try json.objectField("duplicate_sets");
    try json.beginArray();
    for (report.duplicate_sets) |set| {
        try json.beginObject();
        try json.objectField("kind");
        try S.path(&json, a, set.kind);
        try S.field(&json, "copies", set.members.len);
        try S.field(&json, "bytes_each", set.bytes_each);
        try S.field(&json, "files_each", set.files_each);
        try S.field(&json, "reclaimable", set.reclaimable);
        try json.objectField("paths");
        try json.beginArray();
        for (set.members) |i| try S.path(&json, a, report.build_dirs[i].path);
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();

    try json.objectField("projects");
    try json.beginArray();
    for (report.projects) |p| {
        try json.beginObject();
        try json.objectField("path");
        try S.path(&json, a, p.path);
        try json.objectField("root");
        try S.path(&json, a, report.roots[p.root].path);
        try S.field(&json, "markers", p.markers);
        try S.field(&json, "build_dirs", p.build_dirs);
        try S.field(&json, "build_bytes", p.build_bytes);
        if (p.facts) |f| {
            try S.field(&json, "verdict", @tagName(f.verdict));
            try json.objectField("reasons");
            try json.beginArray();
            for (f.reasons) |r| try S.path(&json, a, r);
            try json.endArray();
            try json.objectField("ignored_by");
            try S.optPath(&json, a, f.ignored_by);
            try json.objectField("git");
            if (f.checkout) |c| {
                try json.beginObject();
                try json.objectField("toplevel");
                try S.path(&json, a, c.toplevel);
                try json.objectField("origin");
                try S.optPath(&json, a, c.origin);
                try json.objectField("origin_key");
                try S.optPath(&json, a, c.origin_key);
                try json.objectField("branch");
                try S.optPath(&json, a, c.branch);
                try S.field(&json, "head", c.head);
                try S.field(&json, "linked_worktree", c.linked_worktree);
                try json.objectField("main_repository");
                try S.optPath(&json, a, c.main_repository);
                try json.objectField("main_checkouts");
                try json.beginArray();
                for (c.main_checkouts) |m| try S.path(&json, a, m);
                try json.endArray();
                try S.field(&json, "is_main_checkout", c.is_main_checkout);
                try S.field(&json, "remotes", c.remotes);
                try S.field(&json, "uncommitted", c.uncommitted);
                try S.field(&json, "unpushed_commits", c.unpushed_commits);
                try S.field(&json, "stashes", c.stashes);
                try S.field(&json, "head_on_remote", c.head_on_remote);
                try S.field(&json, "head_in_main", c.head_in_main);
                try json.objectField("unique_branches");
                try json.beginArray();
                for (c.unique_tips) |t| {
                    try json.beginObject();
                    try json.objectField("name");
                    try S.path(&json, a, t.name);
                    try S.field(&json, "commits", t.commits);
                    try json.endObject();
                }
                try json.endArray();
                try json.endObject();
            } else {
                try json.write(null);
            }
        } else {
            try S.field(&json, "verdict", null);
            try json.objectField("reasons");
            try json.beginArray();
            try json.write("git is not available");
            try json.endArray();
            try S.field(&json, "ignored_by", null);
            try S.field(&json, "git", null);
        }
        try json.endObject();
    }
    try json.endArray();

    var total_bytes: u64 = 0;
    var total_files: u64 = 0;
    var reclaimable: u64 = 0;
    for (report.build_dirs) |b| {
        total_bytes += b.bytes;
        total_files += b.files;
    }
    for (report.duplicate_sets) |s| reclaimable += s.reclaimable;
    const eligible = report.eligibleBytes();
    try json.objectField("totals");
    try json.beginObject();
    try S.field(&json, "build_dirs", report.build_dirs.len);
    try S.field(&json, "bytes", total_bytes);
    try S.field(&json, "files", total_files);
    try S.field(&json, "duplicate_reclaimable", reclaimable);
    try S.field(&json, "eligible", eligible.count);
    try S.field(&json, "eligible_bytes", eligible.bytes);
    try json.endObject();

    try json.objectField("trash");
    if (report.trash) |t| {
        try writeTrashRun(&json, a, t);
    } else {
        try json.write(null);
    }
    try json.endObject();
    try out.writeByte('\n');
}

/// A Trash run as the report's "trash" object: { moved, skipped, bytes_moved }.
pub fn writeTrashRun(json: *std.json.Stringify, a: Allocator, t: TrashRun) !void {
    try json.beginObject();
    try json.objectField("moved");
    try json.beginArray();
    for (t.moved) |m| {
        try json.beginObject();
        try json.objectField("path");
        try json.write(try session.lossy(a, m.path));
        try json.objectField("bytes");
        try json.write(m.bytes);
        try json.objectField("trashed_as");
        if (m.trashed_as) |where| try json.write(try session.lossy(a, where)) else try json.write(null);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("skipped");
    try json.beginArray();
    for (t.skipped) |s| {
        try json.beginObject();
        try json.objectField("path");
        try json.write(try session.lossy(a, s.path));
        try json.objectField("bytes");
        try json.write(s.bytes);
        try json.objectField("reason");
        try json.write(try session.lossy(a, s.reason));
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("bytes_moved");
    try json.write(t.bytes_moved);
    try json.endObject();
}

/// The readable report: per root, largest first; duplicate sets; projects
/// with their verdicts; what the Trash would take (or took).
pub fn writeText(report: *const Report, out: *Io.Writer) !void {
    var size_buf: [32]u8 = undefined;
    var size_buf2: [32]u8 = undefined;
    var age_buf: [16]u8 = undefined;
    const now = report.generated_at;

    var total_bytes: u64 = 0;
    for (report.build_dirs) |b| total_bytes += b.bytes;
    var reclaimable: u64 = 0;
    for (report.duplicate_sets) |s| reclaimable += s.reclaimable;
    try out.print("Build output under {d} root{s}: {s} in {d} folder{s}", .{
        report.roots.len,                          plural(report.roots.len),
        types.formatBytes(total_bytes, &size_buf), report.build_dirs.len,
        plural(report.build_dirs.len),
    });
    if (report.duplicate_sets.len > 0) {
        try out.print(", {s} of it in identical copies", .{types.formatBytes(reclaimable, &size_buf)});
    }
    try out.writeAll("\n");

    for (report.roots, 0..) |r, ri| {
        try out.print("\n{s}", .{r.path});
        if (r.err) |e| {
            try out.print(": not scanned ({s})\n", .{e});
            continue;
        }
        try out.print(": {s} in {d} build folder{s}", .{ types.formatBytes(r.bytes, &size_buf), r.build_dirs, plural(r.build_dirs) });
        if (r.unreadable > 0) try out.print(", {d} unreadable entr{s}", .{ r.unreadable, if (r.unreadable == 1) "y" else "ies" });
        try out.writeAll("\n");
        if (r.build_dirs == 0) continue;
        try out.print("  {s:>10}  {s:>8}  {s:>6}  {s:<14}  {s}\n", .{ "on disk", "files", "newest", "kind", "path" });
        var listed: usize = 0;
        var rest_count: u64 = 0;
        var rest_bytes: u64 = 0;
        for (report.build_dirs) |b| {
            if (b.root != ri) continue;
            if (listed == text_rows_per_root) {
                rest_count += 1;
                rest_bytes += b.bytes;
                continue;
            }
            listed += 1;
            const newest = if (b.newest_mtime) |m| formatAge(&age_buf, now - m) else "-";
            try out.print("  {s:>10}  {d:>8}  {s:>6}  {s:<14}  {s}", .{ types.formatBytes(b.bytes, &size_buf), b.files, newest, b.kind, b.path });
            switch (b.rule) {
                .name, .beside_manifest => {},
                .cachedir_tag => try out.writeAll("  [CACHEDIR.TAG]"),
                .zig_cache => try out.writeAll("  [Zig cache]"),
                .xcode_derived_data => try out.writeAll("  [Xcode derived data]"),
            }
            if (b.duplicate_set) |d| try out.print("  [copy, set {d}]", .{d + 1});
            if (b.cache) try out.writeAll("  [cache: --trash leaves it]");
            if (!b.complete) try out.writeAll("  [partly unreadable]");
            try out.writeAll("\n");
        }
        if (rest_count > 0) try out.print("  {s:>10}  in {d} smaller folder{s} (all of them are in --json)\n", .{ types.formatBytes(rest_bytes, &size_buf), rest_count, plural(rest_count) });
    }

    if (report.duplicate_sets.len > 0) {
        try out.writeAll("\nIdentical build folders (same content)\n");
        for (report.duplicate_sets, 0..) |s, k| {
            try out.print("  set {d}: {d} copies of {s}, {s} each; keeping one frees {s}\n", .{
                k + 1,                                        s.members.len,
                s.kind,                                       types.formatBytes(s.bytes_each, &size_buf),
                types.formatBytes(s.reclaimable, &size_buf2),
            });
            for (s.members) |i| try out.print("      {s}\n", .{report.build_dirs[i].path});
        }
    }

    if (report.projects.len > 0) try writeProjects(report, out);

    try out.writeAll("\n");
    if (report.trash) |t| {
        if (report.deleted) {
            try out.print("Deleted permanently: {s} in {d} folder{s}\n", .{ types.formatBytes(t.bytes_moved, &size_buf), t.moved.len, plural(t.moved.len) });
            for (t.moved) |m| try out.print("  {s:>10}  {s}\n", .{ types.formatBytes(m.bytes, &size_buf), m.path });
        } else {
            try out.print("Moved to the Trash: {s} in {d} folder{s}\n", .{ types.formatBytes(t.bytes_moved, &size_buf), t.moved.len, plural(t.moved.len) });
            for (t.moved) |m| try out.print("  {s:>10}  {s}\n              now {s}\n", .{ types.formatBytes(m.bytes, &size_buf), m.path, m.trashed_as orelse "in the Trash" });
        }
        if (t.skipped.len > 0) {
            try out.print("Left in place: {d} folder{s}\n", .{ t.skipped.len, plural(t.skipped.len) });
            for (t.skipped) |s| try out.print("  {s:>10}  {s}\n              {s}\n", .{ types.formatBytes(s.bytes, &size_buf), s.path, s.reason });
        }
    } else {
        const eligible = report.eligibleBytes();
        var older_buf: [16]u8 = undefined;
        try out.print("With --trash: {s} in {d} folder{s} would go to the Trash (nothing in them changed for {s})\n", .{
            types.formatBytes(eligible.bytes, &size_buf), eligible.count, plural(eligible.count), formatAge(&older_buf, report.older_s),
        });
        try writeRefusals(report, out);
    }
}

const ProjectGroup = enum { unique_in_git, not_vouched, held_elsewhere, no_git };

fn groupOf(p: *const Project) ProjectGroup {
    const f = p.facts orelse return .no_git;
    if (f.verdict == .main_has_everything) return .held_elsewhere;
    if (f.checkout == null and f.err == null) return .not_vouched;
    return .unique_in_git;
}

/// Projects in three groups: unique work git can see (in full), copies
/// nothing vouches for (a line each), copies held elsewhere (a line each).
fn writeProjects(report: *const Report, out: *Io.Writer) !void {
    var size_buf: [32]u8 = undefined;
    var counts: [std.meta.fieldNames(ProjectGroup).len]usize = @splat(0);
    for (report.projects) |*p| counts[@backingInt(groupOf(p))] += 1;
    const unique = counts[@backingInt(ProjectGroup.unique_in_git)] + counts[@backingInt(ProjectGroup.not_vouched)];
    try out.print("\nProjects: {d}, {d} with work found nowhere else\n", .{ report.projects.len, unique });

    const titles = [_][]const u8{
        "has_unique_work: git sees work on no remote and in no main checkout, or cannot tell",
        "has_unique_work: nothing vouches for them (not in a git repository)",
        "main_has_everything: committed, pushed or in a main checkout",
        "no verdict: git is not available",
    };
    for (titles, 0..) |title, g| {
        if (counts[g] == 0) continue;
        try out.print("\n  {s} ({d})\n", .{ title, counts[g] });
        for (report.projects) |*p| {
            if (@backingInt(groupOf(p)) != g) continue;
            try out.print("    {s}", .{p.path});
            if (p.build_dirs > 0) try out.print("  (build output {s})", .{types.formatBytes(p.build_bytes, &size_buf)});
            try out.writeAll("\n");
            const f = p.facts orelse continue;
            if (f.checkout) |c| {
                try out.print("        {s}", .{c.origin orelse "no origin"});
                if (c.branch) |br| try out.print(", branch {s}", .{br}) else try out.writeAll(", detached");
                if (c.head) |h| try out.print(" @ {s}", .{h[0..@min(h.len, 12)]});
                if (!std.mem.eql(u8, c.toplevel, p.path)) try out.print(", checkout {s}", .{c.toplevel});
                if (c.is_main_checkout) try out.writeAll(" (a main checkout)");
                try out.writeAll("\n");
                if (c.linked_worktree) try out.print("        worktree of {s}\n", .{c.main_repository orelse "?"});
                for (c.main_checkouts) |m| try out.print("        main checkout {s}\n", .{m});
            }
            if (g == @backingInt(ProjectGroup.not_vouched)) {
                if (f.ignored_by) |by| try out.print("        ignored by the repository at {s}\n", .{by});
                continue;
            }
            for (f.reasons) |r| try out.print("        why: {s}\n", .{r});
        }
    }
}

/// Why the other build folders would stay, grouped by reason.
fn writeRefusals(report: *const Report, out: *Io.Writer) !void {
    var size_buf: [32]u8 = undefined;
    var seen: [32][]const u8 = undefined;
    var n_seen: usize = 0;
    for (report.build_dirs) |b| {
        const reason = b.trash.refusal orelse continue;
        const known = for (seen[0..n_seen]) |s| {
            if (std.mem.eql(u8, s, reason)) break true;
        } else false;
        if (known) continue;
        if (n_seen < seen.len) {
            seen[n_seen] = reason;
            n_seen += 1;
        }
        var count: u64 = 0;
        var bytes: u64 = 0;
        for (report.build_dirs) |o| if (o.trash.refusal) |r| if (std.mem.eql(u8, r, reason)) {
            count += 1;
            bytes += o.bytes;
        };
        try out.print("  stays: {s} in {d} folder{s}: {s}\n", .{ types.formatBytes(bytes, &size_buf), count, plural(count), reason });
    }
}

fn plural(n: anytype) []const u8 {
    return if (n == 1) "" else "s";
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
const Scratch = @import("testing_scratch.zig").Scratch;

test "ages on the command line" {
    try testing.expectEqual(@as(?i64, 86400), parseAge("24h"));
    try testing.expectEqual(@as(?i64, 90), parseAge("90s"));
    try testing.expectEqual(@as(?i64, 1800), parseAge("30m"));
    try testing.expectEqual(@as(?i64, 3 * 86400), parseAge("3d"));
    try testing.expectEqual(@as(?i64, 14 * 86400), parseAge("2w"));
    try testing.expectEqual(@as(?i64, 600), parseAge("600"));
    try testing.expect(parseAge("") == null);
    try testing.expect(parseAge("h") == null);
    try testing.expect(parseAge("-1h") == null);
    try testing.expect(parseAge("1y") == null);
}

test "preorder puts a folder's contents directly after it" {
    try testing.expect(preorderLess("/a/b", "/a/b/c"));
    try testing.expect(preorderLess("/a/b/c", "/a/b-c"));
    try testing.expect(!preorderLess("/a/b-c", "/a/b/c"));
}

test "the core's protection, by real path: a temp area lends nothing the disk does not show" {
    // Not on disk: nothing says it is build output, so /private keeps it.
    try testing.expect(protectedByCore(null, "/private/tmp/zdedupe-nonexistent/x/node_modules"));
    try testing.expect(protectedByCore(null, "/usr/local/lib/node_modules"));
    try testing.expect(protectedByCore(null, "/srv/a/.git/x/node_modules"));
    try testing.expect(!protectedByCore(null, "/srv/scratch/app/node_modules"));
}

/// A tree of scratch copies with every kind of build output, built under
/// `scratch`. Protection for the fixture: only `<fixture>/protected` and
/// version-control stores, through protect.zig with the fixture standing in
/// for a folder outside every system root.
const Fixture = struct {
    scratch: Scratch,
    real: []const u8,

    fn init(arena: Allocator, label: []const u8) !Fixture {
        const scratch = try Scratch.init(testing.allocator, label);
        return .{ .scratch = scratch, .real = gitinfo.realPath(arena, scratch.path).? };
    }

    /// In the operating system's temporary folder: a temp area.
    fn initTemp(arena: Allocator, label: []const u8) !Fixture {
        const scratch = try Scratch.initTemp(testing.allocator, label);
        return .{ .scratch = scratch, .real = gitinfo.realPath(arena, scratch.path).? };
    }

    fn deinit(self: *Fixture) void {
        self.scratch.deinit();
    }

    fn path(self: *const Fixture, arena: Allocator, rel: []const u8) []const u8 {
        return std.fmt.allocPrint(arena, "{s}/{s}", .{ self.real, rel }) catch unreachable;
    }

    fn guard(ctx: ?*const anyopaque, p: []const u8) bool {
        const self: *const Fixture = @ptrCast(@alignCast(ctx.?));
        if (!filters.isAtOrUnder(p, self.real)) return true;
        var buf: [4096]u8 = undefined;
        const moved = std.fmt.bufPrint(&buf, "/srv/fixture{s}", .{p[self.real.len..]}) catch return true;
        const user = [_][]const u8{"/srv/fixture/protected"};
        const protection: protect.Protection = .{ .user = &user };
        return protection.guardsFolder(moved);
    }

    /// Set every timestamp in the fixture to `seconds` ago... as far as the
    /// modification time goes; the status change time is the system's.
    fn ageTree(self: *const Fixture, arena: Allocator, rel: []const u8, mtime: i64) !void {
        const full = try arena.dupeSentinel(u8, self.path(arena, rel), 0);
        var times = [2]libc.timeval{ .{ .sec = mtime, .usec = 0 }, .{ .sec = mtime, .usec = 0 } };
        try testing.expectEqual(@as(c_int, 0), libc.utimes(full.ptr, &times));
    }
};

fn fakeTrash(arena: Allocator, path: []const u8, is_dir: bool) trash_mod.Outcome {
    _ = is_dir;
    // Into a sibling folder named like the Trash, on the same filesystem.
    const parent = filters.parentDir(path) orelse return .{ .failed = "no parent" };
    const dest = std.fmt.allocPrintSentinel(arena, "{s}/.fake-trash-{s}", .{ parent, filters.baseName(path) }, 0) catch return .{ .failed = "oom" };
    const src = arena.dupeSentinel(u8, path, 0) catch return .{ .failed = "oom" };
    if (libc.rename(src.ptr, dest.ptr) != 0) return .{ .failed = "rename failed" };
    return .{ .moved = dest[0..dest.len] };
}

fn buildFixture(f: *Fixture) !void {
    const s = &f.scratch;
    // Two scratch copies of one app with the same node_modules, and a third
    // whose node_modules differs by one byte.
    for ([_][]const u8{ "copy-a", "copy-b", "copy-c" }) |copy| {
        var buf: [256]u8 = undefined;
        try s.makeDir(copy);
        try s.writeFile(try std.fmt.bufPrint(&buf, "{s}/package.json", .{copy}), "{\"name\":\"app\"}");
        try s.makeDir(try std.fmt.bufPrint(&buf, "{s}/node_modules", .{copy}));
        try s.makeDir(try std.fmt.bufPrint(&buf, "{s}/node_modules/left-pad", .{copy}));
        const body = if (std.mem.eql(u8, copy, "copy-c")) "module.exports = 2;\n" else "module.exports = 1;\n";
        try s.writeFile(try std.fmt.bufPrint(&buf, "{s}/node_modules/left-pad/index.js", .{copy}), body);
        try s.writeFile(try std.fmt.bufPrint(&buf, "{s}/node_modules/left-pad/package.json", .{copy}), "{\"name\":\"left-pad\"}");
        // Build output inside build output is not a finding of its own.
        try s.makeDir(try std.fmt.bufPrint(&buf, "{s}/node_modules/left-pad/node_modules", .{copy}));
        try s.writeFile(try std.fmt.bufPrint(&buf, "{s}/node_modules/left-pad/node_modules/x.js", .{copy}), "x");
    }
    // `target` counts beside Cargo.toml, and not beside nothing.
    try s.makeDir("rusty");
    try s.writeFile("rusty/Cargo.toml", "[package]\nname = \"r\"\n");
    try s.makeDir("rusty/target");
    try s.writeFile("rusty/target/out.rlib", "rlib bytes");
    try s.makeDir("rusty/target/zig-out");
    try s.writeFile("rusty/target/zig-out/inner", "inside target");
    try s.makeDir("photos");
    try s.makeDir("photos/target");
    try s.writeFile("photos/target/shot.jpg", "jpeg");
    // Tagged folders by any name: Cargo builds (`.rustc_info.json` beside the
    // tag) are build output, a tag alone is a cache of downloads. A file
    // merely named CACHEDIR.TAG is not a tag.
    try s.makeDir("tool");
    try s.makeDir("tool/scratchpad-cache");
    try s.writeFile("tool/scratchpad-cache/CACHEDIR.TAG", fast_walker.cache_dir_signature ++ "\n");
    try s.writeFile("tool/scratchpad-cache/.rustc_info.json", "{}");
    try s.writeFile("tool/scratchpad-cache/blob", "cached");
    try s.makeDir("tool/swapped-cache");
    try s.writeFile("tool/swapped-cache/CACHEDIR.TAG", fast_walker.cache_dir_signature ++ "\n");
    try s.writeFile("tool/swapped-cache/.rustc_info.json", "{}");
    try s.writeFile("tool/swapped-cache/blob", "cached too");
    try s.makeDir("tool/model-cache");
    try s.writeFile("tool/model-cache/CACHEDIR.TAG", fast_walker.cache_dir_signature ++ "\n# created by huggingface_hub.\n");
    try s.writeFile("tool/model-cache/model.safetensors", "weights");
    try s.makeDir("tool/notes");
    try s.writeFile("tool/notes/CACHEDIR.TAG", "");
    try s.writeFile("tool/notes/todo.txt", "keep me");
    // Protected, and a link that only looks like build output.
    try s.makeDir("protected");
    try s.makeDir("protected/zig-out");
    try s.writeFile("protected/zig-out/bin", "built");
    try s.makeDir("linked");
    try s.symLink("../copy-a/node_modules", "linked/node_modules");
}

fn find(report: *const Report, f: *const Fixture, arena: Allocator, rel: []const u8) ?*const BuildDir {
    const want = f.path(arena, rel);
    for (report.build_dirs) |*b| if (std.mem.eql(u8, b.path, want)) return b;
    return null;
}

test "clean finds build output by the core's rule, and copies of it by content" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f = try Fixture.init(a, "clean-find");
    defer f.deinit();
    try buildFixture(&f);

    var report = try scan(testing.allocator, testing.io, .{
        .roots = &.{f.real},
        .main_roots = &.{f.path(a, "no-main-roots")},
        .guard_fn = Fixture.guard,
        .guard_ctx = &f,
        .git_exe = "/nonexistent/zdedupe/git",
    });
    defer report.deinit();

    try testing.expect(find(&report, &f, a, "copy-a/node_modules") != null);
    try testing.expect(find(&report, &f, a, "copy-b/node_modules") != null);
    try testing.expect(find(&report, &f, a, "copy-c/node_modules") != null);
    try testing.expect(find(&report, &f, a, "copy-a/node_modules/left-pad/node_modules") == null);
    const target = find(&report, &f, a, "rusty/target").?;
    try testing.expectEqual(Rule.beside_manifest, target.rule);
    try testing.expect(find(&report, &f, a, "rusty/target/zig-out") == null);
    try testing.expectEqual(@as(u64, 2), target.files);
    try testing.expect(find(&report, &f, a, "photos/target") == null);
    const tagged = find(&report, &f, a, "tool/scratchpad-cache").?;
    try testing.expectEqual(Rule.cachedir_tag, tagged.rule);
    try testing.expect(!tagged.cache);
    const models = find(&report, &f, a, "tool/model-cache").?;
    try testing.expectEqual(Rule.cachedir_tag, models.rule);
    try testing.expect(models.cache);
    try testing.expect(!target.cache);
    try testing.expect(find(&report, &f, a, "tool/notes") == null);
    try testing.expect(find(&report, &f, a, "linked/node_modules") == null);
    try testing.expect(find(&report, &f, a, "protected/zig-out") != null);
    try testing.expectEqual(@as(usize, 8), report.build_dirs.len);

    // Measured: the nested node_modules counts toward its outer folder.
    const nm = find(&report, &f, a, "copy-a/node_modules").?;
    try testing.expectEqual(@as(u64, 3), nm.files);
    try testing.expect(nm.bytes > 0 and nm.complete);
    try testing.expect(nm.newest_mtime != null);
    try testing.expectEqualStrings(f.path(a, "copy-a"), report.projects[nm.project.?].path);
    try testing.expectEqualStrings(f.path(a, "rusty"), report.projects[target.project.?].path);
    try testing.expect(tagged.project == null);

    // a and b are one set; c differs by a byte and is in none.
    try testing.expectEqual(@as(usize, 1), report.duplicate_sets.len);
    const set = report.duplicate_sets[0];
    try testing.expectEqual(@as(usize, 2), set.members.len);
    try testing.expectEqualStrings(f.path(a, "copy-a/node_modules"), report.build_dirs[set.members[0]].path);
    try testing.expectEqualStrings(f.path(a, "copy-b/node_modules"), report.build_dirs[set.members[1]].path);
    try testing.expectEqualStrings("node_modules", set.kind);
    try testing.expect(find(&report, &f, a, "copy-c/node_modules").?.duplicate_set == null);

    // No git: projects carry no verdict, and say so.
    try testing.expect(report.git_version == null);
    for (report.projects) |p| try testing.expect(p.facts == null);

    // Both outputs render; the JSON parses and says what it is.
    var text: Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try writeText(&report, &text.writer);
    try testing.expect(std.mem.indexOf(u8, text.writer.buffered(), "Identical build folders") != null);
    var json: Io.Writer.Allocating = .init(testing.allocator);
    defer json.deinit();
    try writeJson(testing.allocator, &report, &json.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json.writer.buffered(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings(schema_version, parsed.value.object.get("schema").?.string);
    try testing.expectEqual(@as(usize, 8), parsed.value.object.get("build_dirs").?.array.items.len);
}

test "checking build folders counts them, gives the same ages on any number of threads, and stops when cancelled" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f = try Fixture.init(a, "clean-checking");
    defer f.deinit();
    try buildFixture(&f);

    var monitor: types.Monitor = .{};
    var opts: Options = .{
        .roots = &.{f.real},
        .main_roots = &.{f.path(a, "no-main-roots")},
        .guard_fn = Fixture.guard,
        .guard_ctx = &f,
        .git_exe = "/nonexistent/zdedupe/git",
        .threads = 1,
        .monitor = &monitor,
    };
    var one = try scan(testing.allocator, testing.io, opts);
    defer one.deinit();
    try testing.expectEqual(@backingInt(types.Monitor.Phase.checking), monitor.phase.load(.acquire));
    try testing.expectEqual(@as(u64, 8), monitor.total.load(.acquire));
    try testing.expectEqual(@as(u64, 8), monitor.done.load(.acquire));
    try testing.expectEqual(@as(u64, 0), monitor.stalledNs());

    opts.threads = 6;
    var six = try scan(testing.allocator, testing.io, opts);
    defer six.deinit();
    try testing.expectEqual(one.build_dirs.len, six.build_dirs.len);
    for (one.build_dirs) |b| {
        const same = for (six.build_dirs) |s| {
            if (std.mem.eql(u8, b.path, s.path)) break s;
        } else return error.FolderMissing;
        try testing.expect(b.trash.newest_change != null);
        try testing.expectEqual(b.trash.newest_change, same.trash.newest_change);
        try testing.expectEqual(b.trash.eligible, same.trash.eligible);
    }

    monitor.cancel();
    const b = &one.build_dirs[0];
    try testing.expect(newestChange(a, b.path, b.dev, b.ino, &monitor).problem != null);
    try testing.expectError(error.Cancelled, checkFolders(testing.allocator, opts, 0, one.build_dirs));
}

test "clean --trash moves only old, unprotected build output under a root, rechecked just before" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f = try Fixture.init(a, "clean-trash");
    defer f.deinit();
    try buildFixture(&f);
    try f.scratch.makeDir(".git");
    try f.scratch.makeDir(".git/node_modules");
    try f.scratch.writeFile(".git/node_modules/x", "in the store");

    const day = std.time.s_per_day;
    // The status-change time is the system's: "now", as the fixture was
    // just written. Measure from a day and a minute ahead so all of it is old...
    const now = realtimeSeconds() + day + 60;
    const opts: Options = .{
        .roots = &.{f.real},
        .main_roots = &.{f.path(a, "no-main-roots")},
        .guard_fn = Fixture.guard,
        .guard_ctx = &f,
        .git_exe = "/nonexistent/zdedupe/git",
        .trash_fn = fakeTrash,
        .now = now,
    };
    var report = try scan(testing.allocator, testing.io, opts);
    defer report.deinit();

    // ...except one folder, touched to look fresh: a modification time in
    // the future of `now` stands for a build that just wrote.
    try f.ageTree(a, "copy-c/node_modules/left-pad/index.js", now);
    // Between the scan and the move, one folder becomes a link and one
    // loses its manifest.
    const b_nm = try a.dupeSentinel(u8, f.path(a, "copy-b/node_modules"), 0);
    const b_moved = try a.dupeSentinel(u8, f.path(a, "copy-b/elsewhere"), 0);
    try testing.expectEqual(@as(c_int, 0), libc.rename(b_nm.ptr, b_moved.ptr));
    try f.scratch.symLink("elsewhere", "copy-b/node_modules");
    const cargo = try a.dupeSentinel(u8, f.path(a, "rusty/Cargo.toml"), 0);
    try testing.expectEqual(@as(c_int, 0), libc.unlink(cargo.ptr));
    // And one is replaced by another folder of the same name and rule.
    const swapped = try a.dupeSentinel(u8, f.path(a, "tool/swapped-cache"), 0);
    const swapped_away = try a.dupeSentinel(u8, f.path(a, "tool/swapped-away"), 0);
    try testing.expectEqual(@as(c_int, 0), libc.rename(swapped.ptr, swapped_away.ptr));
    try f.scratch.makeDir("tool/swapped-cache");
    try f.scratch.writeFile("tool/swapped-cache/CACHEDIR.TAG", fast_walker.cache_dir_signature ++ "\n");

    try trashEligible(testing.allocator, &report, opts);
    const t = report.trash.?;

    var moved: std.StringHashMapUnmanaged(void) = .empty;
    for (t.moved) |m| try moved.put(a, m.path, {});
    try testing.expect(moved.contains(f.path(a, "copy-a/node_modules")));
    try testing.expect(moved.contains(f.path(a, "tool/scratchpad-cache")));
    try testing.expectEqual(@as(usize, 2), t.moved.len);
    try testing.expect(!try f.scratch.exists("copy-a/node_modules"));
    try testing.expect(try f.scratch.exists("copy-a/.fake-trash-node_modules/left-pad/index.js"));

    var skipped: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (t.skipped) |s| try skipped.put(a, s.path, s.reason);
    try testing.expect(std.mem.indexOf(u8, skipped.get(f.path(a, "protected/zig-out")).?, "protected") != null);
    try testing.expect(std.mem.indexOf(u8, skipped.get(f.path(a, "copy-b/node_modules")).?, "link") != null);
    try testing.expect(std.mem.indexOf(u8, skipped.get(f.path(a, "rusty/target")).?, "manifest") != null);
    try testing.expect(std.mem.indexOf(u8, skipped.get(f.path(a, "copy-c/node_modules")).?, "recently") != null);
    try testing.expect(std.mem.indexOf(u8, skipped.get(f.path(a, "tool/swapped-cache")).?, "replaced") != null);
    // A cache stays unless asked for.
    try testing.expect(std.mem.indexOf(u8, skipped.get(f.path(a, "tool/model-cache")).?, "cache") != null);
    try testing.expect(try f.scratch.exists("tool/model-cache/model.safetensors"));
    try testing.expect(try f.scratch.exists("tool/swapped-cache/CACHEDIR.TAG"));
    try testing.expect(try f.scratch.exists("tool/swapped-away/blob"));
    // Never a store, never a link, never anything that is not build output.
    try testing.expect(try f.scratch.exists(".git/node_modules/x"));
    try testing.expect(try f.scratch.exists("copy-b/elsewhere/left-pad/index.js"));
    try testing.expect(try f.scratch.exists("photos/target/shot.jpg"));
    try testing.expect(try f.scratch.exists("tool/notes/todo.txt"));
    try testing.expect(try f.scratch.exists("copy-a/package.json"));
}

fn holdsCopyAOrCannotTell(a: Allocator, path: []const u8) inuse.Answer {
    _ = a;
    if (std.mem.endsWith(u8, path, "copy-a/node_modules")) return .{ .held = .{ .pid = 4242, .command = "vite" } };
    if (std.mem.endsWith(u8, path, "tool/scratchpad-cache")) return .unknown;
    return .free;
}

/// A host's Trash for the tests: renames each item to `.host-trash-<name>`
/// beside it and counts the calls.
const TestHostTrash = struct {
    calls: usize = 0,

    fn call(user: ?*anyopaque, paths: [*]const [*:0]const u8, count: usize, err_out: [*]u8, err_cap: usize) callconv(.c) c_int {
        _ = err_out;
        _ = err_cap;
        const self: *TestHostTrash = @ptrCast(@alignCast(user.?));
        self.calls += 1;
        var buf: [4096]u8 = undefined;
        for (paths[0..count]) |p| {
            const path = std.mem.span(p);
            const parent = filters.parentDir(path) orelse return 1;
            const dest = std.fmt.bufPrintSentinel(&buf, "{s}/.host-trash-{s}", .{ parent, filters.baseName(path) }, 0) catch return 1;
            if (libc.rename(p, dest.ptr) != 0) return 1;
        }
        return 0;
    }
};

test "clean moves only the chosen build folders, through a host's Trash" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f = try Fixture.init(a, "clean-chosen");
    defer f.deinit();
    try buildFixture(&f);

    var host: TestHostTrash = .{};
    var monitor: types.Monitor = .{};
    var opts: Options = .{
        .roots = &.{f.real},
        .main_roots = &.{f.path(a, "no-main-roots")},
        .guard_fn = Fixture.guard,
        .guard_ctx = &f,
        .git_exe = "/nonexistent/zdedupe/git",
        .host_trash = .{ .call = TestHostTrash.call, .user = &host },
        .now = realtimeSeconds() + std.time.s_per_day + 60,
    };
    var report = try scan(testing.allocator, testing.io, opts);
    defer report.deinit();
    opts.monitor = &monitor;

    const chosen = [_][]const u8{
        f.path(a, "copy-a/node_modules"),
        f.path(a, "copy-a/node_modules"), // twice: moved once
        f.path(a, "protected/zig-out"),
        f.path(a, "copy-a/package.json"), // not build output
    };
    try trashSelected(testing.allocator, &report, &chosen, opts);
    const t = report.trash.?;

    try testing.expectEqual(@as(usize, 1), t.moved.len);
    try testing.expectEqualStrings(f.path(a, "copy-a/node_modules"), t.moved[0].path);
    // Progress counted each distinct path once, moved or not, and the bytes moved.
    try testing.expectEqual(@as(u64, 3), monitor.total.load(.acquire));
    try testing.expectEqual(@as(u64, 3), monitor.done.load(.acquire));
    try testing.expectEqual(t.bytes_moved, monitor.bytes_done.load(.acquire));
    // The host's Trash does not say where; the core does not guess.
    try testing.expectEqual(@as(?[]const u8, null), t.moved[0].trashed_as);
    try testing.expectEqual(@as(usize, 1), host.calls);
    try testing.expect(try f.scratch.exists("copy-a/.host-trash-node_modules/left-pad/index.js"));
    // The report marks what went, and only that.
    for (report.build_dirs) |b| try testing.expectEqual(std.mem.eql(u8, b.path, chosen[0]), b.removed);

    var skipped: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (t.skipped) |item| try skipped.put(a, item.path, item.reason);
    try testing.expectEqual(@as(usize, 2), t.skipped.len);
    try testing.expect(std.mem.indexOf(u8, skipped.get(f.path(a, "protected/zig-out")).?, "protected") != null);
    try testing.expectEqualStrings("is not a build folder in these results", skipped.get(f.path(a, "copy-a/package.json")).?);
    // Eligible but not chosen: untouched, and not in the run.
    try testing.expect(try f.scratch.exists("tool/scratchpad-cache/CACHEDIR.TAG"));
    try testing.expect(try f.scratch.exists("copy-b/node_modules/left-pad/index.js"));
}

test "clean deletes the chosen build folders for good, with every check the Trash gets" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f = try Fixture.init(a, "clean-delete");
    defer f.deinit();
    try buildFixture(&f);
    // A link inside a build folder to something outside it: removed, never followed.
    try f.scratch.makeDir("outside");
    try f.scratch.writeFile("outside/keep.txt", "not build output");
    f.scratch.symLink("../../outside", "copy-a/node_modules/to-outside") catch {};

    var monitor: types.Monitor = .{};
    var opts: Options = .{
        .roots = &.{f.real},
        .main_roots = &.{f.path(a, "no-main-roots")},
        .guard_fn = Fixture.guard,
        .guard_ctx = &f,
        .git_exe = "/nonexistent/zdedupe/git",
        .now = realtimeSeconds() + std.time.s_per_day + 60,
    };
    var report = try scan(testing.allocator, testing.io, opts);
    defer report.deinit();
    opts.permanently = true;
    opts.monitor = &monitor;

    const chosen = [_][]const u8{
        f.path(a, "copy-a/node_modules"),
        f.path(a, "protected/zig-out"),
        f.path(a, "copy-a/package.json"), // not build output
    };
    try trashSelected(testing.allocator, &report, &chosen, opts);
    const t = report.trash.?;

    try testing.expectEqual(@as(usize, 1), t.moved.len);
    try testing.expectEqualStrings(f.path(a, "copy-a/node_modules"), t.moved[0].path);
    try testing.expectEqual(@as(?[]const u8, null), t.moved[0].trashed_as);
    try testing.expect(!try f.scratch.exists("copy-a/node_modules"));
    // Gone for good: nothing went where the fixture's Trash puts things.
    try testing.expect(!try f.scratch.exists("copy-a/.fake-trash-node_modules"));
    try testing.expect(try f.scratch.exists("outside/keep.txt"));
    try testing.expect(try f.scratch.exists("copy-a/package.json"));
    try testing.expect(try f.scratch.exists("protected/zig-out"));
    try testing.expectEqual(@as(usize, 2), t.skipped.len);
    try testing.expectEqual(t.bytes_moved, monitor.bytes_done.load(.acquire));
}

test "clean --trash leaves a folder a running process is using, and says which" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f = try Fixture.init(a, "clean-inuse");
    defer f.deinit();
    try buildFixture(&f);

    const opts: Options = .{
        .roots = &.{f.real},
        .main_roots = &.{f.path(a, "no-main-roots")},
        .guard_fn = Fixture.guard,
        .guard_ctx = &f,
        .git_exe = "/nonexistent/zdedupe/git",
        .trash_fn = fakeTrash,
        .holder_fn = holdsCopyAOrCannotTell,
        .now = realtimeSeconds() + std.time.s_per_day + 60,
    };
    var report = try run(testing.allocator, testing.io, opts, true);
    defer report.deinit();
    const t = report.trash.?;

    var skipped: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (t.skipped) |s| try skipped.put(a, s.path, s.reason);
    try testing.expectEqualStrings("in use by 4242 vite", skipped.get(f.path(a, "copy-a/node_modules")).?);
    try testing.expect(std.mem.indexOf(u8, skipped.get(f.path(a, "tool/scratchpad-cache")).?, "could not tell") != null);
    try testing.expect(try f.scratch.exists("copy-a/node_modules/left-pad/index.js"));
    try testing.expect(try f.scratch.exists("tool/scratchpad-cache/blob"));

    // A folder nothing is using still goes.
    var moved: std.StringHashMapUnmanaged(void) = .empty;
    for (t.moved) |m| try moved.put(a, m.path, {});
    try testing.expect(moved.contains(f.path(a, "copy-b/node_modules")));
    try testing.expect(!try f.scratch.exists("copy-b/node_modules"));
}

test "clean --older: a just-built folder stays, measured by status changes too" {
    // Windows has no status-change time to measure; its creation time stands
    // in, in the test below.
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f = try Fixture.init(a, "clean-older");
    defer f.deinit();
    // Three build folders whose files all carry modification times ten years
    // old, as an unpacker that restores them leaves them.
    const ten_years_ago = realtimeSeconds() - 10 * 365 * std.time.s_per_day;
    for ([_][]const u8{ "inner", "outer", "still" }) |name| {
        var buf: [128]u8 = undefined;
        try f.scratch.makeDir(name);
        try f.scratch.writeFile(try std.fmt.bufPrint(&buf, "{s}/build.zig", .{name}), "");
        try f.scratch.makeDir(try std.fmt.bufPrint(&buf, "{s}/zig-out", .{name}));
        try f.scratch.makeDir(try std.fmt.bufPrint(&buf, "{s}/zig-out/bin", .{name}));
        try f.scratch.writeFile(try std.fmt.bufPrint(&buf, "{s}/zig-out/bin/app", .{name}), "built");
        try f.ageTree(a, try std.fmt.bufPrint(&buf, "{s}/zig-out/bin/app", .{name}), ten_years_ago);
        try f.ageTree(a, try std.fmt.bufPrint(&buf, "{s}/zig-out/bin", .{name}), ten_years_ago);
        try f.ageTree(a, try std.fmt.bufPrint(&buf, "{s}/zig-out", .{name}), ten_years_ago);
    }
    // Three seconds on, one folder has a file whose status just changed, and
    // one has only its own status changed; their modification times stay old.
    const pause: libc.timespec = .{ .sec = 3, .nsec = 0 };
    _ = libc.nanosleep(&pause, null);
    try f.ageTree(a, "inner/zig-out/bin/app", ten_years_ago);
    try f.ageTree(a, "outer/zig-out", ten_years_ago);

    var report = try run(testing.allocator, testing.io, .{
        .roots = &.{f.real},
        .main_roots = &.{f.path(a, "none")},
        .guard_fn = Fixture.guard,
        .guard_ctx = &f,
        .git_exe = "/nonexistent/zdedupe/git",
        .trash_fn = fakeTrash,
        .older_s = 2,
    }, true);
    defer report.deinit();
    for ([_][]const u8{ "inner/zig-out", "outer/zig-out" }) |rel| {
        const b = find(&report, &f, a, rel).?;
        try testing.expectEqual(ten_years_ago, b.newest_mtime.?);
        try testing.expect(!b.trash.eligible);
        try testing.expect(b.trash.newest_change.? > ten_years_ago);
    }
    try testing.expect(try f.scratch.exists("inner/zig-out/bin/app"));
    try testing.expect(try f.scratch.exists("outer/zig-out/bin/app"));
    // The untouched one is old by every measure, and goes.
    try testing.expect(find(&report, &f, a, "still/zig-out").?.trash.eligible);
    try testing.expectEqual(@as(usize, 1), report.trash.?.moved.len);
    try testing.expect(!try f.scratch.exists("still/zig-out"));
}

test "clean --older on Windows: a just-unpacked folder stays, measured by when its files were created" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const sys_windows = @import("sys_windows.zig");
    const FileTime = extern struct { low: u32, high: u32 };
    const SetFileTime = struct {
        extern "kernel32" fn SetFileTime(h: *anyopaque, created: ?*const FileTime, accessed: ?*const FileTime, written: ?*const FileTime) callconv(.winapi) i32;
    }.SetFileTime;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f = try Fixture.init(a, "clean-older-win");
    defer f.deinit();

    const ten_years_ago = realtimeSeconds() - 10 * 365 * std.time.s_per_day;
    for ([_][]const u8{ "fresh", "still" }) |name| {
        var buf: [128]u8 = undefined;
        try f.scratch.makeDir(name);
        try f.scratch.writeFile(try std.fmt.bufPrint(&buf, "{s}/build.zig", .{name}), "");
        try f.scratch.makeDir(try std.fmt.bufPrint(&buf, "{s}/zig-out", .{name}));
        try f.scratch.writeFile(try std.fmt.bufPrint(&buf, "{s}/zig-out/app.exe", .{name}), "built");
    }
    // still/: old by every measure (the shim's utimes moves creation back).
    try f.ageTree(a, "still/zig-out/app.exe", ten_years_ago);
    try f.ageTree(a, "still/zig-out", ten_years_ago);
    // fresh/: an unpacker restored the file's old modification time, but it
    // was created just now.
    const app = try a.dupeSentinel(u8, f.path(a, "fresh/zig-out/app.exe"), 0);
    const fd = libc.open(app.ptr, .{ .ACCMODE = .RDWR }, @as(libc.mode_t, 0));
    try testing.expect(fd >= 0);
    const ticks: u64 = @intCast(ten_years_ago * 10_000_000 + 116444736000000000);
    const old: FileTime = .{ .low = @truncate(ticks), .high = @truncate(ticks >> 32) };
    try testing.expect(SetFileTime(sys_windows.handleOf(fd).?, null, null, &old) != 0);
    _ = libc.close(fd);
    try f.ageTree(a, "fresh/zig-out", ten_years_ago);

    var report = try run(testing.allocator, testing.io, .{
        .roots = &.{f.real},
        .main_roots = &.{f.path(a, "none")},
        .guard_fn = Fixture.guard,
        .guard_ctx = &f,
        .git_exe = "/nonexistent/zdedupe/git",
        .trash_fn = fakeTrash,
        .holder_fn = nothingHolds,
        .older_s = 3600,
    }, true);
    defer report.deinit();
    const fresh = find(&report, &f, a, "fresh/zig-out").?;
    try testing.expectEqual(ten_years_ago, fresh.newest_mtime.?);
    try testing.expect(!fresh.trash.eligible);
    try testing.expect(fresh.trash.newest_change.? > realtimeSeconds() - 3600);
    try testing.expect(try f.scratch.exists("fresh/zig-out/app.exe"));
    try testing.expect(find(&report, &f, a, "still/zig-out").?.trash.eligible);
    try testing.expect(!try f.scratch.exists("still/zig-out"));
}

fn nothingHolds(arena: Allocator, path: []const u8) inuse.Answer {
    _ = arena;
    _ = path;
    return .free;
}

test "clean leaves a build folder it could not read completely" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    if (libc.geteuid() == 0) return error.SkipZigTest; // root reads everything
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f = try Fixture.init(a, "clean-unreadable");
    defer f.deinit();
    try f.scratch.makeDir("app");
    try f.scratch.writeFile("app/package.json", "{}");
    try f.scratch.makeDir("app/node_modules");
    try f.scratch.makeDir("app/node_modules/locked");
    try f.scratch.writeFile("app/node_modules/locked/x.js", "x");
    const locked = try a.dupeSentinel(u8, f.path(a, "app/node_modules/locked"), 0);
    try testing.expectEqual(@as(c_int, 0), libc.chmod(locked.ptr, 0));
    defer _ = libc.chmod(locked.ptr, 0o700);

    var report = try run(testing.allocator, testing.io, .{
        .roots = &.{f.real},
        .main_roots = &.{f.path(a, "none")},
        .guard_fn = Fixture.guard,
        .guard_ctx = &f,
        .git_exe = "/nonexistent/zdedupe/git",
        .trash_fn = fakeTrash,
        .now = realtimeSeconds() + 2 * std.time.s_per_day,
    }, true);
    defer report.deinit();
    const b = find(&report, &f, a, "app/node_modules").?;
    try testing.expect(!b.complete);
    try testing.expect(!b.trash.eligible);
    try testing.expectEqual(@as(usize, 0), report.trash.?.moved.len);
    try testing.expect(try f.scratch.exists("app/node_modules"));
}

test "clean recognises Zig caches and Xcode derived data by their layout, whatever they are called" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f = try Fixture.init(a, "clean-shapes");
    defer f.deinit();
    const s = &f.scratch;
    for ([_][]const u8{ "zcache7", "zcache7/h", "zcache7/o", "zcache7/o/abc", "zcache7/tmp", "zcache7/z" }) |d| try s.makeDir(d);
    try s.writeFile("zcache7/h/0123.txt", "manifest");
    try s.writeFile("zcache7/o/abc/libx.a", "archive");
    for ([_][]const u8{ "dd", "dd/Build", "dd/Logs", "dd/Index.noindex", "dd/ModuleCache.noindex", "dd/SourcePackages", "dd/SourcePackages/checkouts", "dd/SourcePackages/checkouts/Dep", "dd/SourcePackages/checkouts/Dep/.git" }) |d| try s.makeDir(d);
    try s.writeFile("dd/info.plist", "<plist/>");
    try s.writeFile("dd/SourcePackages/checkouts/Dep/Package.swift", "// swift");
    // Near misses: letters without tmp/, an app with Info.plist, Build and Logs.
    for ([_][]const u8{ "letters", "letters/h", "letters/o", "letters/z", "MyApp", "MyApp/Build", "MyApp/Logs" }) |d| try s.makeDir(d);
    try s.writeFile("letters/README", "abc");
    try s.writeFile("MyApp/Info.plist", "<plist/>");
    try s.writeFile("MyApp/Package.swift", "// swift");

    var report = try scan(testing.allocator, testing.io, .{
        .roots = &.{f.real},
        .main_roots = &.{f.path(a, "none")},
        .guard_fn = Fixture.guard,
        .guard_ctx = &f,
        .git_exe = "/nonexistent/zdedupe/git",
    });
    defer report.deinit();
    const zc = find(&report, &f, a, "zcache7").?;
    try testing.expectEqual(Rule.zig_cache, zc.rule);
    try testing.expectEqual(@as(u64, 2), zc.files);
    const dd = find(&report, &f, a, "dd").?;
    try testing.expectEqual(Rule.xcode_derived_data, dd.rule);
    try testing.expect(find(&report, &f, a, "letters") == null);
    try testing.expect(find(&report, &f, a, "MyApp") == null);
    try testing.expectEqual(@as(usize, 2), report.build_dirs.len);
    // The package manager's checkout inside derived data is part of it, not a project.
    for (report.projects) |p| {
        try testing.expect(!filters.isAtOrUnder(p.path, f.path(a, "dd")));
    }
    var saw_app = false;
    for (report.projects) |p| saw_app = saw_app or std.mem.eql(u8, p.path, f.path(a, "MyApp"));
    try testing.expect(saw_app);
}

test "clean with the core's protection: build output in a temp area may go, the rest of it stays" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // The scratch tree is in $TMPDIR, by its real path: on macOS
    // /private/var/folders/<a>/<b>/T, a temp area inside protected /private.
    var f = try Fixture.initTemp(a, "clean-temp");
    defer f.deinit();
    const s = &f.scratch;
    for ([_][]const u8{ "app", "app/node_modules", "app/node_modules/pkg", "app/src", "zc", "zc/h", "zc/o", "zc/tmp", "zc/z" }) |d| try s.makeDir(d);
    try s.writeFile("app/package.json", "{}");
    try s.writeFile("app/node_modules/pkg/index.js", "1");
    try s.writeFile("app/src/main.js", "2");
    try s.writeFile("zc/h/m.txt", "3");

    const darwin = comptime builtin.os.tag.isDarwin();
    if (darwin) try testing.expect(protect.tempAreaOf(null, f.real) != null);
    try testing.expect(!protectedByCore(null, f.path(a, "app/node_modules")));
    try testing.expect(!protectedByCore(null, f.path(a, "zc")));
    if (darwin) {
        // The rest of the temp area is as protected as ever.
        try testing.expect(protectedByCore(null, f.path(a, "app")));
        try testing.expect(protectedByCore(null, f.path(a, "app/src")));
        try testing.expect(protectedByCore(null, f.real));
    }

    var report = try run(testing.allocator, testing.io, .{
        .roots = &.{f.real},
        .main_roots = &.{f.path(a, "none")},
        .git_exe = "/nonexistent/zdedupe/git",
        .trash_fn = fakeTrash,
        .now = realtimeSeconds() + 2 * std.time.s_per_day,
    }, true);
    defer report.deinit();
    try testing.expectEqual(@as(usize, 2), report.trash.?.moved.len);
    try testing.expect(!try s.exists("app/node_modules"));
    try testing.expect(!try s.exists("zc"));
    try testing.expect(try s.exists("app/src/main.js"));
    try testing.expect(try s.exists("app/package.json"));
}

test "clean --trash never moves a build folder reached through a link" {
    // --trash and its age check are unsupported on Windows (newestChange).
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f = try Fixture.init(a, "clean-link-parent");
    defer f.deinit();
    // The root is `scan`; `elsewhere` lies outside it.
    for ([_][]const u8{ "scan", "scan/app", "scan/app/node_modules", "elsewhere", "elsewhere/node_modules" }) |d| try f.scratch.makeDir(d);
    try f.scratch.writeFile("scan/app/package.json", "{}");
    try f.scratch.writeFile("scan/app/node_modules/x.js", "x");
    try f.scratch.writeFile("elsewhere/node_modules/y.js", "y");
    const opts: Options = .{
        .roots = &.{f.path(a, "scan")},
        .main_roots = &.{f.path(a, "none")},
        .guard_fn = Fixture.guard,
        .guard_ctx = &f,
        .git_exe = "/nonexistent/zdedupe/git",
        .trash_fn = fakeTrash,
        .now = realtimeSeconds() + 2 * std.time.s_per_day,
    };
    var report = try scan(testing.allocator, testing.io, opts);
    defer report.deinit();
    try testing.expectEqual(@as(usize, 1), report.build_dirs.len);
    try testing.expect(find(&report, &f, a, "scan/app/node_modules").?.trash.eligible);
    // After the scan, app becomes a link to elsewhere, outside the root:
    // scan/app/node_modules is now elsewhere's.
    const app = try a.dupeSentinel(u8, f.path(a, "scan/app"), 0);
    const app_moved = try a.dupeSentinel(u8, f.path(a, "scan/app-moved"), 0);
    try testing.expectEqual(@as(c_int, 0), libc.rename(app.ptr, app_moved.ptr));
    try f.scratch.symLink(f.path(a, "elsewhere"), "scan/app");
    try trashEligible(testing.allocator, &report, opts);
    try testing.expectEqual(@as(usize, 0), report.trash.?.moved.len);
    try testing.expect(std.mem.indexOf(u8, report.trash.?.skipped[0].reason, "link") != null);
    try testing.expect(try f.scratch.exists("elsewhere/node_modules/y.js"));
    try testing.expect(try f.scratch.exists("scan/app-moved/node_modules/x.js"));
}

test "clean leaves a tagged Python virtual environment alone, and finds the build output inside it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f = try Fixture.init(a, "clean-venv");
    defer f.deinit();
    for ([_][]const u8{ "proj", "proj/.venv", "proj/.venv/lib", "proj/.venv/lib/pkg", "proj/.venv/lib/pkg/__pycache__", "proj/cache" }) |d| try f.scratch.makeDir(d);
    try f.scratch.writeFile("proj/pyproject.toml", "");
    try f.scratch.writeFile("proj/.venv/pyvenv.cfg", "home = /usr\n");
    try f.scratch.writeFile("proj/.venv/CACHEDIR.TAG", fast_walker.cache_dir_signature ++ "\n");
    try f.scratch.writeFile("proj/.venv/lib/pkg/mod.py", "x = 1\n");
    try f.scratch.writeFile("proj/.venv/lib/pkg/__pycache__/mod.pyc", "bytecode");
    // A tagged cache beside it is still build output.
    try f.scratch.writeFile("proj/cache/CACHEDIR.TAG", fast_walker.cache_dir_signature ++ "\n");
    try f.scratch.writeFile("proj/cache/blob", "cached");

    var report = try run(testing.allocator, testing.io, .{
        .roots = &.{f.real},
        .main_roots = &.{f.path(a, "none")},
        .guard_fn = Fixture.guard,
        .guard_ctx = &f,
        .git_exe = "/nonexistent/zdedupe/git",
        .trash_fn = fakeTrash,
        .now = realtimeSeconds() + 2 * std.time.s_per_day,
    }, true);
    defer report.deinit();
    try testing.expect(find(&report, &f, a, "proj/.venv") == null);
    try testing.expectEqual(Rule.cachedir_tag, find(&report, &f, a, "proj/cache").?.rule);
    try testing.expectEqual(Rule.name, find(&report, &f, a, "proj/.venv/lib/pkg/__pycache__").?.rule);
    try testing.expectEqual(@as(usize, 2), report.build_dirs.len);
    // Its own files stay; only the build output inside it may go.
    try testing.expect(try f.scratch.exists("proj/.venv/lib/pkg/mod.py"));
    try testing.expect(try f.scratch.exists("proj/.venv/pyvenv.cfg"));
}

test "clean never takes a root, and reports a root inside another once" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f = try Fixture.init(a, "clean-roots");
    defer f.deinit();
    try f.scratch.makeDir("node_modules");
    try f.scratch.makeDir("node_modules/zig-out");
    try f.scratch.writeFile("node_modules/zig-out/x", "1");
    try f.scratch.makeDir("crate");
    try f.scratch.writeFile("crate/Cargo.toml", "");
    try f.scratch.makeDir("crate/target");
    try f.scratch.writeFile("crate/target/y", "2");

    var report = try run(testing.allocator, testing.io, .{
        .roots = &.{ f.path(a, "node_modules"), f.path(a, "node_modules/zig-out"), "/nonexistent/zdedupe/root", f.path(a, "crate/target") },
        .main_roots = &.{f.path(a, "none")},
        .guard_fn = Fixture.guard,
        .guard_ctx = &f,
        .git_exe = "/nonexistent/zdedupe/git",
        .trash_fn = fakeTrash,
        .now = realtimeSeconds() + 2 * std.time.s_per_day,
    }, true);
    defer report.deinit();
    // The root named node_modules is the scope; zig-out inside it is a finding.
    try testing.expectEqual(@as(usize, 1), report.build_dirs.len);
    try testing.expectEqualStrings(f.path(a, "node_modules/zig-out"), report.build_dirs[0].path);
    try testing.expectEqualStrings("inside another root", report.roots[1].err.?);
    try testing.expectEqualStrings("cannot be read", report.roots[2].err.?);
    try testing.expect(try f.scratch.exists("node_modules"));
    try testing.expectEqual(@as(u64, 0), report.roots[3].build_dirs);
    try testing.expect(try f.scratch.exists("crate/target/y"));
}

test "clean finds an agent's worktrees under .claude, and SvelteKit adapter output, never .claude's keys" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f = try Fixture.init(a, "clean-agent-worktrees");
    defer f.deinit();
    const s = &f.scratch;
    try s.makeDir("repo");
    try s.writeFile("repo/package.json", "{}");
    try s.makeDir("repo/.claude");
    try s.writeFile("repo/.claude/.credentials.json", "key");
    try s.makeDir("repo/.claude/projects");
    try s.makeDir("repo/.claude/projects/node_modules");
    // An agent's worktree of a SvelteKit app: packages and adapter-node output.
    const wt = "repo/.claude/worktrees/agent-a1";
    try s.makeDir("repo/.claude/worktrees");
    try s.makeDir(wt);
    try s.writeFile(wt ++ "/package.json", "{}");
    try s.writeFile(wt ++ "/svelte.config.js", "export default {}");
    try s.makeDir(wt ++ "/node_modules");
    try s.writeFile(wt ++ "/node_modules/pkg.js", "1");
    try s.makeDir(wt ++ "/build");
    try s.makeDir(wt ++ "/build/client");
    try s.makeDir(wt ++ "/build/server");
    try s.writeFile(wt ++ "/build/handler.js", "2");
    // The same app's own build folder in a second checkout, laid out like no adapter's.
    try s.makeDir("app");
    try s.writeFile("app/package.json", "{}");
    try s.writeFile("app/svelte.config.ts", "export default {}");
    try s.makeDir("app/build");
    try s.writeFile("app/build/release.sh", "3");
    // A worktrees link elsewhere is not followed.
    try s.makeDir("other");
    try s.makeDir("other/.claude");
    try s.makeDir("elsewhere");
    try s.makeDir("elsewhere/node_modules");
    try s.symLink("../../elsewhere", "other/.claude/worktrees");

    var report = try run(testing.allocator, testing.io, .{
        .roots = &.{f.path(a, ".")},
        .main_roots = &.{f.path(a, "none")},
        .guard_fn = Fixture.guard,
        .guard_ctx = &f,
        .git_exe = "/nonexistent/zdedupe/git",
        .trash_fn = fakeTrash,
        .now = realtimeSeconds() + 2 * std.time.s_per_day,
    }, true);
    defer report.deinit();
    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    for (report.build_dirs) |b| try paths.append(a, b.path);
    const has = struct {
        fn contains(list: []const []const u8, want: []const u8) bool {
            for (list) |p| if (std.mem.eql(u8, p, want)) return true;
            return false;
        }
    }.contains;
    try testing.expect(has(paths.items, f.path(a, wt ++ "/node_modules")));
    try testing.expect(has(paths.items, f.path(a, wt ++ "/build")));
    try testing.expect(has(paths.items, f.path(a, "elsewhere/node_modules")));
    // Nothing else in .claude is walked, and the project's own build stays its own.
    try testing.expect(!has(paths.items, f.path(a, "repo/.claude/projects/node_modules")));
    try testing.expect(!has(paths.items, f.path(a, "app/build")));
    try testing.expectEqual(@as(usize, 3), report.build_dirs.len);
}

test "clean keeps a root the outer walk never reaches, and drops one it does" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f = try Fixture.init(a, "clean-nested-roots");
    defer f.deinit();
    const s = &f.scratch;
    try s.makeDir("repo");
    try s.makeDir("repo/.claude");
    try s.makeDir("repo/.claude/worktrees");
    try s.makeDir("repo/.claude/worktrees/w1");
    try s.writeFile("repo/.claude/worktrees/w1/package.json", "{}");
    try s.makeDir("repo/.claude/worktrees/w1/node_modules");
    try s.makeDir("keys");
    try s.makeDir("keys/.ssh");
    try s.makeDir("keys/.ssh/tool");
    try s.writeFile("keys/.ssh/tool/package.json", "{}");
    try s.makeDir("keys/.ssh/tool/node_modules");

    var report = try run(testing.allocator, testing.io, .{
        .roots = &.{ f.path(a, "."), f.path(a, "repo/.claude/worktrees"), f.path(a, "keys/.ssh/tool") },
        .main_roots = &.{f.path(a, "none")},
        .guard_fn = Fixture.guard,
        .guard_ctx = &f,
        .git_exe = "/nonexistent/zdedupe/git",
        .trash_fn = fakeTrash,
        .now = realtimeSeconds() + 2 * std.time.s_per_day,
    }, true);
    defer report.deinit();
    // The outer walk enters .claude/worktrees, so that root would report twice.
    try testing.expectEqualStrings("inside another root", report.roots[1].err.?);
    // It never enters .ssh: a root named inside it is scanned on its own.
    try testing.expect(report.roots[2].err == null);
    try testing.expectEqual(@as(usize, 2), report.build_dirs.len);
}

test "clean with git: verdicts for each checkout and the project of each build folder" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var starting: gitinfo.Mutex = .{};
    const git = gitinfo.Git.init(testing.allocator, testing.io, a, "git", &starting);
    if (!git.available()) return error.SkipZigTest;
    var f = try Fixture.init(a, "clean-git");
    defer f.deinit();

    const run_git = struct {
        fn call(al: Allocator, dir: []const u8, args: []const []const u8) !void {
            var argv: std.ArrayListUnmanaged([]const u8) = .empty;
            try argv.appendSlice(al, &.{
                "git", "-c",                       "user.name=t", "-c",                      "user.email=t@example.com", "-c", "commit.gpgsign=false",
                "-c",  "core.hooksPath=/dev/null", "-c",          "init.defaultBranch=main", "-C",                       dir,
            });
            try argv.appendSlice(al, args);
            const r = try std.process.run(testing.allocator, testing.io, .{ .argv = argv.items });
            testing.allocator.free(r.stdout);
            testing.allocator.free(r.stderr);
            if (r.term != .exited or r.term.exited != 0) return error.GitFixtureFailed;
        }
    }.call;
    try f.scratch.makeDir("scratch");
    try f.scratch.makeDir("scratch/repo");
    try run_git(a, f.path(a, "scratch/repo"), &.{ "init", "-q" });
    try f.scratch.writeFile("scratch/repo/.gitignore", "node_modules/\n.svelte-kit/\n");
    try f.scratch.writeFile("scratch/repo/package.json", "{}");
    try f.scratch.makeDir("scratch/repo/web");
    try f.scratch.writeFile("scratch/repo/web/package.json", "{}");
    try run_git(a, f.path(a, "scratch/repo"), &.{ "add", "." });
    try run_git(a, f.path(a, "scratch/repo"), &.{ "commit", "-q", "-m", "one" });
    try f.scratch.makeDir("scratch/repo/node_modules");
    try f.scratch.writeFile("scratch/repo/node_modules/a.js", "a");
    try f.scratch.makeDir("scratch/repo/web/.svelte-kit");
    try f.scratch.writeFile("scratch/repo/web/.svelte-kit/b.js", "b");

    var report = try scan(testing.allocator, testing.io, .{
        .roots = &.{f.path(a, "scratch")},
        .main_roots = &.{f.path(a, "none")},
        .guard_fn = Fixture.guard,
        .guard_ctx = &f,
    });
    defer report.deinit();
    try testing.expect(report.git_version != null);
    // The checkout, and the subproject that owns .svelte-kit.
    try testing.expectEqual(@as(usize, 2), report.projects.len);
    for (report.projects) |p| {
        const facts = p.facts.?;
        try testing.expectEqualStrings(f.path(a, "scratch/repo"), facts.checkout.?.toplevel);
        // Committed, but on no remote and in no main checkout.
        try testing.expectEqual(gitinfo.Verdict.has_unique_work, facts.verdict);
        try testing.expectEqual(@as(u64, 1), facts.checkout.?.unpushed_commits);
        try testing.expectEqual(@as(u64, 0), facts.checkout.?.uncommitted);
    }
    const kit = find(&report, &f, a, "scratch/repo/web/.svelte-kit").?;
    try testing.expectEqualStrings(f.path(a, "scratch/repo/web"), report.projects[kit.project.?].path);
}
