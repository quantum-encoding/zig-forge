//! zpatch - apply the changes in a patch file, as GNU patch does.

const std = @import("std");
const core = @import("core");
const patch = @import("zpatch");
const diff = @import("zdiff");
const safe = @import("safe.zig");
const sys = core.sys;
const out = core.out;
const gpa = std.heap.page_allocator;

pub const std_options = core.std_options;

const help =
    \\Usage: zpatch [OPTION]... [ORIGFILE [PATCHFILE]]
    \\Apply the changes in PATCHFILE, or standard input, to the files it names, or to
    \\ORIGFILE. Reads unified, context and normal diffs, also as git writes them.
    \\
    \\Names in a patch are used only if they are relative, have no '..' and lead through
    \\no symbolic link.
    \\
    \\  -p, --strip=NUM           strip NUM leading components from file names
    \\  -F, --fuzz=LINES          ignore up to LINES lines of context (default 2)
    \\  -l, --ignore-whitespace   ignore changes in blanks between patch and file
    \\  -c, --context             take the patch as a context diff
    \\  -n, --normal              take the patch as a normal diff
    \\  -u, --unified             take the patch as a unified diff
    \\  -N, --forward             ignore patches that seem reversed or already applied
    \\  -R, --reverse             undo the patch
    \\  -i, --input=PATCHFILE     read the patch from PATCHFILE
    \\
    \\  -o, --output=FILE         write the patched files to FILE
    \\  -r, --reject-file=FILE    write rejected hunks to FILE; - drops them
    \\      --reject-format=FORMAT  write them as 'context' or 'unified' diffs
    \\  -E, --remove-empty-files  remove files that are empty after patching
    \\
    \\  -b, --backup              keep the original of each file
    \\      --backup-if-mismatch  keep it if the patch does not match exactly
    \\      --no-backup-if-mismatch  keep it only if otherwise requested
    \\  -V, --version-control=STYLE  'simple', 'numbered' or 'existing'
    \\  -B, --prefix=PREFIX       put PREFIX before the names of backups
    \\  -Y, --basename-prefix=PREFIX  put PREFIX before the last part of the names
    \\  -z, --suffix=SUFFIX       put SUFFIX after the names (default .orig)
    \\
    \\  -t, --batch               ask nothing; assume reversed if it seems so
    \\  -f, --force               ask nothing; assume not reversed
    \\  -s, --quiet, --silent     say nothing unless there is a problem
    \\      --verbose             say more
    \\      --dry-run             change no file; only say what would happen
    \\      --posix               follow POSIX where it differs
    \\  -d, --directory=DIR       change to DIR first
    \\      --binary              keep carriage returns at the ends of lines
    \\      --read-only=BEHAVIOR  for files that are read-only: 'ignore' that, 'warn'
    \\                              (default), or 'fail'
    \\  -h, --help                display this help and exit
    \\  -v, --version             output version information and exit
    \\
    \\Exit status is 0 if all hunks were applied, 1 if some were not, 2 if trouble.
    \\
;

pub fn main(i: core.Init) u8 {
    core.write_error_status = trouble;
    safe.tidyOnSignals();
    return core.start(i, "zpatch", help, run);
}

const trouble = 2;

const O = enum { strip, fuzz, blanks, context, normal, unified, forward, reverse, input, output, reject, reject_format, remove_empty, backup, if_mismatch, no_if_mismatch, control, prefix, base_prefix, suffix, batch, force, quiet, verbose, dry, posix, directory, binary, read_only, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .strip, .s = 'p', .l = "strip", .arg = .required },
    .{ .id = .fuzz, .s = 'F', .l = "fuzz", .arg = .required },
    .{ .id = .blanks, .s = 'l', .l = "ignore-whitespace" },
    .{ .id = .context, .s = 'c', .l = "context" },
    .{ .id = .normal, .s = 'n', .l = "normal" },
    .{ .id = .unified, .s = 'u', .l = "unified" },
    .{ .id = .forward, .s = 'N', .l = "forward" },
    .{ .id = .reverse, .s = 'R', .l = "reverse" },
    .{ .id = .input, .s = 'i', .l = "input", .arg = .required },
    .{ .id = .output, .s = 'o', .l = "output", .arg = .required },
    .{ .id = .reject, .s = 'r', .l = "reject-file", .arg = .required },
    .{ .id = .reject_format, .l = "reject-format", .arg = .required },
    .{ .id = .remove_empty, .s = 'E', .l = "remove-empty-files" },
    .{ .id = .backup, .s = 'b', .l = "backup" },
    .{ .id = .if_mismatch, .l = "backup-if-mismatch" },
    .{ .id = .no_if_mismatch, .l = "no-backup-if-mismatch" },
    .{ .id = .control, .s = 'V', .l = "version-control", .arg = .required },
    .{ .id = .prefix, .s = 'B', .l = "prefix", .arg = .required },
    .{ .id = .base_prefix, .s = 'Y', .l = "basename-prefix", .arg = .required },
    .{ .id = .suffix, .s = 'z', .l = "suffix", .arg = .required },
    .{ .id = .batch, .s = 't', .l = "batch" },
    .{ .id = .force, .s = 'f', .l = "force" },
    .{ .id = .quiet, .s = 's', .l = "quiet" },
    .{ .id = .quiet, .l = "silent" },
    .{ .id = .verbose, .l = "verbose" },
    .{ .id = .dry, .l = "dry-run" },
    .{ .id = .posix, .l = "posix" },
    .{ .id = .directory, .s = 'd', .l = "directory", .arg = .required },
    .{ .id = .binary, .l = "binary" },
    .{ .id = .read_only, .l = "read-only", .arg = .required },
    .{ .id = .help, .s = 'h', .l = "help" },
    .{ .id = .version, .s = 'v', .l = "version" },
};

// ── Settings ────────────────────────────────────────────────────────────────

/// Null: only the last component of each name is used.
var strip: ?usize = null;
var max_fuzz: usize = 2;
var loose_blanks = false;
var only: ?patch.Format = null;
var forward = false;
var reverse_asked = false;
var output_file: ?[]const u8 = null;
var reject_file: ?[]const u8 = null;
var reject_format: ?patch.Format = null;
var remove_empty = false;
var backup = false;
var if_mismatch: ?bool = null;
const Control = enum { simple, numbered, existing };
var control: Control = .existing;
var prefix: ?[]const u8 = null;
var base_prefix: ?[]const u8 = null;
var suffix: ?[]const u8 = null;
var suffix_typed = false;
var batch = false;
var force = false;
var talk: enum { silent, normal, verbose } = .normal;
var dry = false;
var posix = false;
var read_only: enum { ignore, warn, fail } = .warn;
/// The file named on the command line.
var operand: ?[]const u8 = null;
var umask: u32 = 0;
/// Where to speak: standard output, unless that takes the patched file.
var say: *core.Out = out;

var status: u8 = 0;
/// Memory for one file's part of the patch.
var file_state: std.heap.ArenaAllocator = .init(gpa);

fn tryHelp() noreturn {
    out.flush();
    core.errOut().print("{s}: Try '{s} --help' for more information.\n", .{ core.name, core.name });
    sys.exit(trouble);
}

fn hint(_: []const []const u8) void {
    tryHelp();
}

/// End for a reason that is not the user's typing. What was decided before stays done.
fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    if (!in_commit) commitAll();
    say.flush();
    core.die(trouble, "**** " ++ fmt, args);
}
var in_commit = false;

fn count(v: []const u8, comptime what: []const u8) usize {
    if (v.len == 0) fatal("{s} {s} is not a number", .{ what, v });
    for (v) |c| if (!std.ascii.isDigit(c)) fatal("{s} {s} is not a number", .{ what, v });
    return std.fmt.parseInt(u31, v, 10) catch std.math.maxInt(u31);
}

fn run(args: []const []const u8) u8 {
    var p: P = .init(args, &options);
    p.usage_status = trouble;
    p.hint = hint;
    posix = p.posix;
    // POSIX does not restrict options to the front of this command.
    p.posix = false;
    var input: ?[]const u8 = null;
    var folder: ?[]const u8 = null;
    var binary = false;
    var control_text: ?[]const u8 = null;
    while (p.next()) |o| switch (o.id) {
        .strip => strip = count(o.value.?, "strip count"),
        .fuzz => max_fuzz = count(o.value.?, "fuzz factor"),
        .blanks => loose_blanks = true,
        .context => only = .context,
        .normal => only = .normal,
        .unified => only = .unified,
        .forward => forward = true,
        .reverse => reverse_asked = true,
        .input => input = o.value.?,
        .output => output_file = o.value.?,
        .reject => reject_file = o.value.?,
        .reject_format => reject_format = if (std.mem.eql(u8, o.value.?, "context")) .context else if (std.mem.eql(u8, o.value.?, "unified")) .unified else {
            core.warn("invalid reject format {f}", .{core.q(o.value.?)});
            tryHelp();
        },
        .remove_empty => remove_empty = true,
        .backup => backup = true,
        .if_mismatch => if_mismatch = true,
        .no_if_mismatch => if_mismatch = false,
        .control => control_text = o.value.?,
        .prefix => prefix = nonEmpty(o.value.?, "backup prefix"),
        .base_prefix => base_prefix = nonEmpty(o.value.?, "backup basename prefix"),
        .suffix => suffix = nonEmpty(o.value.?, "backup suffix"),
        .batch => batch = true,
        .force => force = true,
        .quiet => talk = .silent,
        .verbose => talk = .verbose,
        .dry => dry = true,
        .posix => posix = true,
        .directory => folder = o.value.?,
        .binary => binary = true,
        .read_only => read_only = std.meta.stringToEnum(@TypeOf(read_only), o.value.?) orelse {
            core.warn("invalid argument {f} for {f}", .{ core.q(o.value.?), core.q("--read-only") });
            tryHelp();
        },
        .help => core.help(),
        .version => core.version(),
    };
    const names = p.operands.items;
    suffix_typed = suffix != null;
    if (names.len > 2) {
        core.warn("{s}: extra operand", .{names[2]});
        tryHelp();
    }
    if (names.len > 0 and names[0].len > 0) operand = names[0];
    if (names.len > 1) input = names[1];
    chooseControl(control_text);
    if (output_file) |f| if (std.mem.eql(u8, f, "-")) {
        say = core.errOut();
    };
    umask = sys.getUmask();

    // Relative names of the patch file are relative to the new folder, as with GNU.
    if (folder) |d| sys.chdir(d) catch |e| fatal("Can't change to directory {f} : {s}", .{ core.qf(d), core.errno.message(e) });
    const fd = if (input) |f| (if (std.mem.eql(u8, f, "-")) 0 else sys.open(f, .{}) catch |e|
        fatal("Can't open patch file {f} : {s}", .{ core.qf(f), core.errno.message(e) })) else 0;
    const bytes = core.input.readAll(fd) catch |e| fatal("read error : {s}", .{core.errno.message(e)});
    if (fd != 0) sys.close(fd);
    const text = diff.Text.init(core.arena, bytes) catch |e| switch (e) {
        error.OutOfMemory => core.oom(),
        error.TooManyLines => fatal("the patch has too many lines", .{}),
    };
    var parser: patch.Parser = .init(file_state.allocator(), text);
    parser.only = only;
    parser.binary = binary;
    applyAll(&parser, bytes.len == 0);
    removeCopies();
    commitAll();
    finishOutput();
    say.flush();
    return status;
}

fn nonEmpty(v: []const u8, comptime what: []const u8) []const u8 {
    if (v.len == 0) fatal(what ++ " is empty", .{});
    return v;
}

fn chooseControl(typed: ?[]const u8) void {
    const table: []const struct { []const u8, ?Control } = &.{
        .{ "none", null },          .{ "off", null },      .{ "simple", .simple },     .{ "never", .simple },
        .{ "existing", .existing }, .{ "nil", .existing }, .{ "numbered", .numbered }, .{ "t", .numbered },
    };
    var from: []const u8 = "--version-control or -V option";
    const v = typed orelse for ([_][]const u8{ "PATCH_VERSION_CONTROL", "VERSION_CONTROL" }) |k| {
        if (core.getenv(k)) |v| {
            from = if (k[0] == 'P') "$PATCH_VERSION_CONTROL" else "$VERSION_CONTROL";
            break v;
        }
    } else "";
    if (suffix == null) if (core.getenv("SIMPLE_BACKUP_SUFFIX")) |s| if (s.len > 0 and std.mem.indexOfScalar(u8, s, '/') == null) {
        suffix = s;
    };
    if (v.len > 0) control = core.opts.choice(?Control, from, v, table, trouble) orelse no: {
        backup = false;
        if_mismatch = false;
        break :no .simple;
    };
    // Asking for names in a certain way asks for simple ones.
    if (prefix != null or base_prefix != null or suffix_typed) control = .simple;
}

// ── Files as they will be ───────────────────────────────────────────────────

/// A file whose new state is decided. The files of a git patch change together at its
/// end, since "rename" and "copy" in one mean the files as they were before it.
const Pending = struct {
    path: []const u8,
    trust: safe.Trust,
    /// Null: the file is to go.
    now: ?safe.Content,
    /// It was changed only by a patch that did not fit exactly.
    want_backup: bool,
    prune: bool = false,
};
var pending: std.ArrayListUnmanaged(Pending) = .empty;
/// Files that have a backup from this run, or were made by it.
var backed_up: std.StringHashMapUnmanaged(void) = .empty;
/// Reject files begun in this run; later rejects are added to them.
var rejects: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u8)) = .empty;

fn findPending(path: []const u8) ?*Pending {
    for (pending.items) |*x| if (std.mem.eql(u8, x.path, path)) return x;
    return null;
}

/// What the patches before decided about the folders a file is in.
fn above(path: []const u8) enum { nothing, file_there, file_gone } {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, i, '/')) |k| : (i = k + 1) {
        const x = findPending(path[0..k]) orelse continue;
        return if (x.now == null) .file_gone else .file_there;
    }
    return .nothing;
}

/// A file as the patches before left it.
fn current(path: []const u8, trust: safe.Trust) sys.Error!?safe.Content {
    if (findPending(path)) |x| return x.now;
    if (trust == .patch) switch (above(path)) {
        .nothing => {},
        // Most of all a link that this patch makes.
        .file_there => return error.ELOOP,
        .file_gone => return null,
    };
    return safe.read(gpa, path, trust);
}

fn decide(path: []const u8, trust: safe.Trust, now: ?safe.Content, want_backup: bool, prune: bool) void {
    if (findPending(path)) |x| {
        x.now = now;
        x.want_backup = x.want_backup or want_backup;
        x.prune = prune;
        return;
    }
    pending.append(gpa, .{ .path = core.dupe(path), .trust = trust, .now = now, .want_backup = want_backup, .prune = prune }) catch core.oom();
}

/// Bring the files into their new state. In a dry run they stay decided, so that later
/// patches see them.
fn commitAll() void {
    if (dry) return;
    in_commit = true;
    // First what there will be, then what goes, so that a stop in between loses nothing.
    // Where a file takes the place of a folder or the other way round, that has to go
    // first; those are tried again at the end.
    var again: std.ArrayListUnmanaged(Pending) = .empty;
    for (pending.items) |x| if (x.now != null) commit(x) catch |e| switch (e) {
        error.EISDIR, error.ENOTDIR, error.ELOOP, error.ENOTEMPTY, error.EEXIST => again.append(gpa, x) catch core.oom(),
        else => commitFailed(x, e),
    };
    for (pending.items) |x| if (x.now == null) commit(x) catch |e| commitFailed(x, e);
    for (again.items) |x| commit(x) catch |e| commitFailed(x, e);
    again.deinit(gpa);
    pending.clearRetainingCapacity();
    in_commit = false;
}

fn pruned(path: []const u8) void {
    if (talk == .verbose) say.print("Removed empty directory {f}\n", .{core.qf(path)});
}

fn commitFailed(x: Pending, e: anyerror) noreturn {
    fatal("Can't {s} file {f} : {s}", .{ if (x.now != null) "write" else "remove", core.qf(x.path), core.errno.message(e) });
}

fn commit(x: Pending) sys.Error!void {
    if (x.now == null) {
        const p = safe.enter(x.path, x.trust, false) catch |e| return if (e == error.ENOENT) {} else e;
        defer p.close();
        if (x.want_backup) try keepOriginal(x, p, false);
        if (talk == .verbose) say.print("Removing file {f}\n", .{core.qf(x.path)});
        sys.unlinkAt(p.dir, p.leaf) catch |e| if (e != error.ENOENT) return e;
        if (x.prune and x.trust == .patch) safe.prune(x.path, pruned);
        return;
    }
    const p = try safe.enter(x.path, x.trust, true);
    defer p.close();
    if (x.want_backup) try keepOriginal(x, p, false) else backed_up.put(core.arena, x.path, {}) catch core.oom();
    try safe.write(p, x.now.?);
}

/// Make a backup unless this run made one or created the file. A file that did not
/// exist gets an empty one, which says so. `stays`: the file itself is left as it is.
fn keepOriginal(x: Pending, p: safe.Place, stays: bool) sys.Error!void {
    const got = backed_up.getOrPut(core.arena, x.path) catch core.oom();
    if (got.found_existing) return;
    const to = try backupPlace(x, p);
    defer if (to.dir != p.dir) to.close();
    const old = safe.read(gpa, x.path, x.trust) catch |e| if (e == error.EINVAL) null else return e;
    if (old) |c| try safe.keep(p, to, c, stays) else try safe.write(to, .{ .bytes = "", .mode = 0o666 & ~umask });
}

fn backupPlace(x: Pending, p: safe.Place) sys.Error!safe.Place {
    const a = core.arena;
    if (control != .simple) {
        // The highest number of "leaf.~N~", if numbers are in use.
        var top: u64 = 0;
        const fd = try sys.openAt(p.dir, ".", .{ .directory = true });
        var d: sys.Dir = .{ .fd = fd };
        defer d.deinit();
        while (try d.next()) |e| {
            var s = std.mem.cutPrefix(u8, e.name, p.leaf) orelse continue;
            s = std.mem.cutPrefix(u8, s, ".~") orelse continue;
            s = std.mem.cutSuffix(u8, s, "~") orelse continue;
            if (s.len == 0 or s[0] == '0') continue;
            top = @max(top, std.fmt.parseInt(u48, s, 10) catch continue);
        }
        if (top > 0 or control == .numbered)
            return .{ .dir = p.dir, .leaf = std.fmt.allocPrint(a, "{s}.~{d}~", .{ p.leaf, top + 1 }) catch core.oom() };
    }
    const end = suffix orelse if (prefix != null or base_prefix != null) "" else ".orig";
    const slash = if (std.mem.lastIndexOfScalar(u8, x.path, '/')) |i| i + 1 else 0;
    if (prefix == null and base_prefix == null) {
        return .{ .dir = p.dir, .leaf = std.mem.concat(a, u8, &.{ p.leaf, end }) catch core.oom() };
    }
    const name = std.mem.concat(a, u8, &.{ x.path[0..slash], base_prefix orelse "", x.path[slash..], end }) catch core.oom();
    const front = prefix orelse return safe.enter(name, x.trust, true);
    // The folder in the prefix is the user's; what comes after it is the patch's.
    const cut = std.mem.lastIndexOfScalar(u8, front, '/') orelse
        return safe.enter(std.mem.concat(a, u8, &.{ front, name }) catch core.oom(), x.trust, true);
    const base = try safe.enter(core.join(front[0 .. cut + 1], "x"), .user, true);
    defer base.close();
    const inside = std.mem.concat(a, u8, &.{ front[cut + 1 ..], std.mem.trimStart(u8, name, "/") }) catch core.oom();
    return safe.below(base.dir, inside, true);
}

// ── Patches ─────────────────────────────────────────────────────────────────

const Target = struct {
    /// Null if no file could be found.
    path: ?[]const u8 = null,
    trust: safe.Trust = .patch,
    old: ?safe.Content = null,
    /// The file that is copied or renamed, if that is another one.
    source: ?[]const u8 = null,
    already_moved: bool = false,
    /// The file is a copy that is to go: what is left of it once the hunks are undone is
    /// what it was copied from.
    copy_of: ?[]const u8 = null,
    /// Said already why the file is left alone.
    refused: bool = false,
    /// And nothing more is to be said about its hunks.
    silent: bool = false,
    /// No name in the patch is that of a file.
    lost: bool = false,
};

/// Whether hunks are to be swapped now, and whether the rest of the file is skipped.
var reverse = false;
var skip = false;
var apply_anyway = false;

fn applyAll(parser: *patch.Parser, empty: bool) void {
    var any = false;
    while (true) {
        _ = file_state.reset(.{ .retain_with_limit = 16 << 20 });
        const f = nextFile(parser) orelse break;
        // Hunks without any name are of use only with a file to apply them to.
        if (operand == null and only == null and f.names[0] == null and f.names[1] == null and f.index == null) {
            while (nextHunk(parser) != null) {}
            continue;
        }
        looks_like = if (any) "The next patch looks" else "Looks";
        any = true;
        applyFile(parser, f.*);
    }
    if (!any and empty and output_file != null) if (operand) |path| {
        // An empty patch changes nothing, but the output is still wanted.
        const t: Target = .{ .path = path, .trust = .user, .old = readTarget(path, .user, .{}, &skip) };
        announce(.{}, t);
        if (t.old) |c| addOutput(c.bytes, t.old);
    };
    if (!any and empty and talk == .verbose) say.write("Hmm...  I can't seem to find a patch in there anywhere.\n");
    if (!any and !empty) fatal("Only garbage was found in the patch input.", .{});
    if (talk == .verbose and any) {
        if (parser.file.lead.len > 0) say.write("Hmm...  Ignoring the trailing garbage.\n");
        say.write("done\n");
    }
}

fn nextFile(p: *patch.Parser) ?*const patch.File {
    return p.nextFile() catch |e| parseFailed(p, e);
}

fn nextHunk(p: *patch.Parser) ?patch.Hunk {
    const h = p.nextHunk() catch |e| parseFailed(p, e);
    if (!told_end and p.next >= p.text.count() and p.text.unfinished()) {
        told_end = true;
        say.write("patch unexpectedly ends in middle of line\n");
    }
    return h;
}
var told_end = false;
var looks_like: []const u8 = "";

fn parseFailed(p: *const patch.Parser, e: patch.Error) noreturn {
    if (e == error.OutOfMemory) core.oom();
    const x = p.problem;
    const line = std.mem.trimEnd(u8, x.text[0..@min(x.text.len, 200)], "\r\n");
    switch (x.kind) {
        .malformed, .ed_script => fatal("malformed patch at line {d}: {f}", .{ x.line, Shown{ .s = line } }),
        .mangled => fatal("replacement text or line numbers mangled in hunk at line {d}", .{x.line}),
        .unexpected_end => fatal("unexpected end of file in patch", .{}),
        .nul_in_name => fatal("patch line {d} contains NUL byte", .{x.line}),
        .line_number => fatal("line number at line {d} is too large", .{x.line}),
    }
}

/// Text from the patch in a message, without anything that could steer a terminal.
const Shown = struct {
    s: []const u8,
    pub fn format(x: Shown, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var i: usize = 0;
        while (i < x.s.len) {
            const c = diff.decode(x.s, i, true);
            if (c.c == '\t' or c.c == '\n' or (!c.bad and c.c >= 0x20 and !(c.c >= 0x7f and c.c < 0xa0))) {
                try w.writeAll(x.s[i..][0..c.len]);
            } else try w.writeByte('?');
            i += c.len;
        }
    }
};

fn applyFile(parser: *patch.Parser, f: patch.File) void {
    const a = file_state.allocator();
    if (f.git == null) {
        removeCopies();
        commitAll();
    }
    reverse = reverse_asked;
    skip = false;
    apply_anyway = false;

    if (talk == .verbose) say.write("Hmm...");
    const t = choose(f);
    // Nothing more is said about a file that the user does not want patched.
    const dropped = skip and !t.lost and t.path == null;
    if (talk == .verbose and !dropped) say.print("  {s} like {s} to me...\n", .{ looks_like, switch (f.format) {
        .unified => "a unified diff",
        .context => "a new-style context diff",
        .normal => "a normal diff",
    } });
    if (f.strip_cr and talk != .silent and !dropped) say.write("(Stripping trailing CRs from patch; use --binary to disable.)\n");
    if (t.lost) notFound(f);
    if (f.indent > 0 and talk == .verbose and !dropped) say.print("(Patch is indented {d} space{s}.)\n", .{ f.indent, if (f.indent == 1) "" else "s" });
    if ((talk == .verbose and !dropped) or t.lost) leadingText(f);
    if (t.lost) askForFile();

    if (f.needs) |word| if (!skip and !t.refused) if (t.old) |c| checkWord(word, c.bytes);

    if (f.git) |g| if (g.binary) {
        while (nextHunk(parser) != null) {}
        const shown = t.path orelse "";
        if (g.modes[0] != null and f.absent[1] == .yes and !reverse and t.old != null) {
            say.print("{s} file {f}\nNot deleting file {f} as content differs from patch\n", .{ verb(), core.qf(shown), core.qf(shown) });
            if (backup) decideBackup(t);
        } else say.print("File {f}: git binary diffs are not supported.\n", .{core.qf(shown)});
        status = @max(status, 1);
        return;
    };

    var kept_rejects: std.ArrayListUnmanaged(Rejected) = .empty;
    const text = diff.Text.init(a, if (t.old) |c| c.bytes else "") catch |e| switch (e) {
        error.OutOfMemory => core.oom(),
        error.TooManyLines => fatal("file {f} has too many lines", .{core.qf(t.path.?)}),
    };
    var applier: patch.apply.Applier = .init(a, text, .{ .loose_blanks = loose_blanks });
    var hunks: usize = 0;
    var failed: usize = 0;
    var inexact = false;
    // A file that is to be made but is there already takes no hunk.
    const in_the_way = blk: {
        const c = t.old orelse break :blk false;
        break :blk t.source == null and !t.already_moved and c.bytes.len > 0;
    };

    if (t.path == null or t.refused) skip = true else if (!skip) announce(f, t);

    while (nextHunk(parser)) |raw| {
        hunks += 1;
        var h = if (reverse) raw.reversed(a) catch core.oom() else raw;
        var place: ?patch.apply.Place = null;
        var fuzz: usize = 0;
        if (!skip) {
            const around = h.context();
            const most = @min(max_fuzz, @max(around[0], around[1]));
            while (true) {
                place = if (in_the_way and makesFile(f, h)) null else find(&applier, h, fuzz, t);
                if (place != null) break;
                if (hunks == 1 and fuzz == 0 and !force and !apply_anyway and reverse == reverse_asked) {
                    const other = h.reversed(a) catch core.oom();
                    // One that only adds would fit anywhere, which says nothing.
                    if (if (other.old_count > 0) find(&applier, other, 0, t) else null) |there| {
                        if (mayReverse("{s} patch detected!", .{if (reverse) "Unreversed" else "Reversed (or previously applied)"})) {
                            reverse = !reverse;
                            h = other;
                            place = if (in_the_way and makesFile(f, h)) null else there;
                            fuzz = 0;
                            if (place == null) continue;
                            inexact = true;
                            break;
                        }
                        apply_anyway = true;
                        if (skip) break;
                        continue;
                    }
                }
                if (fuzz == most) break;
                fuzz += 1;
            }
        }
        if (place) |x| {
            const line = @as(i64, @intCast(x.line)) + applier.growth;
            if (talk == .verbose or (talk == .normal and (fuzz > 0 or x.offset != 0))) {
                say.print("Hunk #{d} succeeded at {d}", .{ hunks, line });
                if (fuzz > 0) say.print(" with fuzz {d}", .{fuzz});
                if (x.offset != 0) say.print(" (offset {d} line{s})", .{ x.offset, if (x.offset == 1) "" else "s" });
                say.write(".\n");
            }
            if (fuzz > 0 or x.offset != 0) inexact = true;
            applier.change(h, x) catch |e| gaveUp(e, t);
        } else {
            failed += 1;
            if (!t.silent and (talk == .verbose or (talk == .normal and !skip)))
                say.print("Hunk #{d} {s} at {d}{s}.\n", .{ hunks, if (skip) "ignored" else "FAILED", @as(i64, @intCast(h.old)) + applier.growth, if (!skip and endingsDiffer(text, h)) " (different line endings)" else "" });
            kept_rejects.append(a, .{ .hunk = h, .shift = applier.growth }) catch core.oom();
        }
    }

    if (failed > 0) status = @max(status, 1);
    const result: ?[]const u8 = if (skip) null else applier.finish() catch |e| gaveUp(e, t);
    if (result) |b| if (b.len > 0 and output_file == null and goesAway(f)) {
        if (talk != .silent) say.print("Not deleting file {f} as content differs from patch\n", .{core.qf(t.path.?)});
        status = @max(status, 1);
    };
    if (failed > 0 and !t.silent) {
        say.print("{d} out of {d} hunk{s} {s}", .{ failed, hunks, if (hunks == 1) "" else "s", if (skip) "ignored" else "FAILED" });
        if (t.path) |path| if (!dry) saveRejects(f, path, t.trust, kept_rejects.items);
        say.byte('\n');
    }
    if (skip) {
        if (hunks == 0 and t.path == null) status = @max(status, 1);
        return;
    }
    if (hunks > 0 and failed == hunks and t.source == null) {
        if (output_file != null) return addOutput(text.bytes, t.old);
        // Nothing changes, but a backup is made if one was asked for.
        const keep = backup or (if_mismatch orelse !posix);
        if (t.copy_of != null) return if (t.old != null and keep) decideBackup(t);
        // There is nothing left to differ from the patch.
        if (t.old != null and text.bytes.len == 0 and (goesAway(f) or remove_empty)) decide(t.path.?, t.trust, null, keep, true) else if (t.old != null and keep) decideBackup(t);
        return;
    }
    hunks_seen = hunks;
    some_failed = failed > 0;
    settle(f, t, result.?, inexact or failed > 0);
}

/// "Prereq:" in a patch gives a word that the file has if it is the right version.
fn checkWord(word: []const u8, bytes: []const u8) void {
    var it = std.mem.tokenizeAny(u8, bytes, " \t\n\r\x0b\x0c");
    while (it.next()) |x| if (std.mem.eql(u8, x, word)) {
        if (talk == .verbose) say.print("Good.  This file appears to be the {f} version.\n", .{Shown{ .s = word }});
        return;
    };
    if (force) {
        if (talk != .silent) say.print("Warning: this file doesn't appear to be the {f} version -- patching anyway.\n", .{Shown{ .s = word }});
        return;
    }
    if (batch) fatal("This file doesn't appear to be the {f} version -- aborting.", .{Shown{ .s = word }});
    say.print("This file doesn't appear to be the {f} version", .{Shown{ .s = word }});
    if (ask(" -- patch anyway? [n] ") != 'y') fatal("aborted", .{});
}

/// Whether a hunk holds all of a file that does not exist before.
fn makesFile(f: patch.File, h: patch.Hunk) bool {
    return f.absent[@intFromBool(reverse)] == .yes and h.old_count == 0;
}

/// Whether the lines a hunk looks for end in CR LF and those of the file in LF alone, or
/// the other way round.
fn endingsDiffer(text: diff.Text, h: patch.Hunk) bool {
    if (text.count() == 0) return false;
    const have = std.mem.endsWith(u8, text.line(0), "\r\n");
    for (h.lines) |l| {
        if (l.op != .add and std.mem.endsWith(u8, l.text, "\r\n") != have) return true;
    }
    return false;
}

fn verb() []const u8 {
    return if (dry) "checking" else "patching";
}

fn announce(f: patch.File, t: Target) void {
    if (talk == .silent) return;
    const link = if (f.git) |g| isLinkMode(g.modes[0]) or isLinkMode(g.modes[1]) else false;
    say.print("{s} {s} {f}", .{ verb(), if (link) "symbolic link" else "file", core.qf(output_file orelse t.path.?) });
    if (output_file != null) say.print(" (read from {f})", .{core.qf(t.path.?)});
    if (t.source) |s| say.print(" ({s}{s} from {f})", .{
        if (t.already_moved) "already " else "",
        if (f.git.?.move == .copy) "copied" else "renamed",
        core.qf(s),
    });
    say.byte('\n');
}

fn find(x: *patch.apply.Applier, h: patch.Hunk, fuzz: usize, t: Target) ?patch.apply.Place {
    return x.find(h, fuzz) catch |e| gaveUp(e, t);
}

fn gaveUp(e: patch.apply.Error, t: Target) noreturn {
    switch (e) {
        error.OutOfMemory => core.oom(),
        error.TooMuchWork => fatal("finding the hunks in file {f} takes too long", .{core.qf(t.path.?)}),
    }
}

fn isLinkMode(m: ?u32) bool {
    return (m orelse return false) & 0o170000 == 0o120000;
}

fn decideBackup(t: Target) void {
    if (dry) return;
    commitAll();
    const x: Pending = .{ .path = core.dupe(t.path.?), .trust = t.trust, .now = t.old, .want_backup = true };
    const p = safe.enter(x.path, x.trust, false) catch return;
    defer p.close();
    keepOriginal(x, p, true) catch |e| fatal("Can't create a backup of file {f} : {s}", .{ core.qf(x.path), core.errno.message(e) });
}

/// Whether the file is to be removed because the patch says that there is none
/// afterwards. POSIX leaves an empty one.
fn goesAway(f: patch.File) bool {
    return (!posix or remove_empty) and f.absent[1 - @as(usize, @intFromBool(reverse))] == .yes;
}

/// Exact copies that a reversed git patch takes away once all of it has been read.
const Copy = struct { path: []const u8, original: []const u8, want_backup: bool };
var copies: std.ArrayListUnmanaged(Copy) = .empty;

fn removeCopies() void {
    for (copies.items) |c| {
        const now = current(c.path, .patch) catch null orelse continue;
        const original_now = current(c.original, .patch) catch null;
        if (original_now != null and std.mem.eql(u8, now.bytes, original_now.?.bytes)) {
            decide(c.path, .patch, null, c.want_backup, true);
            continue;
        }
        if (talk != .silent) say.print("Not deleting file {f} as content differs from patch\n", .{core.qf(c.path)});
        status = @max(status, 1);
    }
    copies.clearRetainingCapacity();
}

/// How the hunks of the current file went.
var hunks_seen: usize = 0;
var some_failed = false;

/// Decide the new state of the file.
fn settle(f: patch.File, t: Target, bytes: []const u8, inexact: bool) void {
    const path = t.path.?;
    if (output_file != null) return addOutput(bytes, t.old);
    if (t.copy_of) |original_path| {
        const want = backup or (inexact and (if_mismatch orelse !posix));
        if (t.old == null or some_failed) return;
        // With hunks it is known to be the copy by their fitting. Without, its contents
        // must be those of the original, which a later part of the patch may still undo.
        if (hunks_seen > 0) return decide(path, t.trust, null, want, true);
        copies.append(gpa, .{ .path = core.dupe(path), .original = core.dupe(original_path), .want_backup = want }) catch core.oom();
        return;
    }
    const from = @intFromBool(reverse);
    const to = 1 - from;
    const want_backup = backup or (inexact and (if_mismatch orelse !posix));
    if (bytes.len == 0 and (goesAway(f) or remove_empty)) {
        if (t.old != null or findPending(path) != null) decide(path, t.trust, null, want_backup, true);
        return;
    }
    const git = f.git orelse patch.File.Git{};
    const new_mode = git.modes[to];
    var now: safe.Content = .{
        .bytes = gpa.dupe(u8, bytes) catch core.oom(),
        .mode = if (t.old) |c| c.mode else 0o666 & ~umask,
        .link = if (t.old) |c| c.link else false,
        .owner = if (t.old) |c| c.owner else null,
    };
    if (new_mode) |m| {
        now.link = isLinkMode(m);
        const old_mode = git.modes[from];
        if (!now.link and (t.old == null or old_mode == null or old_mode.? != m)) now.mode = m & 0o777 & ~(if (t.old == null) umask else 0);
    }
    if (now.link and !safe.linkStaysInside(path, now.bytes)) {
        say.print("Symbolic link {f} would lead outside -- skipping patch\n", .{core.qf(path)});
        status = @max(status, 1);
        return;
    }
    if (t.source) |s| if (!t.already_moved and git.move == .rename) {
        // Another part of the same patch may have put a new file there.
        const taken = if (findPending(s)) |x| x.now != null and !freshSource(s) else false;
        if (!taken) decide(s, .patch, null, want_backup, true);
    };
    decide(path, t.trust, now, want_backup, false);
}

/// Whether a pending file is only there because this patch made it, so that a rename
/// of it moves that very file.
fn freshSource(path: []const u8) bool {
    return (safe.read(gpa, path, .patch) catch return false) == null;
}

var gathered: std.ArrayListUnmanaged(u8) = .empty;

/// The rights that every file in the output has.
var gathered_mode: u32 = 0o777;

fn addOutput(bytes: []const u8, from: ?safe.Content) void {
    if (from) |c| gathered_mode &= c.mode | 0o700;
    gathered.appendSlice(gpa, bytes) catch core.oom();
}

fn finishOutput() void {
    const f = output_file orelse return;
    if (dry) return;
    if (std.mem.eql(u8, f, "-")) return out.write(gathered.items);
    writeUser(f, gathered.items);
}

fn writeUser(path: []const u8, bytes: []const u8) void {
    if (writeSpecial(path, bytes)) return;
    const p = safe.enter(path, .user, true) catch |e| cantCreate(path, e);
    defer p.close();
    var c: safe.Content = .{ .bytes = bytes, .mode = 0o666 & ~umask & gathered_mode };
    // A file that is there keeps its rights and owner.
    if (sys.statAt(p.dir, p.leaf, .nofollow) catch null) |st| if (st.isReg()) {
        c.mode = st.perm();
        c.owner = .{ st.uid, st.gid };
    };
    safe.write(p, c) catch |e| cantCreate(path, e);
}

/// Write to a device or pipe the user named. False if it is none.
fn writeSpecial(path: []const u8, bytes: []const u8) bool {
    const fd = (safe.special(path) catch |e| cantCreate(path, e)) orelse return false;
    defer sys.close(fd);
    sys.writeAll(fd, bytes) catch |e| fatal("write error : {s}", .{core.errno.message(e)});
    return true;
}

fn cantCreate(path: []const u8, e: sys.Error) noreturn {
    fatal("Can't create file {f} : {s}", .{ core.qf(path), core.errno.message(e) });
}

// ── Rejects ─────────────────────────────────────────────────────────────────

const Rejected = struct { hunk: patch.Hunk, shift: i64 };

fn saveRejects(f: patch.File, target: []const u8, target_trust: safe.Trust, list: []const Rejected) void {
    if (reject_file) |r| if (std.mem.eql(u8, r, "-")) return;
    const base = output_file orelse target;
    const path = reject_file orelse std.mem.concat(core.arena, u8, &.{ base, ".rej" }) catch core.oom();
    const trust: safe.Trust = if (reject_file != null or output_file != null) .user else target_trust;
    say.print(" -- saving rejects to file {f}", .{core.qf(path)});
    var w: std.Io.Writer.Allocating = .init(file_state.allocator());
    writeRejects(&w.writer, f, list) catch core.oom();

    const got = rejects.getOrPut(core.arena, path) catch core.oom();
    if (!got.found_existing) got.value_ptr.* = .empty;
    got.value_ptr.appendSlice(gpa, w.written()) catch core.oom();
    if (reject_file != null and writeSpecial(path, w.written())) return;
    const p = safe.enter(path, trust, true) catch |e| cantCreate(path, e);
    defer p.close();
    safe.write(p, .{ .bytes = got.value_ptr.items, .mode = 0o666 & ~umask }) catch |e| cantCreate(path, e);
}

fn writeRejects(w: *std.Io.Writer, f: patch.File, list: []const Rejected) !void {
    const unified = (reject_format orelse f.format) == .unified;
    // It is not used, nor kept, where the header names both files.
    if (f.index) |x| if (operand != null or posix or !namesBoth(f)) if (stripped(x)) |path| try w.print("Index: {s}{s}\n", .{ path, x.rest });
    const marks: [2][]const u8 = if (unified) .{ "---", "+++" } else .{ "***", "---" };
    for (marks, [2]usize{ @intFromBool(reverse), 1 - @as(usize, @intFromBool(reverse)) }) |m, k| {
        const n = f.names[k] orelse patch.Name{ .path = "/dev/null" };
        try w.print("{s} ", .{m});
        const path = stripped(n);
        try quoted(w, path orelse "/dev/null");
        const gone = path == null and !std.mem.eql(u8, n.path, "/dev/null");
        try w.print("{s}\n", .{if (gone) "" else n.rest});
    }
    for (list) |r| if (unified) try patch.reject.unified(w, r.hunk, r.shift) else try patch.reject.context(w, r.hunk, r.shift);
}

/// A name that can be read back: in quotes if it holds anything unusual.
fn quoted(w: *std.Io.Writer, name: []const u8) !void {
    for (name) |c| {
        if (c <= ' ' or c == '"' or c == '\\' or c == 0x7f) break;
    } else return w.writeAll(name);
    try w.writeByte('"');
    for (name) |c| {
        if (c == '"' or c == '\\') {
            try w.writeAll(&.{ '\\', c });
        } else if (c < ' ' or c == 0x7f) {
            try w.print("\\{o:0>3}", .{c});
        } else try w.writeByte(c);
    }
    try w.writeByte('"');
}

// ── Which file ──────────────────────────────────────────────────────────────

/// A name without its leading components, or null if it has too few.
fn stripped(n: patch.Name) ?[]const u8 {
    if (std.mem.eql(u8, n.path, "/dev/null")) return null;
    const want = strip orelse {
        const t = n.path;
        return if (std.mem.lastIndexOfScalar(u8, t, '/')) |i| t[i + 1 ..] else t;
    };
    var left = if (n.bare) want -| 1 else want;
    var s = n.path;
    while (left > 0) : (left -= 1) {
        const i = std.mem.indexOfScalar(u8, s, '/') orelse return null;
        s = std.mem.trimStart(u8, s[i..], "/");
    }
    return if (s.len == 0) null else s;
}

/// The name of a side if it may be used; a dangerous one is noted.
fn usable(n: ?patch.Name, told: *std.ArrayListUnmanaged([]const u8)) ?[]const u8 {
    const s = stripped(n orelse return null) orelse return null;
    if (safe.acceptable(s)) return plain(s);
    for (told.items) |x| if (std.mem.eql(u8, x, s)) return null;
    told.append(core.arena, s) catch core.oom();
    return null;
}

/// The name without "." and doubled slashes, so that a file has only one.
fn plain(s: []const u8) ?[]const u8 {
    const b = core.alloc(u8, s.len);
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, s, '/');
    while (it.next()) |c| {
        if (std.mem.eql(u8, c, ".")) continue;
        if (n > 0) {
            b[n] = '/';
            n += 1;
        }
        @memcpy(b[n..][0..c.len], c);
        n += c.len;
    }
    return if (n == 0) null else b[0..n];
}

const Candidate = struct {
    path: []const u8,
    exists: bool = false,
    empty: bool = true,
    link: bool = false,
    /// Folders that would have to be made.
    new_dirs: usize = 0,
};

fn namesBoth(f: patch.File) bool {
    for (f.names) |n| if (stripped(n orelse return false) == null) return false;
    return true;
}

fn choose(f: patch.File) Target {
    if (operand) |path| {
        var t: Target = .{ .path = path, .trust = .user };
        t.old = readTarget(path, .user, f, &t.refused);
        if (!t.refused) _ = mayBeReversed(f, path, t.old == null, if (t.old) |c| c.bytes.len == 0 else true);
        return t;
    }
    var told: std.ArrayListUnmanaged([]const u8) = .empty;
    if (f.git) |g| if (g.move != .none) if (moving(f, g, &told)) |t| return t;

    var list: [3]?Candidate = .{ null, null, null };
    // "Index:" counts only where the header does not name both files.
    const both = !posix and namesBoth(f);
    for (&list, [3]?patch.Name{ f.names[0], f.names[1], if (both) null else f.index }) |*c, n| {
        const path = usable(n, &told) orelse continue;
        var x: Candidate = .{ .path = path };
        const up = above(path);
        if (up == .file_there) return invalidName(path);
        if (findPending(path)) |now| {
            x.exists = now.now != null;
            x.empty = if (now.now) |y| y.bytes.len == 0 else true;
            x.link = if (now.now) |y| y.link else false;
        } else if (up == .nothing) {
            const p = safe.enter(path, .patch, false) catch |e| {
                if (e == error.ELOOP) return invalidName(path);
                x.new_dirs = missingDirs(path);
                c.* = x;
                continue;
            };
            defer p.close();
            if (sys.statAt(p.dir, p.leaf, .nofollow)) |st| {
                x.exists = !st.isDir();
                x.empty = st.size == 0;
                x.link = st.isLink();
            } else |_| {}
        }
        c.* = x;
    }
    if (list[0] == null and list[1] == null and list[2] == null) for (told.items) |s|
        say.print("Ignoring potentially dangerous file name {f}\n", .{core.qf(s)});
    var pick: ?Candidate = null;
    if (posix) {
        for (list) |c| if (c != null and c.?.exists) {
            pick = c;
            break;
        };
        if (pick == null) return .{ .lost = true };
    } else pick = best(list, .exists);
    // What "Index:" says matters for files that exist; for others the header goes first.
    if (pick == null and (list[0] != null or list[1] != null)) list[2] = null;
    const last = list[2] orelse list[1] orelse list[0];
    if (last) |l| if (!posix) {
        const x = pick orelse l;
        if (!x.link and mayBeReversed(f, x.path, pick == null, pick == null or x.empty) and pick == null) pick = l;
    };
    if (pick == null and (f.absent[@intFromBool(reverse)] != .no or apply_anyway)) pick = best(list, .fewest_dirs);
    if (skip) return .{};
    const c = pick orelse {
        return .{ .lost = true };
    };
    var t: Target = .{ .path = c.path };
    t.old = readTarget(c.path, .patch, f, &t.refused);
    return t;
}

/// A name that leads through a link or a file.
fn invalidName(path: []const u8) Target {
    say.print("Invalid file name {f} -- skipping patch\n", .{core.qf(path)});
    status = @max(status, 1);
    return .{ .refused = true, .silent = true };
}

fn missingDirs(path: []const u8) usize {
    var n = std.mem.count(u8, path, "/");
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, i, '/')) |k| : (i = k + 1) {
        const p = safe.enter(core.join(path[0..k], "x"), .patch, false) catch break;
        p.close();
        n -= 1;
    }
    return n;
}

/// The name with the fewest components, then the shortest last one, then the shortest.
fn best(list: [3]?Candidate, how: enum { exists, fewest_dirs }) ?Candidate {
    var least: usize = std.math.maxInt(usize);
    if (how == .fewest_dirs) for (list) |c| if (c) |x| {
        least = @min(least, x.new_dirs);
    };
    var found: ?Candidate = null;
    for (list) |c| {
        const x = c orelse continue;
        if (if (how == .exists) !x.exists else x.new_dirs != least) continue;
        const y = found orelse {
            found = x;
            continue;
        };
        const key = struct {
            fn f(s: []const u8) [3]usize {
                const i = if (std.mem.lastIndexOfScalar(u8, s, '/')) |k| k + 1 else 0;
                return .{ std.mem.count(u8, s, "/"), s.len - i, s.len };
            }
        }.f;
        if (std.mem.order(usize, &key(x.path), &key(y.path)) == .lt) found = x;
    }
    return found;
}

/// A copy or rename of git's. Null if it is not clear between which files.
fn moving(f: patch.File, g: patch.File.Git, told: *std.ArrayListUnmanaged([]const u8)) ?Target {
    const from = @intFromBool(reverse);
    const source = usable(f.names[from], told) orelse return null;
    const path = usable(f.names[1 - from], told) orelse return null;
    if (std.mem.eql(u8, source, path)) return null;
    if (g.move == .copy and reverse) {
        // Undoing a copy takes the copy away and leaves the original alone. In a reversed
        // patch the copy is the "source".
        var t: Target = .{ .path = source, .copy_of = path };
        t.old = readTarget(source, .patch, f, &t.refused);
        return t;
    }
    var t: Target = .{ .path = path, .source = source };
    var gone = false;
    // The source as it was before this patch, which may have changed it already.
    t.old = original(source, f, &t.refused, &gone);
    if (gone) {
        const there = readTarget(path, .patch, f, &t.refused) orelse return null;
        t.old = there;
        t.already_moved = true;
    }
    return t;
}

fn original(path: []const u8, f: patch.File, refused: *bool, gone: *bool) ?safe.Content {
    if (above(path) == .file_there) return readTarget(path, .patch, f, refused);
    const c = safe.read(gpa, path, .patch) catch return readTarget(path, .patch, f, refused);
    if (c) |x| return x;
    if (findPending(path)) |x| if (x.now) |y| return y;
    gone.* = true;
    return null;
}

/// Contents of the file to patch; null if it does not exist or is refused.
fn readTarget(path: []const u8, trust: safe.Trust, f: patch.File, refused: *bool) ?safe.Content {
    const c = current(path, trust) catch |e| {
        refused.* = true;
        switch (e) {
            error.ELOOP => say.print("Invalid file name {f} -- skipping patch\n", .{core.qf(path)}),
            error.EINVAL, error.EISDIR => notRegular(path),
            else => say.print("Can't open file {f} : {s}\n", .{ core.qf(path), core.errno.message(e) }),
        }
        status = @max(status, 1);
        return null;
    } orelse return null;
    // A link is patched only as a link, by a patch that says so.
    const as_link = if (f.git) |g| isLinkMode(g.modes[@intFromBool(reverse)]) else false;
    if (c.link != as_link) {
        refused.* = true;
        if (c.link) notRegular(path) else say.print("File {f} is not a symbolic link -- refusing to patch\n", .{core.qf(path)});
        return null;
    }
    if (!c.link and c.mode & 0o222 == 0 and read_only != .ignore) {
        if (read_only == .fail) refused.* = true;
        if (talk != .silent or refused.*) say.print("File {f} is read-only; {s}\n", .{ core.qf(path), if (refused.*) "refusing to patch" else "trying to patch anyway" });
        if (refused.*) return null;
    }
    return c;
}

fn notRegular(path: []const u8) void {
    say.print("File {f} is not a regular file -- refusing to patch\n", .{core.qf(path)});
    status = @max(status, 1);
}

fn leadingText(f: patch.File) void {
    if (f.lead.len == 0) return;
    say.write("The text leading up to this was:\n--------------------------\n");
    var it = std.mem.splitScalar(u8, std.mem.cutSuffix(u8, f.lead, "\n") orelse f.lead, '\n');
    while (it.next()) |l| say.print("|{f}\n", .{Shown{ .s = std.mem.cutSuffix(u8, l, "\r") orelse l }});
    say.write("--------------------------\n");
}

fn notFound(f: patch.File) void {
    if (talk != .silent) say.print("can't find file to patch at input line {d}\n", .{f.at});
    if (f.lead.len > 0 and talk != .silent)
        say.print("Perhaps you {s} -p or --strip option?\n", .{if (strip == null) "should have used the" else "used the wrong"});
}

fn askForFile() void {
    if (!force and !batch) {
        // Without a terminal the answers are empty ones, as with GNU.
        _ = ask("File to patch: ");
        _ = ask("Skip this patch? [y] ");
        if (talk != .silent) say.write("Skipping patch.\n");
    } else say.write("No file to patch.  Skipping patch.\n");
    skip = true;
}

// ── Questions ───────────────────────────────────────────────────────────────

/// Compare what the patch says about the file before it with what is there. Whether it
/// seems the wrong way round; `reverse` is then changed if the user agrees.
fn mayBeReversed(f: patch.File, path: []const u8, absent: bool, empty: bool) bool {
    const r = @intFromBool(reverse);
    const says = @intFromEnum(f.absent[r ^ @as(u1, @intFromBool(empty))]);
    if (@intFromBool(!empty) >= says) return false;
    // An empty file may be made or taken away if the patch is about an empty file.
    const k = r ^ @as(u1, @intFromBool(absent));
    if (empty and f.absent[k] == .maybe and f.absent[1 - k] == .yes) return false;
    if (mayReverse("The next patch{s} would {s} the file {f},\nwhich {s}!", .{
        if (reverse) ", when reversed," else "",
        if (absent) "delete" else if (empty) "empty out" else "create",
        core.qf(path),
        if (absent) "does not exist" else if (empty) "is already empty" else "already exists",
    })) reverse = !reverse;
    return true;
}

fn mayReverse(comptime fmt: []const u8, args: anytype) bool {
    if (forward or !force or talk != .silent) say.print(fmt ++ "  ", args);
    if (forward) {
        say.write("Skipping patch.\n");
        skip = true;
        return false;
    }
    if (force) {
        if (talk != .silent) say.write("Applying it anyway.\n");
        apply_anyway = true;
        return false;
    }
    if (batch) {
        say.write(if (reverse) "Ignoring -R.\n" else "Assuming -R.\n");
        return true;
    }
    if (ask(if (reverse) "Ignore -R? [n] " else "Assume -R? [n] ") == 'y') return true;
    if (ask("Apply anyway? [n] ") != 'y') {
        if (talk != .silent) say.write("Skipping patch.\n");
        skip = true;
    } else apply_anyway = true;
    return false;
}

/// Ask on the terminal. The first letter of the answer, or 0.
fn ask(question: []const u8) u8 {
    say.write(question);
    say.flush();
    const fd = sys.open("/dev/tty", .{ .noctty = true }) catch {
        say.byte('\n');
        return 0;
    };
    defer sys.close(fd);
    var first: u8 = 0;
    var c: [1]u8 = undefined;
    var n: usize = 0;
    while ((sys.read(fd, &c) catch 0) == 1 and c[0] != '\n') : (n += 1) {
        if (n == 0) first = c[0];
    } else if (c[0] != '\n') say.byte('\n');
    return first;
}
