//! zdedupe - Duplicate file finder and folder comparator
//!
//! Usage:
//!   zdedupe [OPTIONS] <PATHS...>           Find duplicates in paths
//!   zdedupe compare <FOLDER_A> <FOLDER_B>  Compare two folders
//!   zdedupe scan <PATH>                    Fast scan (benchmark mode)
//!   zdedupe clean [OPTIONS] <ROOTS...>     Build leftovers (see `zdedupe clean --help`)
//!
//! Options:
//!   -h, --help             Show this help
//!   -V, --version          Show version
//!   -f, --format FORMAT    Output format: text, json, html (default: text)
//!   -o, --output FILE      Write report to file (default: stdout)
//!   -H, --hidden           Include hidden files
//!   -L, --follow-links     Follow symbolic links
//!   -m, --min-size SIZE    Minimum file size (e.g., 1KB, 1MB)
//!   -M, --max-size SIZE    Maximum file size (0 = unlimited)
//!   -j, --threads N        Number of threads (0 = auto, default: 0)
//!   --hashes               Include file hashes in output
//!   --sha256               Use SHA256 instead of BLAKE3
//!   -d, --dirs             Also report identical and overlapping directories
//!   -x, --exclude NAME     Ignore entries with this exact name (repeatable)
//!   --no-default-excludes  Do not ignore node_modules, caches, .DS_Store, ...
//!   --store FILE           Write the binary result store instead of a report

const std = @import("std");
const types = @import("types.zig");
const dedupe = @import("dedupe.zig");
const compare = @import("compare.zig");
const report = @import("report.zig");
const fast_walker = @import("fast_walker.zig");
const store = @import("store.zig");
const clean = @import("clean.zig");
const Io = std.Io;

const VERSION = "0.1.0";

pub fn main(init: std.process.Init) void {
    const allocator = init.gpa;

    runMain(allocator, init.io, init.minimal.args) catch |err| {
        std.debug.print("Error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn runMain(allocator: std.mem.Allocator, io: Io, minimal_args: anytype) !void {
    // Parse arguments
    var args_list: std.ArrayListUnmanaged([]const u8) = .empty;
    defer args_list.deinit(allocator);
    var args_iter = std.process.Args.Iterator.init(minimal_args);
    while (args_iter.next()) |arg| {
        try args_list.append(allocator, arg);
    }
    const args = args_list.items;

    // `clean` has options of its own.
    if (args.len >= 2 and std.mem.eql(u8, args[1], "clean")) return runClean(allocator, io, args[2..]);

    var opts = Options{};
    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    defer paths.deinit(allocator);
    var user_excludes: std.ArrayListUnmanaged([]const u8) = .empty;
    defer user_excludes.deinit(allocator);

    // Parse arguments
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];

        if (std.mem.startsWith(u8, arg, "-")) {
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                printHelp();
                return;
            } else if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
                printVersion();
                return;
            } else if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--format")) {
                i += 1;
                if (i >= args.len) {
                    fatal("Missing argument for --format");
                }
                opts.format = parseFormat(args[i]) orelse {
                    fatal("Invalid format. Use: text, json, html");
                };
            } else if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
                i += 1;
                if (i >= args.len) {
                    fatal("Missing argument for --output");
                }
                opts.output_file = args[i];
            } else if (std.mem.eql(u8, arg, "-H") or std.mem.eql(u8, arg, "--hidden")) {
                opts.include_hidden = true;
            } else if (std.mem.eql(u8, arg, "-L") or std.mem.eql(u8, arg, "--follow-links")) {
                opts.follow_symlinks = true;
            } else if (std.mem.eql(u8, arg, "-m") or std.mem.eql(u8, arg, "--min-size")) {
                i += 1;
                if (i >= args.len) {
                    fatal("Missing argument for --min-size");
                }
                opts.min_size = types.parseSize(args[i]) catch {
                    fatal("Invalid size format");
                };
            } else if (std.mem.eql(u8, arg, "-M") or std.mem.eql(u8, arg, "--max-size")) {
                i += 1;
                if (i >= args.len) {
                    fatal("Missing argument for --max-size");
                }
                opts.max_size = types.parseSize(args[i]) catch {
                    fatal("Invalid size format");
                };
            } else if (std.mem.eql(u8, arg, "-j") or std.mem.eql(u8, arg, "--threads")) {
                i += 1;
                if (i >= args.len) {
                    fatal("Missing argument for --threads");
                }
                opts.threads = std.fmt.parseInt(u32, args[i], 10) catch {
                    fatal("Invalid thread count");
                };
            } else if (std.mem.eql(u8, arg, "--hashes")) {
                opts.include_hashes = true;
            } else if (std.mem.eql(u8, arg, "--sha256")) {
                opts.hash_algorithm = .sha256;
            } else if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--dirs")) {
                opts.analyze_dirs = true;
            } else if (std.mem.eql(u8, arg, "-x") or std.mem.eql(u8, arg, "--exclude")) {
                i += 1;
                if (i >= args.len) {
                    fatal("Missing argument for --exclude");
                }
                // Matched against a single path component, so a name with a
                // slash could never match; say so instead of silently not working.
                if (args[i].len == 0 or std.mem.indexOfScalar(u8, args[i], '/') != null) {
                    fatal("--exclude takes an entry name (e.g. node_modules), not a path");
                }
                try user_excludes.append(allocator, args[i]);
            } else if (std.mem.eql(u8, arg, "--no-default-excludes")) {
                opts.default_excludes = false;
            } else if (std.mem.eql(u8, arg, "--store")) {
                i += 1;
                if (i >= args.len) {
                    fatal("Missing argument for --store");
                }
                opts.store_file = args[i];
            } else {
                std.debug.print("Unknown option: {s}\n", .{arg});
                fatal("Use --help for usage information");
            }
        } else {
            try paths.append(allocator, arg);
        }
    }

    // Effective exclude list: the defaults (unless turned off) plus -x names.
    var excludes: std.ArrayListUnmanaged([]const u8) = .empty;
    defer excludes.deinit(allocator);
    if (opts.default_excludes) {
        try excludes.appendSlice(allocator, &types.Config.default_excludes);
    }
    try excludes.appendSlice(allocator, user_excludes.items);
    opts.excludes = excludes.items;

    // Check for subcommands
    if (paths.items.len >= 1 and std.mem.eql(u8, paths.items[0], "compare")) {
        if (paths.items.len != 3) {
            fatal("compare requires exactly two folder paths");
        }
        try runCompare(allocator, paths.items[1], paths.items[2], opts);
    } else if (paths.items.len >= 1 and std.mem.eql(u8, paths.items[0], "scan")) {
        if (paths.items.len != 2) {
            fatal("scan requires exactly one path");
        }
        try runFastScan(allocator, paths.items[1], opts);
    } else if (paths.items.len == 0) {
        printHelp();
    } else {
        try runDedupe(allocator, paths.items, opts);
    }
}

const Options = struct {
    format: types.ReportFormat = .text,
    output_file: ?[]const u8 = null,
    include_hidden: bool = true,
    follow_symlinks: bool = false,
    min_size: u64 = 1,
    max_size: u64 = 0,
    threads: u32 = 0,
    include_hashes: bool = false,
    hash_algorithm: types.Config.HashAlgorithm = .blake3,
    analyze_dirs: bool = false,
    /// Ignore regenerable output (Config.default_excludes + tagged cache dirs).
    default_excludes: bool = true,
    /// Effective exclude names, assembled after argument parsing.
    excludes: []const []const u8 = &.{},
    /// Write the binary result store here instead of a report.
    store_file: ?[]const u8 = null,
};

fn runDedupe(allocator: std.mem.Allocator, paths: []const []const u8, opts: Options) !void {
    const config = types.Config{
        .min_size = opts.min_size,
        .max_size = opts.max_size,
        .include_hidden = opts.include_hidden,
        .follow_symlinks = opts.follow_symlinks,
        .hash_algorithm = opts.hash_algorithm,
        .threads = opts.threads,
        .excludes = opts.excludes,
        .exclude_cache_dirs = opts.default_excludes,
        .analyze_dirs = opts.analyze_dirs,
    };

    var finder = dedupe.DupeFinder.init(allocator, config);
    defer finder.deinit();

    // Progress callback disabled - carriage returns cause terminal freeze with hooks
    // The scan is fast enough now (~550k items/sec) that progress isn't needed

    // Run scan
    try finder.scan(paths);

    // Clear progress line
    std.debug.print("\r                                                    \r", .{});

    // Get results
    const groups = finder.getGroups();
    const summary = finder.getSummary();
    const dir_analysis = finder.getDirAnalysis();

    if (opts.store_file) |path| {
        try store.write(path, .{
            .groups = groups,
            .summary = summary,
            .failed_paths = finder.getFailedPathCount(),
            .analysis = dir_analysis,
            .algorithm = opts.hash_algorithm,
        });
        std.debug.print("Result store written to: {s}\n", .{path});
        return;
    }

    // Write report
    const report_opts = types.ReportOptions{
        .format = opts.format,
        .include_hashes = opts.include_hashes,
    };

    const reporter = report.ReportWriter.init(allocator, report_opts);

    if (opts.output_file) |path| {
        // Write to dynamic buffer using Allocating writer
        var alloc_writer: Io.Writer.Allocating = .init(allocator);
        defer alloc_writer.deinit();
        try reporter.writeScanReport(&alloc_writer.writer, groups, summary, dir_analysis);

        // Write buffer to file using libc
        const path_z = try allocator.dupeSentinel(u8, path, 0);
        defer allocator.free(path_z);
        const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        if (fd < 0) return error.CannotCreateFile;
        defer _ = std.c.close(fd);

        const content = alloc_writer.writer.buffered();
        var written: usize = 0;
        while (written < content.len) {
            const n = std.c.write(fd, content.ptr + written, content.len - written);
            if (n < 0) return error.WriteError;
            written += @intCast(n);
        }

        std.debug.print("Report written to: {s}\n", .{path});
    } else {
        // Write to stdout using Allocating writer
        var alloc_writer: Io.Writer.Allocating = .init(allocator);
        defer alloc_writer.deinit();
        try reporter.writeScanReport(&alloc_writer.writer, groups, summary, dir_analysis);

        const io = Io.Threaded.global_single_threaded.io();
        const stdout = Io.File.stdout();
        var buf: [8192]u8 = undefined;
        var writer = stdout.writerStreaming(io, &buf);

        writer.interface.writeAll(alloc_writer.writer.buffered()) catch {};
        writer.interface.flush() catch {};
    }
}

fn runCompare(allocator: std.mem.Allocator, folder_a: []const u8, folder_b: []const u8, opts: Options) !void {
    const config = types.Config{
        .include_hidden = opts.include_hidden,
        .follow_symlinks = opts.follow_symlinks,
        .hash_algorithm = opts.hash_algorithm,
    };

    var comparator = compare.FolderComparator.init(allocator, config);

    // Progress callback
    comparator.setProgressCallback(struct {
        fn callback(progress: *const types.Progress) void {
            if (progress.files_total > 0) {
                std.debug.print("\rComparing: {}/{} ({d:.1}%)     ", .{
                    progress.files_processed,
                    progress.files_total,
                    progress.percentComplete(),
                });
            }
        }
    }.callback);

    var result = try comparator.compare(folder_a, folder_b);
    defer result.deinit();

    // Clear progress line
    std.debug.print("\r                                                    \r", .{});

    // Write report
    const report_opts = types.ReportOptions{
        .format = opts.format,
    };

    const reporter = report.ReportWriter.init(allocator, report_opts);

    if (opts.output_file) |path| {
        // Write to dynamic buffer using Allocating writer
        var alloc_writer: Io.Writer.Allocating = .init(allocator);
        defer alloc_writer.deinit();
        try reporter.writeCompareReport(&alloc_writer.writer, &result);

        const path_z = try allocator.dupeSentinel(u8, path, 0);
        defer allocator.free(path_z);
        const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        if (fd < 0) return error.CannotCreateFile;
        defer _ = std.c.close(fd);

        const content = alloc_writer.writer.buffered();
        var written: usize = 0;
        while (written < content.len) {
            const n = std.c.write(fd, content.ptr + written, content.len - written);
            if (n < 0) return error.WriteError;
            written += @intCast(n);
        }

        std.debug.print("Report written to: {s}\n", .{path});
    } else {
        // Write to stdout using Allocating writer
        var alloc_writer: Io.Writer.Allocating = .init(allocator);
        defer alloc_writer.deinit();
        try reporter.writeCompareReport(&alloc_writer.writer, &result);

        const io = Io.Threaded.global_single_threaded.io();
        const stdout = Io.File.stdout();
        var buf: [8192]u8 = undefined;
        var writer = stdout.writerStreaming(io, &buf);

        writer.interface.writeAll(alloc_writer.writer.buffered()) catch {};
        writer.interface.flush() catch {};
    }
}

fn runFastScan(allocator: std.mem.Allocator, path: []const u8, opts: Options) !void {
    var start_ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &start_ts);

    var walker = fast_walker.FastWalker.init(allocator);
    defer walker.deinit();

    walker.setSizeFilter(opts.min_size, opts.max_size);
    walker.setIncludeHidden(opts.include_hidden);
    walker.enableHardLinkDetection(); // Important for accuracy - skip hard links
    walker.setThreads(opts.threads);

    // Run fast scan
    try walker.walk(path);
    try walker.finish();

    var end_ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &end_ts);
    const start_ns: i128 = @as(i128, start_ts.sec) * 1_000_000_000 + start_ts.nsec;
    const end_ns: i128 = @as(i128, end_ts.sec) * 1_000_000_000 + end_ts.nsec;
    const elapsed_ns: u64 = @intCast(end_ns - start_ns);
    const elapsed_sec = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000_000.0;

    // Clear progress line and print final stats
    std.debug.print("\r                                                                              \r", .{});

    const stats = walker.stats;
    const items_per_sec = @as(f64, @floatFromInt(stats.files_found + stats.dirs_traversed)) / elapsed_sec;

    std.debug.print(
        \\Fast Scan Results:
        \\  Files found:      {}
        \\  Directories:      {}
        \\  Total size:       {} bytes ({d:.2} GB)
        \\  Hard links skip:  {}
        \\  Errors:           {}
        \\  Time elapsed:     {d:.2}s
        \\  Items/second:     {d:.0}
        \\
    , .{
        stats.files_found,
        stats.dirs_traversed,
        stats.total_size,
        @as(f64, @floatFromInt(stats.total_size)) / (1024.0 * 1024.0 * 1024.0),
        stats.hard_links_skipped,
        stats.errors,
        elapsed_sec,
        items_per_sec,
    });
}

fn runClean(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    var roots: std.ArrayListUnmanaged([]const u8) = .empty;
    defer roots.deinit(allocator);
    var main_roots: std.ArrayListUnmanaged([]const u8) = .empty;
    defer main_roots.deinit(allocator);
    var json = false;
    var move = false;
    var delete = false;
    var caches = false;
    var older: i64 = clean.default_older_s;
    var threads: u32 = 0;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            printCleanHelp();
            return;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--trash")) {
            move = true;
        } else if (std.mem.eql(u8, arg, "--delete")) {
            delete = true;
        } else if (std.mem.eql(u8, arg, "--caches")) {
            caches = true;
        } else if (std.mem.eql(u8, arg, "--older")) {
            i += 1;
            if (i >= args.len) fatal("Missing argument for --older");
            older = clean.parseAge(args[i]) orelse fatal("--older takes an age such as 30m, 24h or 3d");
            if (older < clean.min_older_s) fatal("--older must be at least 10m: a build still writing is never moved");
        } else if (std.mem.eql(u8, arg, "--main-roots")) {
            i += 1;
            if (i >= args.len) fatal("Missing argument for --main-roots");
            var parts = std.mem.tokenizeScalar(u8, args[i], ':');
            while (parts.next()) |part| try main_roots.append(allocator, part);
        } else if (std.mem.eql(u8, arg, "-j") or std.mem.eql(u8, arg, "--threads")) {
            i += 1;
            if (i >= args.len) fatal("Missing argument for --threads");
            threads = std.fmt.parseInt(u32, args[i], 10) catch fatal("Invalid thread count");
        } else if (std.mem.startsWith(u8, arg, "-") and arg.len > 1) {
            std.debug.print("Unknown option for clean: {s}\n", .{arg});
            fatal("Use zdedupe clean --help for usage information");
        } else {
            try roots.append(allocator, arg);
        }
    }
    if (roots.items.len == 0) {
        printCleanHelp();
        std.process.exit(1);
    }
    if (move and delete) fatal("--trash and --delete: choose one");

    var result = try clean.run(allocator, io, .{
        .roots = roots.items,
        .main_roots = main_roots.items,
        .older_s = older,
        .threads = threads,
        .caches = caches,
        .permanently = delete,
    }, move or delete);
    defer result.deinit();

    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    if (json) try clean.writeJson(allocator, &result, &out.writer) else try clean.writeText(&result, &out.writer);
    writeStdout(out.writer.buffered());

    var scanned: usize = 0;
    for (result.roots) |r| {
        if (r.err == null) scanned += 1;
    }
    if (scanned == 0) std.process.exit(1);
}

fn writeStdout(bytes: []const u8) void {
    const io = Io.Threaded.global_single_threaded.io();
    const stdout = Io.File.stdout();
    var buf: [8192]u8 = undefined;
    var writer = stdout.writerStreaming(io, &buf);
    writer.interface.writeAll(bytes) catch {};
    writer.interface.flush() catch {};
}

fn printCleanHelp() void {
    writeStdout(
        \\zdedupe clean - build leftovers: where they are, whose they are, what can go
        \\
        \\USAGE:
        \\  zdedupe clean [--json] [--trash | --delete] [--caches] [--older AGE]
        \\                [--main-roots DIR]... <ROOTS...>
        \\
        \\Reports, for every build-output folder under ROOTS, its size on disk, file
        \\count, newest modification, kind and project; the sets of identical build
        \\folders and what keeping one copy of each would free; and for every project
        \\(a checkout, or the folder owning a build folder) where its main code lives
        \\and a verdict: main_has_everything, or has_unique_work with the reasons.
        \\
        \\Build output is what the core's Disk Space suggestions call build output:
        \\node_modules, bower_components, .zig-cache, zig-cache, zig-out, DerivedData,
        \\__pycache__, .next, .nuxt, .svelte-kit, .turbo, .parcel-cache, .tox,
        \\.mypy_cache, .pytest_cache, .ruff_cache; target beside Cargo.toml or
        \\pom.xml; .build beside Package.swift; build beside svelte.config.js or .ts
        \\when laid out as a SvelteKit adapter writes it; under any name, a Zig cache
        \\(h/ o/ tmp/ z/) or Xcode derived data (info.plist, Build/, Logs/,
        \\*.noindex/); and any folder with a valid CACHEDIR.TAG, except a Python
        \\virtual environment (pyvenv.cfg). Nothing else is ever moved, and whole
        \\project copies never. Credential stores are never entered, except an AI
        \\agent's git worktrees in <repo>/.claude/worktrees.
        \\
        \\OPTIONS:
        \\  --json             The JSON document (schema zdedupe-clean/1, README)
        \\  --trash            Move eligible build folders to the Trash: below a root
        \\                     (never a root), not protected (build output in a temp
        \\                     area such as /private/tmp is not), not inside .git, read
        \\                     completely, and nothing in them modified or changed
        \\                     for AGE. Each is checked again just before it moves,
        \\                     and stays if a running process is using it. Caches (a
        \\                     folder found only by its CACHEDIR.TAG that is not a
        \\                     Cargo build: model and package downloads) stay.
        \\  --delete           Delete eligible build folders permanently instead, after
        \\                     the same checks, each just before it goes. Links inside
        \\                     are removed, never followed; a volume mounted inside one
        \\                     is left alone. There is no undo.
        \\  --caches           With --trash or --delete, take caches too.
        \\  --older AGE        30m, 24h, 3d, 2w (default 24h, at least 10m)
        \\  --main-roots DIR   Where main checkouts live, searched 4 levels deep for
        \\                     repos with the same origin (repeatable, or DIR:DIR;
        \\                     default ~/work)
        \\  -j, --threads N    Walk and hash threads (0 = auto)
        \\
        \\Without --trash or --delete nothing is changed; the report says what would
        \\go. Exit status is 1 when no root could be scanned.
        \\
        \\EXAMPLES:
        \\  zdedupe clean /private/tmp/claude-502 ~/.baton/scratch
        \\  zdedupe clean --json ~/work/app/.claude/worktrees > clean.json
        \\  zdedupe clean --trash --older 3d ~/.baton/scratch
        \\  zdedupe clean --delete --older 10m --json ~/work/app/.claude/worktrees/x
        \\
    );
}

fn parseFormat(s: []const u8) ?types.ReportFormat {
    if (std.mem.eql(u8, s, "text")) return .text;
    if (std.mem.eql(u8, s, "json")) return .json;
    if (std.mem.eql(u8, s, "html")) return .html;
    return null;
}

fn printHelp() void {
    const io = Io.Threaded.global_single_threaded.io();
    var buf: [4096]u8 = undefined;
    const stdout = Io.File.stdout();
    var writer = stdout.writer(io, &buf);
    writer.interface.writeAll(
        \\zdedupe - Fast duplicate file finder and folder comparator
        \\
        \\USAGE:
        \\  zdedupe [OPTIONS] <PATHS...>           Find duplicates in paths
        \\  zdedupe [OPTIONS] compare <A> <B>      Compare two folders
        \\  zdedupe clean [OPTIONS] <ROOTS...>     Build leftovers: report, or --trash
        \\                                         (zdedupe clean --help)
        \\
        \\OPTIONS:
        \\  -h, --help             Show this help
        \\  -V, --version          Show version
        \\  -f, --format FORMAT    Output format: text, json, html (default: text)
        \\  -o, --output FILE      Write report to file (default: stdout)
        \\  -H, --hidden           Include hidden files (default: true)
        \\  -L, --follow-links     Follow symbolic links
        \\  -m, --min-size SIZE    Minimum file size (e.g., 1KB, 1MB)
        \\  -M, --max-size SIZE    Maximum file size (0 = unlimited)
        \\  -j, --threads N        Parallel threads (0 = auto, default: 0)
        \\  --hashes               Include file hashes in output
        \\  --sha256               Use SHA256 instead of BLAKE3
        \\  -d, --dirs             Also report identical and overlapping directories
        \\                         (size filters then apply to the file groups only,
        \\                         and symlinks are compared, not followed)
        \\  -x, --exclude NAME     Ignore entries with this exact name (repeatable)
        \\  --store FILE           Write the binary, pageable result store (what GUI
        \\                         hosts read) instead of a text/JSON/HTML report
        \\  --no-default-excludes  Scan everything. By default regenerable output is
        \\                         ignored: node_modules, __pycache__, .zig-cache,
        \\                         .svelte-kit, .DS_Store, ... and any directory
        \\                         carrying a CACHEDIR.TAG (e.g. cargo's target/).
        \\                         .git is never ignored by default.
        \\
        \\EXAMPLES:
        \\  zdedupe ~/Downloads ~/Documents
        \\  zdedupe --dirs ~/projects ~/old-backups
        \\  zdedupe -f json -o report.json /data
        \\  zdedupe compare /backup/old /backup/new
        \\  zdedupe -m 1MB --max-size 100MB ~/files
        \\
        \\SIZE FORMAT:
        \\  Supports: B, KB, MB, GB, TB (e.g., 100KB, 10MB, 1.5GB)
        \\
    ) catch {};
    writer.interface.flush() catch {};
}

fn printVersion() void {
    const io = Io.Threaded.global_single_threaded.io();
    var buf: [64]u8 = undefined;
    const stdout = Io.File.stdout();
    var writer = stdout.writer(io, &buf);
    writer.interface.print("zdedupe {s}\n", .{VERSION}) catch {};
    writer.interface.flush() catch {};
}

fn fatal(msg: []const u8) noreturn {
    std.debug.print("Error: {s}\n", .{msg});
    std.process.exit(1);
}

// ============================================================================
// Tests
// ============================================================================

test "parseFormat" {
    try std.testing.expectEqual(types.ReportFormat.text, parseFormat("text").?);
    try std.testing.expectEqual(types.ReportFormat.json, parseFormat("json").?);
    try std.testing.expectEqual(types.ReportFormat.html, parseFormat("html").?);
    try std.testing.expect(parseFormat("invalid") == null);
}
