//! ztree - show directories as a tree, as tree 2.2 does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const fs = core.fs;
const Colors = @import("colors.zig");
const pattern = @import("pattern.zig");
const Ignore = @import("ignore.zig");

pub const std_options = core.std_options;

const usage_text =
    \\usage: ztree [-acdfghilnpqrstuvxACDFJQNSUX] [-L level] [-o filename]
    \\       [-P pattern] [-I pattern] [--gitignore] [--gitfile[=]file]
    \\       [--matchdirs] [--metafirst] [--ignore-case] [--inodes] [--device]
    \\       [--sort[=]name] [--dirsfirst] [--filesfirst] [--filelimit[=]#] [--si]
    \\       [--du] [--prune] [--charset[=]X] [--timefmt[=]format] [--noreport]
    \\       [--hyperlink] [--scheme[=]schema] [--authority[=]host]
    \\       [--version] [--help] [--] [directory ...]
    \\
;

const help = usage_text ++
    \\  ------- Listing options -------
    \\  -a            All files are listed.
    \\  -d            List directories only.
    \\  -l            Follow symbolic links like directories.
    \\  -f            Print the full path prefix for each file.
    \\  -x            Stay on current filesystem only.
    \\  -L level      Descend only level directories deep.
    \\  -P pattern    List only those files that match the pattern given.
    \\  -I pattern    Do not list files that match the given pattern.
    \\  --gitignore   Filter by using .gitignore files.
    \\  --gitfile X   Explicitly read a gitignore file.
    \\  --ignore-case Ignore case when pattern matching.
    \\  --matchdirs   Include directory names in -P pattern matching.
    \\  --metafirst   Print meta-data at the beginning of each line.
    \\  --prune       Prune empty directories from the output.
    \\  --noreport    Turn off file/directory count at end of tree listing.
    \\  --charset X   Use charset X for indentation line output.
    \\  --filelimit # Do not descend dirs with more than # files in them.
    \\  -o filename   Output to file instead of stdout.
    \\  ------- File options -------
    \\  -q            Print non-printable characters as '?'.
    \\  -N            Print non-printable characters as is.
    \\  -Q            Quote filenames with double quotes.
    \\  -p            Print the protections for each file.
    \\  -u            Displays file owner or UID number.
    \\  -g            Displays file group owner or GID number.
    \\  -s            Print the size in bytes of each file.
    \\  -h            Print the size in a more human readable way.
    \\  --si          Like -h, but use in SI units (powers of 1000).
    \\  --du          Compute size of directories by their contents.
    \\  -D            Print the date of last modification or (-c) status change.
    \\  --timefmt fmt Print and format time according to the format fmt.
    \\  -F            Appends '/', '=', '*', '@', '|' or '>' as per ls -F.
    \\  --inodes      Print inode number of each file.
    \\  --device      Print device ID number to which each file belongs.
    \\  ------- Sorting options -------
    \\  -v            Sort files alphanumerically by version.
    \\  -t            Sort files by last modification time.
    \\  -c            Sort files by last status change time.
    \\  -U            Leave files unsorted.
    \\  -r            Reverse the order of the sort.
    \\  --dirsfirst   List directories before files (-U disables).
    \\  --filesfirst  List files before directories (-U disables).
    \\  --sort X      Select sort: name,version,size,mtime,ctime,none.
    \\  ------- Graphics options -------
    \\  -i            Don't print indentation lines.
    \\  -A            Print ANSI lines graphic indentation lines.
    \\  -S            Print with CP437 (console) graphics indentation lines.
    \\  -n            Turn colorization off always (-C overrides).
    \\  -C            Turn colorization on always.
    \\  ------- XML/JSON/HYPERLINK options -------
    \\  -X            Prints out an XML representation of the tree.
    \\  -J            Prints out an JSON representation of the tree.
    \\  --hyperlink   Turn on OSC 8 terminal hyperlinks.
    \\  --scheme X    Set OSC 8 hyperlink scheme, default file://
    \\  --authority X Set OSC 8 hyperlink authority/hostname.
    \\  ------- Miscellaneous options -------
    \\  --version     Print version and exit.
    \\  --help        Print usage and this help message and exit.
    \\  --            Options processing terminator.
    \\
    \\Not supported: -H and other HTML options, -R, --info, --infofile, --fromfile,
    \\--fromtabfile, --fflinks and --opt-toggle.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "ztree", help, run);
}

const Sort = enum { name, version, size, mtime, ctime, none };
const Form = enum { text, json, xml };

/// One line of the result.
const Item = struct {
    level: usize,
    name: []const u8,
    path: []const u8,
    st: sys.Stat,
    /// Of a link: the text of it, and what it leads to, unless it dangles.
    target: ?[]const u8 = null,
    aim: ?sys.Stat = null,
    last: bool,
    /// Why nothing is shown below it.
    note: ?[]const u8 = null,
    broken: bool = false,
    /// Its contents were looked at.
    entered: bool = false,
    /// Matched -P itself, which spares it from --prune.
    wanted: bool = false,
    gone: bool = false,
    size: u64,

    fn isDir(x: *const Item) bool {
        return x.st.isDir() or (x.aim != null and x.aim.?.isDir());
    }
};

const Tree = struct {
    all: bool = false,
    dirs_only: bool = false,
    follow: bool = false,
    full: bool = false,
    one_fs: bool = false,
    depth: ?usize = null,
    match: std.ArrayListUnmanaged([]const u8) = .empty,
    hide: std.ArrayListUnmanaged([]const u8) = .empty,
    fold: bool = false,
    match_dirs: bool = false,
    limit: usize = 0,
    sort: Sort = .name,
    reverse: bool = false,
    group: enum { no, dirs, files } = .no,
    prune: bool = false,
    du: bool = false,
    ignore: ?Ignore = null,

    dirs: u64 = 0,
    files: u64 = 0,
    bytes: u64 = 0,
    status: u8 = 0,
    show: *Show,

    seen: std.AutoHashMapUnmanaged([2]u64, void) = .empty,
    /// The level the names now being arranged are on.
    inner: usize = 0,
    /// Set when a directory came to more entries than --filelimit allows.
    over: ?usize = null,
    /// By level: below a directory that itself matched -P everything shows.
    free: std.ArrayListUnmanaged(bool) = .empty,
    /// The top counts as a directory once something is found in it.
    top: bool = false,
    /// With --du and --prune nothing can be shown until all is known.
    hold: bool = false,
    held: std.ArrayListUnmanaged(Item) = .empty,

    // ── Choosing names ──────────────────────────────────────────────────────

    const Cand = struct { name: []const u8, st: ?sys.Stat = null, dir: bool = false };

    fn arrange(context: *anyopaque, dir: sys.fd_t, path: []const u8, names: [][]const u8) [][]const u8 {
        const t: *Tree = @ptrCast(@alignCast(context));
        const free = t.free.items[t.inner - 1];
        if (t.ignore) |*g| g.enter(t.inner - 1, dir, path);
        const look = t.dirs_only or t.match.items.len > 0 or t.hide.items.len > 0 or t.group != .no or t.ignore != null or
            t.sort == .size or t.sort == .mtime or t.sort == .ctime;
        var mem: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer mem.deinit();
        const list = mem.allocator().alloc(Cand, names.len) catch core.oom();
        var n: usize = 0;
        for (names) |name| {
            if (!t.all and name[0] == '.') continue;
            var c: Cand = .{ .name = name };
            if (look) {
                c.st = sys.statAt(dir, name, .nofollow) catch null;
                if (c.st) |s| c.dir = s.isDir() or (s.isLink() and if (sys.statAt(dir, name, .follow)) |a| a.isDir() else |_| false);
                if (t.dirs_only and !c.dir) continue;
                if (t.matches(t.hide.items, name, c.dir)) continue;
                const real = c.st != null and c.st.?.isDir();
                if (t.match.items.len > 0 and !real and !free and !t.matches(t.match.items, name, c.dir)) continue;
                if (t.ignore) |*g| if (g.hides(path, name, c.dir)) continue;
            }
            list[n] = c;
            n += 1;
        }
        if (t.limit > 0 and n > t.limit) {
            t.over = n;
            return names[0..0];
        }
        if (t.sort != .none) std.mem.sort(Cand, list[0..n], t, before);
        for (list[0..n], names[0..n]) |c, *x| x.* = c.name;
        return names[0..n];
    }

    fn matches(t: *const Tree, list: []const []const u8, name: []const u8, dir: bool) bool {
        for (list) |p| if (pattern.match(p, name, dir, t.fold)) return true;
        return false;
    }

    fn before(t: *Tree, a: Cand, b: Cand) bool {
        if (t.group != .no and a.dir != b.dir) return a.dir == (t.group == .dirs);
        const o = t.order(a, b);
        return if (t.reverse) o == .gt else o == .lt;
    }

    fn order(t: *Tree, a: Cand, b: Cand) std.math.Order {
        const none: sys.Time = .{};
        const o: std.math.Order = switch (t.sort) {
            .size => std.math.order(if (b.st) |s| s.size else 0, if (a.st) |s| s.size else 0),
            .mtime => (if (a.st) |s| s.mtime else none).order(if (b.st) |s| s.mtime else none),
            .ctime => (if (a.st) |s| s.ctime else none).order(if (b.st) |s| s.ctime else none),
            .version => versions(a.name, b.name),
            else => .eq,
        };
        return if (o == .eq) sys.collate(a.name, b.name) else o;
    }

    // ── Walking ─────────────────────────────────────────────────────────────

    fn operand(t: *Tree, op: []const u8) void {
        var w: fs.Walk = .{
            .operands = &.{op},
            .recurse = true,
            .follow = if (t.follow) .always else .operands,
            .arrange = .{ .context = t, .call = arrange },
        };
        t.seen.clearRetainingCapacity();
        t.free.clearRetainingCapacity();
        t.held.clearRetainingCapacity();
        t.top = false;
        t.hold = t.du or (t.prune and !t.dirs_only);
        var dev: u64 = 0;
        while (w.next()) |e| {
            // The names of the last directory shown were read just now.
            t.settle();
            if (e.level == 0 and (e.kind == .no_stat or e.kind == .node)) return t.stranger(op);
            switch (e.kind) {
                // It went away since its name was read.
                .no_stat, .post => continue,
                .unreadable => {
                    t.status = 2;
                    t.remark("error opening dir");
                    continue;
                },
                else => {},
            }
            const root = e.level == 0;
            const mine = if (e.followed and !root) sys.statAt(e.dir, e.name, .nofollow) catch e.st else e.st;
            var x: Item = .{
                .level = e.level,
                .name = if (!root) (if (t.full) e.path else e.name) else if (t.full) trimmed(op) else op,
                .path = e.path,
                .st = mine,
                .last = !w.more(),
                .size = mine.size,
            };
            var text: [65536]u8 = undefined;
            if (mine.isLink()) {
                x.target = sys.readlinkAt(e.dir, e.name, &text) catch "";
                x.aim = sys.statAt(e.dir, e.name, .follow) catch null;
            }
            if (t.match_dirs and x.isDir()) x.wanted = t.matches(t.match.items, e.name, true);
            if (root) dev = e.st.dev();
            const again = again: {
                if (e.kind != .pre and e.kind != .cycle) break :again false;
                if (e.kind == .cycle) break :again mine.isLink();
                if (!t.follow) break :again false;
                const g = t.seen.getOrPut(core.arena, .{ e.st.dev(), e.st.ino }) catch core.oom();
                break :again g.found_existing and mine.isLink();
            };
            const deep = t.depth != null and e.level >= t.depth.?;
            x.entered = e.kind == .pre and !again and !deep and !(t.one_fs and e.st.dev() != dev);
            if (again and !deep) x.note = "recursive, not followed";
            if (x.entered) {
                t.inner = e.level + 1;
                t.free.items.len = @min(t.free.items.len, e.level);
                const above = e.level > 0 and t.free.items[e.level - 1];
                t.free.append(core.arena, above or x.wanted) catch core.oom();
            } else if (e.kind == .pre) w.skip();
            if (t.hold) {
                x.name = core.dupe(x.name);
                x.path = core.dupe(x.path);
                if (x.target) |s| x.target = core.dupe(s);
                t.held.append(core.arena, x) catch core.oom();
            } else t.put(&x);
        }
        t.settle();
        if (t.hold) t.release();
        t.show.close(0);
    }

    /// An operand that is no directory. If it is there it counts as a file.
    fn stranger(t: *Tree, op: []const u8) void {
        const there = if (sys.lstat(op)) |_| true else |_| false;
        if (there) t.files += 1 else t.status = 2;
        var x: Item = .{ .level = 0, .name = op, .path = op, .st = std.mem.zeroes(sys.Stat), .last = true, .size = 0 };
        x.st.mode = sys.S.IFDIR;
        x.broken = true;
        x.note = "error opening dir";
        t.show.item(&x);
        t.show.note(x.note.?);
        t.show.close(0);
    }

    fn settle(t: *Tree) void {
        const n = t.over orelse return;
        t.over = null;
        if (t.inner == 1) t.dirs += 1;
        t.remark(std.fmt.allocPrint(core.arena, "{d} entries exceeds filelimit, not opening dir", .{n}) catch core.oom());
    }

    /// Say something of the item that came last.
    fn remark(t: *Tree, note: []const u8) void {
        if (t.hold) t.held.items[t.held.items.len - 1].note = note else t.show.note(note);
    }

    fn put(t: *Tree, x: *const Item) void {
        if (x.level > 0) {
            if (!t.top) t.dirs += 1;
            t.top = true;
            if (x.isDir()) t.dirs += 1 else t.files += 1;
        }
        t.show.item(x);
        if (x.note) |n| t.show.note(n);
    }

    /// Work out the sizes and what --prune leaves, then show it all.
    fn release(t: *Tree) void {
        const h = t.held.items;
        const Sum = struct { n: usize = 0, size: u64 = 0 };
        var sums: std.ArrayListUnmanaged(Sum) = .empty;
        // From the end, so that what is in a directory comes before it.
        var i = h.len;
        while (i > 0) {
            i -= 1;
            const x = &h[i];
            while (sums.items.len < x.level + 2) sums.append(core.arena, .{}) catch core.oom();
            const below = sums.items[x.level + 1];
            sums.items[x.level + 1] = .{};
            if (t.du) x.size +|= below.size;
            if (t.prune and !t.dirs_only and x.level > 0 and x.isDir() and below.n == 0 and !x.wanted) x.gone = true;
            if (x.gone) continue;
            const here = &sums.items[x.level];
            x.last = here.n == 0;
            here.n += 1;
            here.size +|= x.size;
        }
        for (h) |*x| if (!x.gone) t.put(x);
        if (h.len > 0) t.bytes +|= h[0].size;
    }
};

/// Digits in names compare as numbers; those with zeros in front as decimals, before
/// the others. This is strverscmp's order, not the one of ls -v.
fn versions(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    while (i < a.len and i < b.len and a[i] == b[i]) i += 1;
    const plain = std.math.order(if (i < a.len) a[i] else 0, if (i < b.len) b[i] else 0);
    // Go back to where the number began that the names differ in.
    var from = i;
    while (from > 0 and std.ascii.isDigit(a[from - 1])) from -= 1;
    const x = digits(a[from..]);
    const y = digits(b[from..]);
    if (x.len == 0 or y.len == 0) return plain;
    if (x[0] == '0' or y[0] == '0') {
        var zeros = from;
        while (zeros < i and a[zeros] == '0') zeros += 1;
        // The same zeros and then different digits: compare like decimals.
        if (x[0] != y[0] or zeros == i) {
            const xa = i < a.len and std.ascii.isDigit(a[i]);
            const yb = i < b.len and std.ascii.isDigit(b[i]);
            // "00" sorts before "0", as more zeros mean a smaller number.
            if (xa != yb and i > from) return if (xa) .lt else .gt;
        }
        return plain;
    }
    return if (x.len != y.len) std.math.order(x.len, y.len) else plain;
}

fn digits(s: []const u8) []const u8 {
    var n: usize = 0;
    while (n < s.len and std.ascii.isDigit(s[n])) n += 1;
    return s[0..n];
}

fn trimmed(p: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, p, "/");
    return if (t.len == 0) p[0..@min(p.len, 1)] else t;
}

// ── Showing ─────────────────────────────────────────────────────────────────

const Show = struct {
    form: Form = .text,
    lines: bool = true,
    meta_first: bool = false,
    classify: bool = false,
    inodes: bool = false,
    device: bool = false,
    prot: bool = false,
    user: bool = false,
    group: bool = false,
    size: bool = false,
    human: ?enum { binary, si } = null,
    date: bool = false,
    changed: bool = false,
    format: ?[]const u8 = null,
    quote: bool = false,
    raw: bool = false,
    question: bool = false,
    colors: ?Colors = null,
    links: ?struct { scheme: []const u8, authority: []const u8, here: []const u8 } = null,
    /// What lines are drawn with: a line that goes on, a branch, the last branch, and
    /// nothing.
    glyphs: [4][]const u8 = .{ "|   ", "|-- ", "`-- ", "    " },

    /// The glyphs are letters of the terminal's line drawing set.
    ansi: bool = false,

    now: i64 = 0,
    zone: core.time.Zone = undefined,
    names: core.users.Names = .{},

    /// What stands at each level: whether more follows it, whether its contents have
    /// begun, and what kind of element it is.
    stack: std.ArrayListUnmanaged(struct { more: bool, open: bool = false, note: bool = false, kind: []const u8 }) = .empty,
    /// Something has been written at the top already.
    any: bool = false,

    fn nl(s: *const Show) void {
        if (s.form == .text or s.lines) core.out.byte('\n');
    }
    fn indent(s: *const Show, n: usize) void {
        if (s.lines) core.out.splat(' ', n);
    }

    /// Finish what stands at `level` and below it.
    fn close(s: *Show, level: usize) void {
        const o = core.out;
        while (s.stack.items.len > level) {
            const l = s.stack.items.len - 1;
            const x = s.stack.pop().?;
            switch (s.form) {
                .text => if (!x.open) o.byte('\n'),
                .json => {
                    if (x.open) {
                        s.nl();
                        s.indent(2 * l + 2);
                        o.write("]}");
                    } else o.byte('}');
                },
                .xml => {
                    // The top is laid out as if it had contents.
                    if (l == 0 and !x.open and !x.note) o.byte('\n');
                    if (x.open or (l == 0 and !x.note)) s.indent(2 * l + 2);
                    o.print("</{s}>", .{x.kind});
                    s.nl();
                },
            }
        }
    }

    fn item(s: *Show, x: *const Item) void {
        const o = core.out;
        const l = x.level;
        const sibling = s.stack.items.len > l or (l == 0 and s.any);
        s.close(l);
        if (l > 0) {
            const up = &s.stack.items[l - 1];
            if (!up.open) {
                up.open = true;
                switch (s.form) {
                    .text => o.byte('\n'),
                    .json => o.write(",\"contents\":["),
                    .xml => if (l == 1) o.byte('\n') else s.nl(),
                }
            }
        }
        const kind = kindName(x);
        s.stack.append(core.arena, .{ .more = !x.last, .kind = kind }) catch core.oom();
        s.any = true;
        switch (s.form) {
            .text => {
                if (s.meta_first) s.meta(x);
                if (s.lines and l > 0) {
                    if (s.ansi) o.write("\x1b(0");
                    for (s.stack.items[1..l]) |a| o.write(s.glyphs[if (a.more) 0 else 3]);
                    o.write(s.glyphs[if (x.last) 2 else 1]);
                    if (s.ansi) o.write("\x1b(B");
                }
                if (!s.meta_first) s.meta(x);
                s.name(x);
            },
            .json => {
                if (sibling) o.byte(',');
                if (sibling or l > 0) s.nl();
                s.indent(2 * l + 2);
                o.print("{{\"type\":\"{s}\",\"name\":", .{kind});
                json(x.name);
                if (x.target) |t| {
                    o.write(",\"target\":");
                    json(t);
                }
                s.fields(x);
            },
            .xml => {
                s.indent(2 * l + 2);
                o.print("<{s} name=\"", .{kind});
                xml(x.name);
                if (x.target) |t| {
                    o.write("\" target=\"");
                    xml(t);
                }
                o.byte('"');
                s.fields(x);
                o.byte('>');
            },
        }
    }

    /// Why nothing more comes of the item just shown.
    fn note(s: *Show, text: []const u8) void {
        const o = core.out;
        const l = s.stack.items.len - 1;
        const top = &s.stack.items[l];
        // How deep the closing part is set differs with the reason in tree itself.
        const in = if (std.mem.startsWith(u8, text, "recursive")) 2 * l + 2 else 2 * l;
        switch (s.form) {
            .text => o.print("  [{s}]", .{text}),
            .json => {
                o.print(",\"contents\":[{{\"error\": \"{s}\"}}", .{text});
                if (l == 0) {
                    s.nl();
                    s.indent(2);
                } else s.indent(in);
                o.byte(']');
            },
            .xml => {
                o.print("<error>{s}</error>", .{text});
                if (l == 0) {
                    s.nl();
                    s.indent(2);
                } else if (in == 2 * l + 2) s.indent(in);
                top.note = true;
            },
        }
    }

    // ── Names ───────────────────────────────────────────────────────────────

    fn name(s: *Show, x: *const Item) void {
        s.one(x.name, x.path, if (s.colors) |*c| c.of(x.name, x.st, x.aim, true) else null, x.broken);
        if (x.target) |t| {
            core.out.write(" -> ");
            const code = if (s.colors) |*c| (if (x.aim) |a| c.of(t, a, null, false) else c.missing(t)) else null;
            s.one(t, x.path, code, false);
        }
        if (s.classify and !x.broken) {
            const st = x.aim orelse x.st;
            const c: u8 = switch (st.kind()) {
                sys.S.IFDIR => '/',
                sys.S.IFSOCK => '=',
                sys.S.IFIFO => '|',
                sys.S.IFREG => if (st.mode & 0o111 != 0) '*' else 0,
                else => 0,
            };
            if (c != 0 and !(x.target != null and c != '/')) core.out.byte(c);
        }
    }

    fn one(s: *Show, text: []const u8, path: []const u8, code: ?[]const u8, plain: bool) void {
        const o = core.out;
        const link = if (plain) null else s.links;
        if (link) |k| {
            o.print("\x1b]8;;{s}{s}", .{ k.scheme, k.authority });
            if (path.len == 0 or path[0] != '/') {
                encoded(k.here);
                if (k.here.len > 1) o.byte('/');
            }
            encoded(path);
            o.write("\x1b\\");
        }
        if (code) |c| o.print("{s}{s}{s}", .{ s.colors.?.left, c, s.colors.?.right });
        s.write(text);
        if (code != null) o.write(s.colors.?.end);
        if (link != null) o.write("\x1b]8;;\x1b\\");
    }

    /// A name so that it stays on its line and tells a terminal nothing.
    fn write(s: *const Show, text: []const u8) void {
        const o = core.out;
        if (s.raw) {
            if (s.quote) o.byte('"');
            o.write(text);
            if (s.quote) o.byte('"');
            return;
        }
        if (s.quote) o.byte('"');
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            if (core.utf8) {
                const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
                const whole = i + n <= text.len and std.unicode.utf8ValidateSlice(text[i .. i + n]);
                const cp: u21 = if (whole) std.unicode.utf8Decode(text[i .. i + n]) catch 0 else 0;
                if (whole and visible(cp)) {
                    if (s.quote and (c == '"' or c == '\\')) o.byte('\\');
                    o.write(text[i .. i + n]);
                } else if (s.question) o.byte('?') else o.print("\\{o:0>3}", .{if (whole) cp else c});
                i += if (whole) n else 1;
                continue;
            }
            i += 1;
            if (c >= 7 and c <= 13) {
                o.byte('\\');
                o.byte("abtnvfr"[c - 7]);
            } else if (c == '\\') o.write("\\\\") else if (c == '"' and s.quote) o.write("\\\"") else if (c == ' ' and !s.quote) o.write("\\ ") else if (c >= ' ' and c < 0x7f) o.byte(c) else if (s.question) o.byte('?') else o.print("\\{o:0>3}", .{c});
        }
        if (s.quote) o.byte('"');
    }

    // ── Details ─────────────────────────────────────────────────────────────

    fn meta(s: *Show, x: *const Item) void {
        if (x.broken) return;
        if (!(s.inodes or s.device or s.prot or s.user or s.group or s.size or s.date)) return;
        const o = core.out;
        o.byte('[');
        var first = true;
        const sep = struct {
            fn f(a: *bool) void {
                if (!a.*) core.out.byte(' ');
                a.* = false;
            }
        }.f;
        var b: [32]u8 = undefined;
        if (s.inodes) {
            sep(&first);
            o.right(std.fmt.bufPrint(&b, "{d}", .{x.st.ino}) catch unreachable, 7);
        }
        if (s.device) {
            sep(&first);
            o.right(std.fmt.bufPrint(&b, "{d}", .{device(x.st)}) catch unreachable, 3);
        }
        if (s.prot) {
            sep(&first);
            o.byte(core.mode.letter(x.st.mode));
            o.write(&core.mode.text(x.st.mode));
        }
        if (s.user) {
            sep(&first);
            const n = s.userName(x.st.uid);
            o.left(n[0..@min(n.len, 32)], 8);
        }
        if (s.group) {
            sep(&first);
            const n = s.groupName(x.st.gid);
            o.left(n[0..@min(n.len, 32)], 8);
        }
        if (s.size) {
            sep(&first);
            s.amount(x.size);
        }
        if (s.date) {
            sep(&first);
            o.write(s.when(x.st));
        }
        o.write("]  ");
    }

    fn fields(s: *Show, x: *const Item) void {
        if (x.broken) return;
        const o = core.out;
        const j = s.form == .json;
        const key = struct {
            fn f(is_json: bool, k: []const u8, text: bool) void {
                if (is_json) core.out.print(",\"{s}\":", .{k}) else core.out.print(" {s}=", .{k});
                if (text or !is_json) core.out.byte('"');
            }
            fn e(is_json: bool, text: bool) void {
                if (text or !is_json) core.out.byte('"');
            }
        };
        if (s.inodes) {
            key.f(j, "inode", false);
            o.print("{d}", .{x.st.ino});
            key.e(j, false);
        }
        if (s.device) {
            key.f(j, "dev", false);
            o.print("{d}", .{device(x.st)});
            key.e(j, false);
        }
        if (s.prot) {
            key.f(j, "mode", true);
            o.print("{o:0>4}", .{x.st.perm()});
            key.e(j, true);
            key.f(j, "prot", true);
            o.byte(core.mode.letter(x.st.mode));
            o.write(&core.mode.text(x.st.mode));
            key.e(j, true);
        }
        if (s.user) {
            key.f(j, "user", true);
            if (j) jsonText(s.userName(x.st.uid)) else xml(s.userName(x.st.uid));
            key.e(j, true);
        }
        if (s.group) {
            key.f(j, "group", true);
            if (j) jsonText(s.groupName(x.st.gid)) else xml(s.groupName(x.st.gid));
            key.e(j, true);
        }
        if (s.size) {
            var b: [32]u8 = undefined;
            key.f(j, "size", s.human != null);
            o.write(std.mem.trimStart(u8, if (s.human != null) s.short(&b, x.size) else std.fmt.bufPrint(&b, "{d}", .{x.size}) catch unreachable, " "));
            key.e(j, s.human != null);
        }
        if (s.date) {
            key.f(j, "time", true);
            if (j) jsonText(s.when(x.st)) else xml(s.when(x.st));
            key.e(j, true);
        }
    }

    fn userName(s: *Show, id: u32) []const u8 {
        return s.names.user(id) orelse std.fmt.allocPrint(core.arena, "{d}", .{id}) catch core.oom();
    }
    fn groupName(s: *Show, id: u32) []const u8 {
        return s.names.groupName(id) orelse std.fmt.allocPrint(core.arena, "{d}", .{id}) catch core.oom();
    }

    fn amount(s: *const Show, n: u64) void {
        var b: [32]u8 = undefined;
        if (s.human != null) return core.out.write(s.short(&b, n));
        core.out.right(std.fmt.bufPrint(&b, "{d}", .{n}) catch unreachable, 11);
    }

    /// At least four characters: "1023", "1.5K", " 10K".
    fn short(s: *const Show, b: *[32]u8, n: u64) []const u8 {
        const si = s.human.? == .si;
        const base: f64 = if (si) 1000 else 1024;
        if (n < @as(u64, @intFromFloat(base))) return std.fmt.bufPrint(b, "{d: >4}", .{n}) catch unreachable;
        var v: f64 = @floatFromInt(n);
        var i: usize = 0;
        while (v >= base) : (i += 1) v /= base;
        const unit = (if (si) " kMGTPEZY" else " KMGTPEZY")[i];
        if (@round(v * 10) >= 100) return std.fmt.bufPrint(b, "{d: >3.0}{c}", .{ v, unit }) catch unreachable;
        return std.fmt.bufPrint(b, "{d:.1}{c}", .{ v, unit }) catch unreachable;
    }

    fn when(s: *Show, st: sys.Stat) []const u8 {
        const t = if (s.changed) st.ctime else st.mtime;
        const half_year = 6 * 31 * 24 * 60 * 60;
        const f = s.format orelse if (t.sec > s.now or t.sec + half_year < s.now) "%b %e  %Y" else "%b %e %H:%M";
        const T = struct {
            var b: core.quote.Buf = undefined;
        };
        T.b = .{};
        core.time.strftime(&T.b, f, s.zone.tm(t));
        return T.b.text();
    }
};

fn kindName(x: *const Item) []const u8 {
    return switch (x.st.kind()) {
        sys.S.IFDIR => "directory",
        sys.S.IFREG => "file",
        sys.S.IFLNK => "link",
        sys.S.IFIFO => "fifo",
        sys.S.IFSOCK => "socket",
        sys.S.IFCHR => "char",
        sys.S.IFBLK => "block",
        else => "unknown",
    };
}

fn device(st: sys.Stat) u64 {
    if (!sys.is_linux) return @as(u64, st.dev_major) << 24 | st.dev_minor;
    return (@as(u64, st.dev_major & 0xfffff000) << 32) | (@as(u64, st.dev_major & 0xfff) << 8) |
        (@as(u64, st.dev_minor & 0xffffff00) << 12) | (st.dev_minor & 0xff);
}

/// Neither a control character nor one that reorders the text around it.
fn visible(c: u21) bool {
    return !(c < 0x20 or (c >= 0x7f and c < 0xa0) or (c >= 0x202a and c <= 0x202e) or (c >= 0x2066 and c <= 0x2069) or
        c == 0x200e or c == 0x200f or c == 0x2028 or c == 0x2029 or c == 0xfeff);
}

fn json(s: []const u8) void {
    core.out.byte('"');
    jsonText(s);
    core.out.byte('"');
}

/// Bytes that are no UTF-8 become U+FFFD, for the result to be JSON at all.
fn jsonText(s: []const u8) void {
    const o = core.out;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
        if (c >= 0x80 and (i + n > s.len or !std.unicode.utf8ValidateSlice(s[i .. i + n]))) {
            o.write("\u{fffd}");
            i += 1;
            continue;
        }
        switch (c) {
            '"' => o.write("\\\""),
            '\\' => o.write("\\\\"),
            8 => o.write("\\b"),
            9 => o.write("\\t"),
            10 => o.write("\\n"),
            12 => o.write("\\f"),
            13 => o.write("\\r"),
            else => if (c < 0x20 or c == 0x7f) o.print("\\u{x:0>4}", .{c}) else o.write(s[i .. i + n]),
        }
        i += n;
    }
}

/// XML has no way at all to hold most control characters.
fn xml(s: []const u8) void {
    const o = core.out;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
        const good = c < 0x80 or (i + n <= s.len and std.unicode.utf8ValidateSlice(s[i .. i + n]));
        if (!good or (c < 0x20 and c != '\t' and c != '\n' and c != '\r')) {
            o.write("\u{fffd}");
            i += 1;
            continue;
        }
        switch (c) {
            '&' => o.write("&amp;"),
            '<' => o.write("&lt;"),
            '>' => o.write("&gt;"),
            '"' => o.write("&quot;"),
            else => o.write(s[i .. i + n]),
        }
        i += n;
    }
}

/// A path in a URL.
fn encoded(p: []const u8) void {
    for (p) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/-_.~", c) != null) core.out.byte(c) else core.out.print("%{X:0>2}", .{c});
    }
}

// ── Command line ────────────────────────────────────────────────────────────

fn bad(comptime fmt: []const u8, args: anytype) noreturn {
    core.warn(fmt, args);
    core.errOut().write(usage_text);
    core.errOut().flush();
    core.exit(1);
}

const Words = struct {
    args: []const []const u8,
    i: usize = 0,

    /// The word after the one being read.
    fn next(w: *Words, comptime fmt: []const u8, opt: anytype) []const u8 {
        if (w.i + 1 >= w.args.len) core.die(1, "Missing argument to " ++ fmt, .{opt});
        w.i += 1;
        return w.args[w.i];
    }

    /// The value of a long option called `n`, from "--n=value" or the next word; null
    /// when the word is another option.
    fn value(w: *Words, n: []const u8) ?[]const u8 {
        const a = w.args[w.i][2..];
        if (std.mem.eql(u8, a, n)) return w.next("--{s}", n);
        if (!std.mem.startsWith(u8, a, n) or a[n.len] != '=') return null;
        if (a.len == n.len + 1) core.die(1, "Missing argument to --{s}=", .{n});
        return a[n.len + 1 ..];
    }
};

fn run(args: []const []const u8) u8 {
    var s: Show = .{};
    var t: Tree = .{ .show = &s };
    var dirs: std.ArrayListUnmanaged([]const u8) = .empty;
    var out_path: ?[]const u8 = null;
    var charset: ?[]const u8 = core.getenv("TREE_CHARSET");
    var graphics: enum { by_charset, ansi, cp437 } = .by_charset;
    var color: enum { auto, on, off } = .auto;
    var report = true;
    var links = false;
    var scheme: []const u8 = "file://";
    var authority: ?[]const u8 = null;
    var gitfile: ?[]const u8 = null;
    var gitignore = false;

    var w: Words = .{ .args = args };
    var options = true;
    while (w.i < args.len) : (w.i += 1) {
        const a = args[w.i];
        if (!options or a.len < 2 or a[0] != '-') {
            dirs.append(core.arena, a) catch core.oom();
            continue;
        }
        if (a[1] == '-') {
            const L = enum {
                end, help, version, inodes, device, noreport, nolinks, dirsfirst, filesfirst, matchdirs, metafirst, prune, si, du,
                @"ignore-case", gitignore, hyperlink, @"opt-toggle", info, fromfile, fromtabfile, fflinks,
            };
            if (if (a.len == 2) L.end else std.meta.stringToEnum(L, a[2..])) |l| {
                switch (l) {
                    .end => options = false,
                    .help => core.help(),
                    .version => core.version(),
                    .inodes => s.inodes = true,
                    .device => s.device = true,
                    .noreport => report = false,
                    .dirsfirst => t.group = .dirs,
                    .filesfirst => t.group = .files,
                    .matchdirs => t.match_dirs = true,
                    .metafirst => s.meta_first = true,
                    .prune => t.prune = true,
                    .si => {
                        s.size = true;
                        s.human = .si;
                    },
                    .du => {
                        t.du = true;
                        s.size = true;
                    },
                    .@"ignore-case" => t.fold = true,
                    .gitignore => gitignore = true,
                    .hyperlink => links = true,
                    .@"opt-toggle", .info, .fromfile, .fromtabfile, .fflinks, .nolinks => core.die(1, "option {s} is not supported", .{a}),
                }
            } else if (w.value("filelimit")) |v| {
                t.limit = std.fmt.parseInt(usize, v, 10) catch 0;
            } else if (w.value("charset")) |v| {
                charset = v;
            } else if (w.value("timefmt")) |v| {
                s.format = v;
                s.date = true;
            } else if (w.value("scheme")) |v| {
                scheme = if (std.mem.indexOfScalar(u8, v, ':') != null) v else std.mem.concat(core.arena, u8, &.{ v, "://" }) catch core.oom();
            } else if (w.value("authority")) |v| {
                authority = v;
            } else if (w.value("gitfile")) |v| {
                gitfile = v;
            } else if (w.value("sort")) |v| {
                t.sort = std.meta.stringToEnum(Sort, v) orelse
                    core.die(1, "Sort type '{s}' not valid, should be one of: name,version,size,mtime,ctime,none", .{v});
            } else {
                for ([_][]const u8{ "infofile", "hintro", "houtro" }) |n| if (std.mem.startsWith(u8, a[2..], n))
                    core.die(1, "option --{s} is not supported", .{n});
                bad("Invalid argument `{s}'.", .{a});
            }
            continue;
        }
        var j: usize = 1;
        while (j < a.len) : (j += 1) switch (a[j]) {
            'a' => t.all = true,
            'd' => t.dirs_only = true,
            'l' => t.follow = true,
            'f' => t.full = true,
            'x' => t.one_fs = true,
            'L' => {
                const v = if (j + 1 < a.len and std.ascii.isDigit(a[j + 1])) v: {
                    const from = j + 1;
                    while (j + 1 < a.len and std.ascii.isDigit(a[j + 1])) j += 1;
                    break :v a[from .. j + 1];
                } else w.next("-{c} option.", a[j]);
                const n = std.fmt.parseInt(usize, v, 10) catch |e| @as(usize, if (e == error.Overflow and v[0] != '-') std.math.maxInt(usize) else 0);
                if (n == 0) core.die(1, "Invalid level, must be greater than 0.", .{});
                t.depth = n;
            },
            'P' => t.match.append(core.arena, w.next("-{c} option.", a[j])) catch core.oom(),
            'I' => t.hide.append(core.arena, w.next("-{c} option.", a[j])) catch core.oom(),
            'o' => out_path = w.next("-{c} option.", a[j]),
            'q' => s.question = true,
            'N' => s.raw = true,
            'Q' => s.quote = true,
            'p' => s.prot = true,
            'u' => s.user = true,
            'g' => s.group = true,
            's' => s.size = true,
            'h' => {
                s.size = true;
                if (s.human == null) s.human = .binary;
            },
            'D' => s.date = true,
            'F' => s.classify = true,
            'v' => t.sort = .version,
            't' => t.sort = .mtime,
            'c' => {
                t.sort = .ctime;
                s.changed = true;
            },
            'U' => t.sort = .none,
            'r' => t.reverse = true,
            'i' => s.lines = false,
            'A' => graphics = .ansi,
            'S' => graphics = .cp437,
            'n' => if (color != .on) {
                color = .off;
            },
            'C' => color = .on,
            'X' => s.form = .xml,
            'J' => s.form = .json,
            'H', 'T', 'R' => core.die(1, "option -{c} is not supported", .{a[j]}),
            else => bad("Invalid argument -`{c}'.", .{a[j]}),
        };
    }

    const dash = "\u{2500}\u{2500} ";
    if (graphics == .ansi) {
        s.ansi = true;
        s.glyphs = .{ "x   ", "tqq ", "mqq ", "    " };
    } else if (graphics == .cp437 or isOne(charset, &.{ "IBM437", "cp437", "437", "csPC8CodePage437", "IBM850", "cp850", "850", "IBM852", "cp852", "852", "IBM866", "cp866", "866" })) {
        s.glyphs = .{ "\xb3   ", "\xc3\xc4\xc4 ", "\xc0\xc4\xc4 ", "    " };
    } else if (if (charset != null) isOne(charset, &.{ "UTF-8", "utf8" }) else core.utf8) {
        s.glyphs = .{ "\u{2502}\u{a0}\u{a0} ", "\u{251c}" ++ dash, "\u{2514}" ++ dash, "    " };
    }
    if (out_path) |p| core.out.fd = sys.open(p, .{ .mode = .w, .create = true, .trunc = true }) catch |e|
        core.dieErr(1, e, "invalid filename {f}", .{core.qa(p)});
    s.colors = colorsFor(color == .on, color == .off, core.out.fd);
    s.now = sys.now(.real).sec;
    s.zone = .local();
    if (links) {
        const buf = core.alloc(u8, 65536);
        const host = authority orelse if (sys.uname()) |u| core.dupe(u.nodename()) else |_| "";
        s.links = .{ .scheme = scheme, .authority = host, .here = sys.getcwd(buf) catch "" };
    }
    if (gitignore or gitfile != null) t.ignore = .init(gitignore, gitfile);

    const o = core.out;
    if (s.form == .json) {
        o.byte('[');
        s.nl();
    } else if (s.form == .xml) {
        o.write("<?xml version=\"1.0\"");
        if (charset != null or core.utf8) o.print(" encoding=\"{s}\"", .{charset orelse "UTF-8"});
        o.write("?>");
        s.nl();
        o.write("<tree>");
        s.nl();
    }
    if (dirs.items.len == 0) dirs.append(core.arena, ".") catch core.oom();
    for (dirs.items) |d| {
        t.operand(d);
        if (o.failed()) break;
    }
    if (s.form == .json) s.nl();
    if (report) summary(&t, &s);
    if (s.form == .json) {
        s.nl();
        o.byte(']');
        o.byte('\n');
    } else if (s.form == .xml) {
        o.write("</tree>");
        o.byte('\n');
    }
    return t.status;
}

fn summary(t: *const Tree, s: *const Show) void {
    const o = core.out;
    switch (s.form) {
        .text => {
            o.byte('\n');
            if (t.du) {
                o.byte(' ');
                s.amount(t.bytes);
                o.write(if (s.human != null) " used in " else " bytes used in ");
            }
            o.print("{d} director{s}", .{ t.dirs, if (t.dirs == 1) "y" else "ies" });
            if (!t.dirs_only) o.print(", {d} file{s}", .{ t.files, if (t.files == 1) "" else "s" });
            o.byte('\n');
        },
        .json => {
            o.byte(',');
            s.nl();
            s.indent(2);
            o.write("{\"type\":\"report\"");
            if (t.du) o.print(",\"size\":{d}", .{t.bytes});
            o.print(",\"directories\":{d}", .{t.dirs});
            if (!t.dirs_only) o.print(",\"files\":{d}", .{t.files});
            o.byte('}');
        },
        .xml => {
            s.indent(2);
            o.write("<report>");
            s.nl();
            const Row = struct { []const u8, u64, bool };
            for ([_]Row{ .{ "size", t.bytes, t.du }, .{ "directories", t.dirs, true }, .{ "files", t.files, !t.dirs_only } }) |r| if (r[2]) {
                s.indent(4);
                o.print("<{s}>{d}</{s}>", .{ r[0], r[1], r[0] });
                s.nl();
            };
            s.indent(2);
            o.write("</report>");
            s.nl();
        },
    }
}

fn isOne(v: ?[]const u8, list: []const []const u8) bool {
    for (list) |x| if (std.ascii.eqlIgnoreCase(v orelse return false, x)) return true;
    return false;
}

fn colorsFor(on: bool, off: bool, fd: sys.fd_t) ?Colors {
    const env = struct {
        fn f(n: []const u8) ?[]const u8 {
            const v = core.getenv(n) orelse return null;
            return if (v.len > 0) v else null;
        }
    }.f;
    if (core.getenv("TERM") == null) return null;
    const given = env("TREE_COLORS") orelse env("LS_COLORS");
    if (!on) {
        if (off or env("NO_COLOR") != null) return null;
        if (env("CLICOLOR_FORCE") == null and !((given != null or env("CLICOLOR") != null) and sys.isatty(fd))) return null;
    }
    return .parse(given);
}
