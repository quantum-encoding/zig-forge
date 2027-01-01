// `zigit add <pathspec...>`
//
// Stage one or more paths. Each argument is independently classified:
//
//   File (or symlink) → staged verbatim, BYPASSING the .gitignore
//                       ruleset. Real git refuses explicit-named
//                       ignored files without `-f`; zigit v1.1 picks
//                       the more permissive policy — if you typed the
//                       file name, you get the staging. The bypass is
//                       keyed on "explicit FILE argument," not "any
//                       explicit argument."
//   Directory         → filtered walk. Ignored files inside are
//                       skipped (directory expansion HONOURS the
//                       ruleset). If the directory itself is excluded
//                       by `.gitignore`, the walk emits nothing under
//                       it; we warn and exit 1, matching git's
//                       "paths are ignored" message.
//
// "." is a directory arg meaning "the whole work tree."
//
// Limitations recorded in docs/V1_1_SPEC.md:
//   * No `-f`/`--force` yet. v1.1 doesn't need it because explicit-
//     named ignored FILES are already added (it's only ignored
//     DIRECTORIES that need a future `-f` to escape the warn-exit).
//   * `zigit add` interprets every pathspec as work-tree-root-
//     relative. Both the classification phase (`work_root.statFile`)
//     and the staging phase (`work_root.openFile` — fixed in this
//     commit) agree on that base. Running from a subdirectory thus
//     behaves: `add .` walks the WHOLE repo (not just the subdir,
//     as git would); `add foo.txt` from `src/` errors with
//     "pathspec did not match" because `foo.txt` is interpreted at
//     work-tree root. Matching git's cwd-relative pathspec semantics
//     is a follow-up — but the command no longer silently fails
//     mid-staging when the two phases disagreed about the path base.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const zigit = @import("zigit");

pub fn run(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    if (args.len == 0) return error.MissingFileArgument;

    var repo = try zigit.Repository.discover(allocator, io);
    defer repo.deinit();

    var work_root = try openWorkRoot(io, &repo);
    defer work_root.close(io);

    // Load .git/info/exclude bytes (optional). core.excludesFile
    // resolution is a follow-up — same TODO as status.zig.
    const info_exclude_bytes_opt = repo.git_dir.readFileAlloc(io, "info/exclude", allocator, .unlimited) catch |err| switch (err) {
        error.FileNotFound, error.IsDir => null,
        else => |e| return e,
    };
    defer if (info_exclude_bytes_opt) |b| allocator.free(b);

    var rs = try zigit.ignore.load(allocator, io, work_root, .{
        .info_exclude_bytes = info_exclude_bytes_opt orelse "",
    });
    defer rs.deinit();

    var index = try zigit.Index.load(allocator, io, repo.git_dir);
    defer index.deinit();

    // Classify each arg.
    var explicit_files: std.ArrayListUnmanaged([]const u8) = .empty;
    defer explicit_files.deinit(allocator);
    var dir_prefixes: std.ArrayListUnmanaged([]const u8) = .empty;
    defer dir_prefixes.deinit(allocator);
    var ignored_dirs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer ignored_dirs.deinit(allocator);
    var missing_paths: std.ArrayListUnmanaged([]const u8) = .empty;
    defer missing_paths.deinit(allocator);

    for (args) |raw_arg| {
        const norm = normalizeArg(raw_arg);

        // Stat to determine kind. For "." (which normalizes to ""),
        // we represent it explicitly as the empty-prefix walk over
        // the whole work tree.
        if (norm.len == 0) {
            try dir_prefixes.append(allocator, "");
            continue;
        }

        const stat = work_root.statFile(io, norm, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                // A tracked path that is gone is staged as deleted.
                if (tracks(&index, norm)) try dir_prefixes.append(allocator, norm) else try missing_paths.append(allocator, raw_arg);
                continue;
            },
            else => return err,
        };

        switch (stat.kind) {
            .file, .sym_link => {
                // Explicit file argument — bypass the ruleset.
                try explicit_files.append(allocator, norm);
            },
            .directory => {
                if (rs.isIgnoredDir(norm)) {
                    try ignored_dirs.append(allocator, norm);
                } else {
                    try dir_prefixes.append(allocator, norm);
                }
            },
            else => {
                // Block device / socket / etc. — refuse with a clear
                // pathspec-style message; behave like missing.
                try missing_paths.append(allocator, raw_arg);
            },
        }
    }

    // Emit pathspec-not-found errors first (matches git's order).
    if (missing_paths.items.len > 0) {
        var buf: [Dir.max_path_bytes + 64]u8 = undefined;
        for (missing_paths.items) |p| {
            const msg = std.fmt.bufPrint(&buf, "fatal: pathspec '{s}' did not match any files\n", .{p}) catch continue;
            File.stderr().writeStreamingAll(io, msg) catch {};
        }
        return error.PathspecNotFound;
    }

    // Collect every path to stage. Order: explicit files first (in
    // arg order), then sorted directory expansion.
    //
    // `seen` is a dedupe set across both phases. The map's keys come
    // from TWO different owners on purpose:
    //   * Explicit-file phase inserts `p` directly, where `p` points
    //     into the caller-owned `args` slice (via `normalizeArg`).
    //     That slice outlives the entire command.
    //   * Walk phase repoints the key at the freshly-appended
    //     `to_stage` element (a heap copy of the walk's transient
    //     `w_entry.path`). The walk listing is freed after the loop,
    //     so the original key would dangle; the repoint moves the
    //     key into `to_stage`'s lifetime.
    // Both sources outlive `seen.deinit(allocator)`. If a future
    // refactor changes when `to_stage` is freed, the walk-phase
    // keys would dangle — the comment above is the tripwire.
    var to_stage: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (to_stage.items) |p| allocator.free(p);
        to_stage.deinit(allocator);
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);

    for (explicit_files.items) |p| {
        const gop = try seen.getOrPut(allocator, p);
        if (!gop.found_existing) try to_stage.append(allocator, try allocator.dupe(u8, p));
    }

    if (dir_prefixes.items.len > 0) {
        const listing = try zigit.workdir.walk(allocator, io, work_root, &rs);
        defer zigit.workdir.freeEntries(allocator, listing);
        for (listing) |w_entry| {
            if (!matchesAnyPrefix(w_entry.path, dir_prefixes.items)) continue;
            const gop = try seen.getOrPut(allocator, w_entry.path);
            if (gop.found_existing) continue;
            try to_stage.append(allocator, try allocator.dupe(u8, w_entry.path));
            // Repoint the key at the heap copy we just appended —
            // see the comment block above for why.
            gop.key_ptr.* = to_stage.items[to_stage.items.len - 1];
        }
    }

    // Warning for ignored directories (matches git's wording; the
    // "Use -f" hint stays even though we don't have -f yet — when
    // we add it the message will be accurate).
    if (ignored_dirs.items.len > 0) {
        try File.stderr().writeStreamingAll(io, "The following paths are ignored by one of your .gitignore files:\n");
        var buf: [Dir.max_path_bytes + 8]u8 = undefined;
        for (ignored_dirs.items) |p| {
            const msg = std.fmt.bufPrint(&buf, "{s}\n", .{p}) catch continue;
            File.stderr().writeStreamingAll(io, msg) catch {};
        }
        try File.stderr().writeStreamingAll(io, "hint: Use -f if you really want to add them.\n");
    }

    // Tracked files under the arguments that are gone from disk.
    var gone: std.ArrayListUnmanaged([]const u8) = .empty;
    defer gone.deinit(allocator);
    for (index.entries.items) |e| {
        if (e.mode == zigit.merge.trees.mode_module) continue;
        if (!matchesAnyPrefix(e.path, dir_prefixes.items) and !contains(dir_prefixes.items, e.path)) continue;
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        switch (try zigit.checkout.look(arena.allocator(), io, work_root, e.path)) {
            .nothing, .directory => try gone.append(allocator, e.path),
            .file, .other => {},
        }
    }

    // Stage everything.
    if (to_stage.items.len > 0 or gone.items.len > 0) {
        var store = repo.looseStore();
        for (gone.items) |p| _ = index.remove(p);
        for (to_stage.items) |p| {
            try addOne(allocator, io, work_root, &store, &index, p);
        }
        try index.save(io, repo.git_dir);
    }

    // Exit 1 when any directory arg was ignored. Matches git.
    if (ignored_dirs.items.len > 0) return error.PathsIgnored;
}

/// Stage every tracked file that is not as in the index, and every deletion of one.
pub fn stageTracked(allocator: std.mem.Allocator, io: Io, repo: *zigit.Repository, store: *zigit.LooseStore, index: *zigit.Index) !void {
    var work_root = try openWorkRoot(io, repo);
    defer work_root.close(io);
    const exec_bit = try zigit.checkout.execBit(allocator, io, repo.git_dir);
    var names: std.heap.ArenaAllocator = .init(allocator);
    defer names.deinit();
    var changed: std.ArrayListUnmanaged([]const u8) = .empty;
    var gone: std.ArrayListUnmanaged([]const u8) = .empty;
    for (index.entries.items) |e| {
        if (e.mode == zigit.merge.trees.mode_module) continue;
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const list = switch (try zigit.checkout.look(arena.allocator(), io, work_root, e.path)) {
            .file => |f| if (zigit.checkout.modeOnDisk(f.slot.mode, e.mode, exec_bit) == e.mode and f.slot.oid.eql(e.oid)) continue else &changed,
            .nothing, .directory => &gone,
            .other => continue,
        };
        try list.append(names.allocator(), try names.allocator().dupe(u8, e.path));
    }
    for (gone.items) |p| _ = index.remove(p);
    for (changed.items) |p| try addOne(allocator, io, work_root, store, index, p);
}

// ── Helpers ─────────────────────────────────────────────────────────

/// Strip a single trailing '/' (so "src/" and "src" hit the same
/// code path), and normalise "." to the empty string (which the
/// caller interprets as "walk the whole work tree").
fn normalizeArg(arg: []const u8) []const u8 {
    if (std.mem.eql(u8, arg, ".")) return "";
    if (arg.len > 0 and arg[arg.len - 1] == '/') return arg[0 .. arg.len - 1];
    return arg;
}

/// True when `path` falls under any of the supplied prefixes. An
/// empty prefix matches everything (the "." case). Strict ancestry
/// check — `foo` does NOT match prefix `fo`, only prefixes followed
/// by '/' (or the empty prefix) count.
fn matchesAnyPrefix(path: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |prefix| {
        if (prefix.len == 0) return true;
        if (path.len <= prefix.len) continue;
        if (!std.mem.startsWith(u8, path, prefix)) continue;
        if (path[prefix.len] != '/') continue;
        return true;
    }
    return false;
}

/// Whether the index has `path`, or files below it.
fn tracks(index: *const zigit.Index, path: []const u8) bool {
    for (index.entries.items) |e| if (std.mem.eql(u8, e.path, path) or matchesAnyPrefix(e.path, &.{path})) return true;
    return false;
}

fn contains(list: []const []const u8, path: []const u8) bool {
    for (list) |p| if (std.mem.eql(u8, p, path)) return true;
    return false;
}

fn openWorkRoot(io: Io, repo: *zigit.Repository) !Dir {
    const root_path = std.fs.path.dirname(repo.git_dir_path) orelse return error.NoWorkTree;
    return Dir.openDirAbsolute(io, root_path, .{ .iterate = true });
}

/// Read a file, blob-hash it, write into the loose store, upsert an
/// index entry. Diverges from update_index.zig:addOne in one
/// load-bearing way: the classification phase resolves arguments via
/// `work_root.statFile` (work-tree-relative), and the directory walk
/// emits work-tree-relative paths. The staging phase MUST agree —
/// resolving via `Dir.cwd()` would silently fail (or, worse, stage
/// the wrong file) when the user runs from a subdir. This function
/// takes the same `work_root` handle the rest of the command uses.
fn addOne(
    allocator: std.mem.Allocator,
    io: Io,
    work_root: Dir,
    store: *zigit.LooseStore,
    index: *zigit.Index,
    rel_path: []const u8,
) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    // A link is staged as a link, whatever it points to.
    const f = switch (try zigit.checkout.look(arena.allocator(), io, work_root, rel_path)) {
        .file => |f| f,
        else => return error.NotAFile,
    };
    try store.write(allocator, .blob, f.bytes, f.slot.oid);
    var e: zigit.index.Entry = .without(rel_path, f.slot.mode, f.slot.oid, 0);
    e.takeStat(f.stat);
    try index.upsert(e);
}
