//! ztac - print files with the last record first, as GNU tac does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const text = core.text;

pub const std_options = core.std_options;

const help =
    \\Usage: ztac [OPTION]... [FILE]...
    \\Write each FILE to standard output, last line first.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -b, --before             attach the separator before instead of after
    \\  -r, --regex              interpret the separator as a regular expression
    \\  -s, --separator=STRING   use STRING as the separator instead of newline
    \\      --help               display this help and exit
    \\      --version            output version information and exit
    \\
    \\Large input that is not a file is kept in $TMPDIR, or /tmp.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "ztac", help, run);
}

const O = enum { before, regex, separator, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .before, .s = 'b', .l = "before" },
    .{ .id = .regex, .s = 'r', .l = "regex" },
    .{ .id = .separator, .s = 's', .l = "separator", .arg = .required },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

var before = false;
var separator: []const u8 = "\n";
var regex: ?core.regex.Regex = null;

fn run(args: []const []const u8) u8 {
    core.text.guardStandard();
    var use_regex = false;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .before => before = true,
        .regex => use_regex = true,
        .separator => separator = o.value.?,
        .help => core.help(),
        .version => core.version(),
    };
    if (use_regex) {
        if (separator.len == 0) core.die(1, "separator cannot be empty", .{});
        regex = core.regex.Regex.compile(core.arena, separator, .{ .syntax = .emacs, .newline = true, .utf8 = core.utf8 }) catch |e|
            core.die(1, "{s}", .{core.regex.message(e)});
    } else if (separator.len == 0) separator = "\x00";

    var status: u8 = 0;
    for (text.files(p.operands.items)) |name| {
        const std_in = std.mem.eql(u8, name, "-");
        const title = if (std_in) "standard input" else name;
        const fd = if (std_in) 0 else sys.open(name, .{}) catch |e| {
            core.fail(e, "failed to open {f} for reading", .{core.qa(name)});
            status = 1;
            continue;
        };
        defer if (!std_in) sys.close(fd);
        reverse(fd) catch |e| {
            core.fail(e, "{f}: read error", .{core.qf(title)});
            status = 1;
        };
        if (core.out.failed()) break;
    }
    return status;
}

/// A stretch of the input in memory, extended towards the start as needed.
const Window = struct {
    /// Null when `buf` already has everything.
    fd: ?sys.fd_t,
    buf: []u8,
    /// The window is buf[from..to], which is at `at` in the input.
    from: usize,
    to: usize,
    at: u64,

    const step = 65536;

    /// Read what comes before the window, dropping nothing.
    fn extend(w: *Window) sys.Error!void {
        const n: usize = @intCast(@min(w.at, @max(step, w.to - w.from)));
        if (w.from < n) {
            const have = w.to - w.from;
            // Room is kept before the data, where the next blocks go.
            const need = have + n;
            const buf = if (w.buf.len >= need) w.buf else core.alloc(u8, need * 2);
            std.mem.copyBackwards(u8, buf[buf.len - have ..], w.buf[w.from..w.to]);
            w.buf = buf;
            w.from = buf.len - have;
            w.to = buf.len;
        }
        _ = try sys.seek(w.fd.?, @intCast(w.at - n), .set);
        if (try sys.readFull(w.fd.?, w.buf[w.from - n .. w.from]) != n) return error.EIO;
        w.from -= n;
        w.at -= n;
    }
};

const large = 4 << 20;

/// Get hold of the input so that it can be read from its end.
fn grasp(fd: sys.fd_t) sys.Error!Window {
    const st = try sys.fstat(fd);
    // A file the kernel makes up while it is read says it has size 0.
    if (st.isReg() and st.size > 0) if (sys.seek(fd, 0, .end)) |end| {
        return .{ .fd = fd, .buf = &.{}, .from = 0, .to = 0, .at = end };
    } else |_| {};
    var buf = core.alloc(u8, 65536);
    var n: usize = 0;
    while (true) {
        const r = try sys.read(fd, buf[n..]);
        if (r == 0) return .{ .fd = null, .buf = buf, .from = 0, .to = n, .at = 0 };
        n += r;
        if (n < buf.len) continue;
        if (n >= large) break;
        const bigger = core.alloc(u8, buf.len * 2);
        @memcpy(bigger[0..n], buf[0..n]);
        buf = bigger;
    }
    const t = text.tempFile() catch |e| core.dieErr(1, e, "failed to create temporary file", .{});
    var size: u64 = 0;
    while (n > 0) : (n = try sys.read(fd, buf)) {
        sys.writeAll(t, buf[0..n]) catch |e| core.dieErr(1, e, "failed to write to temporary file", .{});
        size += n;
    }
    return .{ .fd = t, .buf = buf, .from = buf.len, .to = buf.len, .at = size };
}

fn reverse(fd: sys.fd_t) sys.Error!void {
    var w = try grasp(fd);
    defer if (w.fd) |f| if (f != fd) sys.close(f);
    // Records are printed from the end. `w.to` is the end of what is left, and
    // separators are looked for in what comes before `limit`.
    var limit = w.to;
    var first = true;
    while (!core.out.failed()) {
        const m = lastMatch(w.buf[w.from..limit], w.at == 0) orelse {
            if (w.at == 0) {
                core.out.write(w.buf[w.from..w.to]);
                return;
            }
            const behind = w.to - limit;
            try w.extend();
            limit = w.to - behind;
            continue;
        };
        const start = w.from + m.start;
        const end = w.from + m.end;
        if (before) {
            core.out.write(w.buf[start..w.to]);
            w.to = start;
        } else {
            // Text that ends with a separator has no empty record after it.
            if (!first or end != w.to) core.out.write(w.buf[end..w.to]);
            w.to = end;
        }
        first = false;
        limit = start;
    }
}

const Span = core.regex.Span;

/// The separator that starts last and lies wholly in `s`. Without `whole`, `s` is
/// the end of longer input, and a match at its very start is not trusted because
/// what precedes it may matter.
fn lastMatch(s: []const u8, whole: bool) ?Span {
    if (regex != null) return lastRegex(s, whole);
    if (separator.len == 1) {
        const i = std.mem.lastIndexOfScalar(u8, s, separator[0]) orelse return null;
        return .{ .start = i, .end = i + 1 };
    }
    var to = s.len;
    while (to >= separator.len) {
        const i = std.mem.lastIndexOfScalar(u8, s[0 .. to - separator.len + 1], separator[0]) orelse return null;
        if (std.mem.eql(u8, s[i..][0..separator.len], separator)) return .{ .start = i, .end = i + separator.len };
        if (i == 0) return null;
        to = i + separator.len - 1;
    }
    return null;
}

/// Searches run forwards, so ever longer ends of `s` are tried until one has a
/// match, and then the last match in it is found.
fn lastRegex(s: []const u8, whole: bool) ?Span {
    var caps: [1]?Span = undefined;
    var back: usize = 32;
    while (s.len > 0) : (back *= 4) {
        const from = s.len -| back;
        if (regex.?.search(s, from, &caps)) {
            var best = caps[0].?;
            while (best.start + 1 < s.len and regex.?.search(s, best.start + 1, &caps)) {
                if (caps[0].?.start >= s.len) break;
                best = caps[0].?;
            }
            if (best.start < s.len and (best.start > 0 or whole)) return best;
        }
        if (from == 0) return null;
    }
    return null;
}
