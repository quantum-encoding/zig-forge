//! zdf - show how full file systems are, as GNU df does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const fs = core.fs;
const Mount = fs.Mount;

pub const std_options = core.std_options;

const help =
    \\Usage: zdf [OPTION]... [FILE]...
    \\Show information about the file system on which each FILE resides,
    \\or all file systems by default.
    \\
    \\  -a, --all             include pseudo, duplicate, inaccessible file systems
    \\  -B, --block-size=SIZE  scale sizes by SIZE before printing them; e.g.,
    \\                          '-BM' prints sizes in units of 1,048,576 bytes;
    \\                          see SIZE format below
    \\  -h, --human-readable  print sizes in powers of 1024 (e.g., 1023M)
    \\  -H, --si              print sizes in powers of 1000 (e.g., 1.1G)
    \\  -i, --inodes          list inode information instead of block usage
    \\  -k                    like --block-size=1K
    \\  -l, --local           limit listing to local file systems
    \\      --no-sync         do not invoke sync before getting usage info (default)
    \\      --output[=FIELD_LIST]  use the output format defined by FIELD_LIST,
    \\                          or print all fields if FIELD_LIST is omitted
    \\  -P, --portability     use the POSIX output format
    \\      --sync            invoke sync before getting usage info
    \\      --total           elide all entries insignificant to available space,
    \\                          and produce a grand total
    \\  -t, --type=TYPE       limit listing to file systems of type TYPE
    \\  -T, --print-type      print file system type
    \\  -x, --exclude-type=TYPE   limit listing to file systems not of type TYPE
    \\  -v                    (ignored)
    \\      --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\Display values are in units of the first available SIZE from --block-size,
    \\and the DF_BLOCK_SIZE, BLOCK_SIZE and BLOCKSIZE environment variables.
    \\Otherwise, units default to 1024 bytes (or 512 if POSIXLY_CORRECT is set).
    \\
    \\The SIZE argument is an integer and optional unit (example: 10K is 10*1024).
    \\Units are K,M,G,T,P,E,Z,Y,R,Q (powers of 1024) or KB,MB,... (powers of 1000).
    \\Binary prefixes can be used, too: KiB=K, MiB=M, and so on.
    \\
    \\FIELD_LIST is a comma-separated list of columns to be included.  Valid
    \\field names are: 'source', 'fstype', 'itotal', 'iused', 'iavail', 'ipcent',
    \\'size', 'used', 'avail', 'pcent', 'file' and 'target'.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zdf", help, run);
}

const Field = enum { source, fstype, size, used, avail, pcent, itotal, iused, iavail, ipcent, file, target };

const Look = enum { default, inodes, human, posix, output };

/// Amounts of one kind; null where the system does not say.
const Amounts = struct {
    total: ?u128 = null,
    used: ?i128 = null,
    avail: ?i128 = null,

    fn add(a: *Amounts, b: Amounts) void {
        if (b.total) |x| a.total = (a.total orelse 0) + x;
        if (b.used) |x| a.used = (a.used orelse 0) + x;
        if (b.avail) |x| a.avail = (a.avail orelse 0) + x;
    }
};

const Usage = struct {
    space: Amounts = .{},
    inodes: Amounts = .{},

    fn of(i: sys.FsInfo) Usage {
        const unit: u128 = i.frsize;
        // Space promised beyond what there is comes as a number below zero.
        const avail: i128 = if (i.bavail >> 63 != 0) @as(i64, @bitCast(i.bavail)) else i.bavail;
        return .{
            .space = .{
                .total = i.blocks * unit,
                .used = (@as(i128, i.blocks) - i.bfree) * @as(i128, i.frsize),
                .avail = avail * @as(i128, i.frsize),
            },
            .inodes = .{ .total = i.files, .used = @as(i128, i.files) - i.ffree, .avail = i.ffree },
        };
    }
};

const Df = struct {
    all: bool = false,
    local: bool = false,
    total: bool = false,
    /// Files were named, so whatever they are on is shown.
    named: bool = false,
    look: Look = .default,
    units: fs.Units = undefined,
    fields: []const Field = &.{},
    only: std.ArrayListUnmanaged([]const u8) = .empty,
    except: std.ArrayListUnmanaged([]const u8) = .empty,
    mounts: []const Mount = &.{},
    sum: Usage = .{},
    rows: std.ArrayListUnmanaged([]const []const u8) = .empty,
    any: bool = false,
    ok: bool = true,

    fn wanted(d: *const Df, kind: ?[]const u8) bool {
        const k = kind orelse return d.only.items.len == 0;
        for (d.except.items) |x| if (std.mem.eql(u8, x, k)) return false;
        for (d.only.items) |x| if (std.mem.eql(u8, x, k)) return true;
        return d.only.items.len == 0;
    }

    fn row(d: *Df, source: []const u8, kind: ?[]const u8, u: Usage, file: []const u8, target: []const u8) void {
        const r = core.alloc([]const u8, d.fields.len);
        for (d.fields, r) |f, *c| c.* = safe(switch (f) {
            .source => source,
            .fstype => kind orelse "-",
            .file => file,
            .target => target,
            .size => d.amount(u.space.total),
            .used => d.amount(u.space.used),
            .avail => d.amount(u.space.avail),
            .pcent => percent(u.space),
            .itotal => d.count(u.inodes.total),
            .iused => d.count(u.inodes.used),
            .iavail => d.count(u.inodes.avail),
            .ipcent => percent(u.inodes),
        });
        d.rows.append(core.arena, r) catch core.oom();
    }

    fn amount(d: *const Df, n: anytype) []const u8 {
        return d.signed(d.units, n);
    }
    fn count(d: *const Df, n: anytype) []const u8 {
        return d.signed(if (d.units.scale) d.units else .{ .block = 1 }, n);
    }
    fn signed(_: *const Df, u: fs.Units, n: anytype) []const u8 {
        const v = n orelse return "-";
        var b: [64]u8 = undefined;
        const t = u.show(&b, @abs(v));
        return if (v < 0) std.mem.concat(core.arena, u8, &.{ "-", t }) catch core.oom() else core.dupe(t);
    }

    /// Show one file system. `list`: it comes from the list of all, not from a file.
    fn system(d: *Df, m: ?Mount, look_at: []const u8, file: []const u8, target: []const u8, list: bool) void {
        const kind: ?[]const u8 = if (m) |x| x.type else null;
        if (m) |x| {
            if (x.remote and d.local) return;
            if (x.dummy and !d.all and !d.named) return;
        }
        if (!d.wanted(kind)) return;
        var shown_kind = kind;
        var u: Usage = .{};
        if (sys.fsInfo(look_at)) |i| {
            u = .of(i);
            if (i.blocks == 0 and !d.all and !d.named) return;
            if (list and d.all) if (d.covered(m.?)) {
                // Something else is mounted on top, and those would be its figures.
                u = .{};
                shown_kind = "-";
            };
        } else |e| {
            if (!list or (e != error.EACCES and e != error.ENOENT)) {
                core.fail(e, "{f}", .{core.qf(look_at)});
                d.ok = false;
                return;
            }
            if (!d.all) return;
            shown_kind = "-";
        }
        d.any = true;
        if (d.total) {
            d.sum.space.add(u.space);
            d.sum.inodes.add(u.inodes);
        }
        var source: []const u8 = if (m) |x| x.source else "-";
        if (list and uuid(source)) source = fs.canonical(source, .all, false) catch source;
        d.row(source, shown_kind, u, file, target);
    }

    /// Whether a later mount hides this one.
    fn covered(d: *const Df, m: Mount) bool {
        const st = sys.stat(m.on) catch return false;
        const top = for (d.mounts) |x| {
            if ((x.dev orelse continue) == st.dev()) break x;
        } else return false;
        return !std.mem.eql(u8, top.source, m.source) and (!top.remote or !m.remote);
    }

    /// Everything in the list, each file system once unless all are asked for.
    fn everything(d: *Df) void {
        const Slot = struct { m: Mount, dev: ?u64 };
        var slots: std.ArrayListUnmanaged(Slot) = .empty;
        for (d.mounts) |m| {
            const skip = (m.remote and d.local) or (m.dummy and !d.all) or !d.wanted(m.type);
            var dev = m.dev;
            const seen: ?*Slot = if (skip) null else if (sys.stat(m.on)) |st| old: {
                dev = st.dev();
                break :old for (slots.items) |*s| {
                    if (s.dev != null and s.dev.? == dev.?) break s;
                } else null;
            } else |_| null;
            const o = seen orelse {
                slots.append(core.arena, .{ .m = m, .dev = dev }) catch core.oom();
                continue;
            };
            if (d.all) {
                slots.append(core.arena, .{ .m = m, .dev = dev }) catch core.oom();
                continue;
            }
            const x = o.m;
            const same_source = std.mem.eql(u8, x.source, m.source);
            // Two places on one server may be meant as two, except in a total.
            if (!d.total and m.remote and x.remote and !same_source) {
                slots.append(core.arena, .{ .m = m, .dev = dev }) catch core.oom();
                continue;
            }
            const device = std.mem.indexOfScalar(u8, m.source, '/') != null and std.mem.indexOfScalar(u8, x.source, '/') == null;
            const nearer = x.on.len > m.on.len and x.root.len >= m.root.len;
            const on_top = !same_source and std.mem.eql(u8, m.on, x.on);
            if (device or nearer or on_top) o.m = m;
        }
        for (slots.items) |s| d.system(s.m, s.m.on, "-", s.m.on, true);
    }

    fn namedFile(d: *Df, f: []const u8) void {
        const st = sys.stat(f) catch |e| {
            core.fail(e, "{f}", .{core.qf(f)});
            d.ok = false;
            return;
        };
        if (st.isDevice() and d.mountedDevice(f)) return;
        const path = fs.canonical(f, .all, false) catch null;
        var best: ?Mount = null;
        if (path) |p| {
            var len: usize = 0;
            for (d.mounts) |m| {
                if (best != null and !best.?.dummy and m.dummy) continue;
                if (m.on.len < len or !std.mem.startsWith(u8, p, m.on)) continue;
                if (m.on.len > 1 and p.len > m.on.len and p[m.on.len] != '/') continue;
                best = m;
                len = m.on.len;
            }
        }
        if (best) |b| if (!sits(b, st)) {
            best = null;
        };
        if (best == null) for (d.mounts) |m| {
            if (best != null and !best.?.dummy and m.dummy) continue;
            if (sits(m, st)) best = m;
        };
        if (best) |b| return d.system(b, f, f, b.on, false);
        // Not in the list, as inside some containers: find where it begins.
        d.system(null, f, f, climb(path orelse f, st), false);
    }

    fn sits(m: Mount, st: sys.Stat) bool {
        return if (sys.stat(m.on)) |s| s.dev() == st.dev() else |_| false;
    }

    /// A device that is mounted stands for the file system on it.
    fn mountedDevice(d: *Df, f: []const u8) bool {
        const p = fs.canonical(f, .all, false) catch return false;
        var best: ?Mount = null;
        for (d.mounts) |m| {
            if (m.source.len == 0 or m.source[0] != '/') continue;
            const s = fs.canonical(m.source, .all, false) catch m.source;
            if (!std.mem.eql(u8, s, p)) continue;
            // The shortest place it is seen at.
            if (best == null or m.on.len < best.?.on.len) best = m;
        }
        const b = best orelse return false;
        d.system(b, b.on, f, b.on, false);
        return true;
    }

    fn print(d: *Df) void {
        const o = core.out;
        const widths = core.alloc(usize, d.fields.len);
        const heads = core.alloc([]const u8, d.fields.len);
        for (d.fields, widths, heads) |f, *w, *h| {
            h.* = d.head(f);
            w.* = @max(least(f), core.ls.columnsOf(h.*));
        }
        for (d.rows.items) |r| for (r, widths) |c, *w| {
            w.* = @max(w.*, core.ls.columnsOf(c));
        };
        d.line(heads, widths);
        for (d.rows.items) |r| d.line(r, widths);
        o.flush();
    }

    fn line(d: *const Df, cells: []const []const u8, widths: []const usize) void {
        const o = core.out;
        for (cells, widths, d.fields, 0..) |c, w, f, i| {
            if (i > 0) o.byte(' ');
            const pad = w -| core.ls.columnsOf(c);
            const left = f == .source or f == .fstype or f == .file or f == .target;
            if (!left) o.splat(' ', pad);
            o.write(c);
            if (left and i + 1 < cells.len) o.splat(' ', pad);
        }
        o.byte('\n');
    }

    fn head(d: *const Df, f: Field) []const u8 {
        return switch (f) {
            .source => "Filesystem",
            .fstype => "Type",
            .size => if (d.units.scale) "Size" else if (d.look == .posix)
                std.fmt.allocPrint(core.arena, "{d}-blocks", .{d.units.block}) catch core.oom()
            else
                std.fmt.allocPrint(core.arena, "{s}-blocks", .{blockName(d.units.block)}) catch core.oom(),
            .used => "Used",
            .avail => if ((d.units.scale and d.look != .posix) or d.look == .output) "Avail" else "Available",
            .pcent => if (d.look == .posix) "Capacity" else "Use%",
            .itotal => "Inodes",
            .iused => "IUsed",
            .iavail => "IFree",
            .ipcent => "IUse%",
            .file => "File",
            .target => "Mounted on",
        };
    }
};

fn least(f: Field) usize {
    return switch (f) {
        .source => 14,
        .fstype, .pcent, .ipcent, .file, .target => if (f == .file or f == .target) 0 else 4,
        else => 5,
    };
}

/// The block size for the heading: "1K", "1M", "1kB", in the base that suits.
fn blockName(n: u64) []const u8 {
    var a = n;
    var b = n;
    var by1000 = true;
    var by1024 = true;
    while (by1000 and by1024) {
        by1000 = a % 1000 == 0;
        a /= 1000;
        by1024 = b % 1024 == 0;
        b /= 1024;
    }
    // Neither, or as good as the other: 1024 stays only where it was asked for.
    const binary = by1024 and !by1000;
    var t: [64]u8 = undefined;
    if (binary) return core.dupe(trimZero(core.size.human(&t, n, false)));
    return std.mem.concat(core.arena, u8, &.{ trimZero(core.size.human(&t, n, true)), "B" }) catch core.oom();
}

/// "1.0K" as "1K".
fn trimZero(s: []const u8) []const u8 {
    const k = std.mem.indexOf(u8, s, ".0") orelse return s;
    return std.mem.concat(core.arena, u8, &.{ s[0..k], s[k + 2 ..] }) catch core.oom();
}

/// Used as a share of what is used or free to ordinary users, rounded up.
fn percent(a: Amounts) []const u8 {
    const used = a.used orelse return "-";
    const avail = a.avail orelse return "-";
    const whole = used + avail;
    if (whole == 0) return "-";
    const top = used * 100;
    // Rounding is up, whichever side of zero.
    const q = @divFloor(top, whole) + @intFromBool(@mod(top, whole) != 0);
    if (q < 0) return "-";
    return std.fmt.allocPrint(core.arena, "{d}%", .{q}) catch core.oom();
}

/// Control characters would break the table, and a terminal.
fn safe(s: []const u8) []const u8 {
    for (s) |c| if (c < 0x20 or c == 0x7f) break else continue else return s;
    const b = core.alloc(u8, s.len);
    for (s, b) |c, *x| x.* = if (c < 0x20 or c == 0x7f) '?' else c;
    return b;
}

/// The name ends as /dev/disk/by-uuid/... does.
fn uuid(s: []const u8) bool {
    if (s.len < 36) return false;
    for (s[s.len - 36 ..], 0..) |c, i| {
        const dash = i == 8 or i == 13 or i == 18 or i == 23;
        if (dash != (c == '-')) return false;
        if (!dash and !std.ascii.isHex(c)) return false;
    }
    return true;
}

fn climb(path: []const u8, st: sys.Stat) []const u8 {
    var d: []const u8 = if (st.isDir()) path else fs.dirName(path);
    while (d.len > 1) {
        const up = fs.dirName(d);
        const s = sys.stat(up) catch return d;
        if (s.dev() != st.dev()) return d;
        d = up;
    }
    return d;
}

fn fieldList(list: *std.ArrayListUnmanaged(Field), v: []const u8) void {
    var it = std.mem.splitScalar(u8, v, ',');
    while (it.next()) |n| {
        const f = std.meta.stringToEnum(Field, n) orelse
            core.usageErr(1, "option --output: field {f} unknown", .{core.q(n)});
        for (list.items) |x| if (x == f)
            core.usageErr(1, "option --output: field {f} used more than once", .{core.q(n)});
        list.append(core.arena, f) catch core.oom();
    }
}

fn run(args: []const []const u8) u8 {
    const O = enum { all, block, inodes, human, si, k, local, no_sync, output, posix, sync, total, type, print_type, except, v, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .all, .s = 'a', .l = "all" },
        .{ .id = .block, .s = 'B', .l = "block-size", .arg = .required },
        .{ .id = .inodes, .s = 'i', .l = "inodes" },
        .{ .id = .human, .s = 'h', .l = "human-readable" },
        .{ .id = .si, .s = 'H', .l = "si" },
        .{ .id = .k, .s = 'k' },
        .{ .id = .local, .s = 'l', .l = "local" },
        .{ .id = .output, .l = "output", .arg = .optional },
        .{ .id = .posix, .s = 'P', .l = "portability" },
        .{ .id = .print_type, .s = 'T', .l = "print-type" },
        .{ .id = .sync, .l = "sync" },
        .{ .id = .no_sync, .l = "no-sync" },
        .{ .id = .total, .l = "total" },
        .{ .id = .type, .s = 't', .l = "type", .arg = .required },
        .{ .id = .except, .s = 'x', .l = "exclude-type", .arg = .required },
        .{ .id = .v, .s = 'v' },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var d: Df = .{};
    var units: ?fs.Units = null;
    var sync = false;
    var inodes = false;
    var posix = false;
    var kind = false;
    var output = false;
    var fields: std.ArrayListUnmanaged(Field) = .empty;
    const clash = struct {
        fn f(a: []const u8, b: []const u8) noreturn {
            core.usageErr(1, "options {s} and {s} are mutually exclusive", .{ a, b });
        }
    }.f;
    while (p.next()) |x| switch (x.id) {
        .all => d.all = true,
        .block => units = .parseOrDie(x.value.?, if (x.short) "-B" else "--block-size"),
        .inodes => {
            if (output) clash("-i", "--output");
            inodes = true;
        },
        .human => units = .human,
        .si => units = .human_si,
        .k => units = .{ .block = 1024 },
        .local => d.local = true,
        .output => {
            if (inodes) clash("-i", "--output");
            if (posix) clash("-P", "--output");
            if (kind) clash("-T", "--output");
            output = true;
            if (x.value) |v| fieldList(&fields, v);
        },
        .posix => {
            if (output) clash("-P", "--output");
            posix = true;
        },
        .print_type => {
            if (output) clash("-T", "--output");
            kind = true;
        },
        .sync => sync = true,
        .no_sync => sync = false,
        .total => d.total = true,
        .type => d.only.append(core.arena, x.value.?) catch core.oom(),
        .except => d.except.append(core.arena, x.value.?) catch core.oom(),
        .v => {},
        .help => core.help(),
        .version => core.version(),
    };
    d.units = units orelse if (posix) .default() else .fromEnv("DF_BLOCK_SIZE");
    if (output) {
        d.look = .output;
        if (fields.items.len == 0) fields.appendSlice(core.arena, &.{
            .source, .fstype, .itotal, .iused, .iavail, .ipcent, .size, .used, .avail, .pcent, .file, .target,
        }) catch core.oom();
    } else {
        d.look = if (inodes) .inodes else if (d.units.scale) .human else if (posix) .posix else .default;
        fields.append(core.arena, .source) catch core.oom();
        if (kind) fields.append(core.arena, .fstype) catch core.oom();
        fields.appendSlice(core.arena, if (inodes)
            &.{ .itotal, .iused, .iavail, .ipcent, .target }
        else
            &.{ .size, .used, .avail, .pcent, .target }) catch core.oom();
    }
    d.fields = fields.items;
    var both = false;
    for (d.only.items) |a| for (d.except.items) |b| if (std.mem.eql(u8, a, b)) {
        core.warn("file system type {f} both selected and excluded", .{core.q(a)});
        both = true;
    };
    if (both) return 1;

    const files = p.operands.items;
    d.named = files.len > 0;
    if (fs.mounts()) |m| {
        d.mounts = m;
    } else |e| {
        // Files can be looked at without the list.
        const needed = files.len == 0 or d.all or d.local or d.only.items.len > 0 or d.except.items.len > 0;
        if (needed) core.dieErr(1, e, "cannot read table of mounted file systems", .{});
        core.fail(e, "Warning: cannot read table of mounted file systems", .{});
    }
    if (sync) sys.syncAll();
    if (files.len > 0) {
        for (files) |f| d.namedFile(f);
    } else d.everything();
    if (d.any) {
        if (d.total) {
            const with_source = std.mem.indexOfScalar(Field, d.fields, .source) != null;
            d.row("total", null, d.sum, "-", if (with_source) "-" else "total");
        }
        d.print();
    } else if (d.ok) core.die(1, "no file systems processed", .{});
    return if (d.ok) 0 else 1;
}
