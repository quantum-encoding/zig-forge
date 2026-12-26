//! zmarkdown: Markdown files on a terminal, or as HTML or text.

const std = @import("std");
const Io = std.Io;
const md = @import("markdown");

const usage =
    \\Usage: zmarkdown [OPTION]... [FILE]...
    \\Shows Markdown files, or standard input, on the terminal.
    \\
    \\  --html             write HTML
    \\  --text             write only the words
    \\  --commonmark       CommonMark without GitHub's extensions
    \\  --raw-html=HOW     what becomes of HTML in the file, with --html:
    \\                     omit (default), escape, sanitize, filter, keep
    \\  --unsafe           with --html: keep HTML and links with any scheme
    \\  --width=N          columns (default: the terminal's, at most 100)
    \\  --color=WHEN       auto (default), always, never
    \\  --help, --version
    \\
;

const Output = enum { terminal, html, text };
const When = enum { auto, always, never };

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var err_buffer: [1024]u8 = undefined;
    var err_writer = Io.File.stderr().writerStreaming(io, &err_buffer);
    const err = &err_writer.interface;
    defer err.flush() catch {};
    var out_buffer: [64 << 10]u8 = undefined;
    var out_writer = Io.File.stdout().writerStreaming(io, &out_buffer);
    const out = &out_writer.interface;

    var output: Output = .terminal;
    var options: md.Options = .github;
    var html: md.html.Options = .{};
    var width: ?usize = null;
    var color: When = .auto;
    var files: std.ArrayList([]const u8) = .empty;
    var only_files = false;
    for (args[1..]) |arg| {
        const a: []const u8 = arg;
        if (only_files or a.len < 2 or a[0] != '-') {
            try files.append(arena, a);
        } else if (eql(a, "--")) {
            only_files = true;
        } else if (eql(a, "--html")) {
            output = .html;
        } else if (eql(a, "--text")) {
            output = .text;
        } else if (eql(a, "--commonmark")) {
            options = .commonmark;
        } else if (eql(a, "--unsafe")) {
            html.raw_html = .keep;
            html.any_scheme = true;
        } else if (eql(a, "--help")) {
            try out.writeAll(usage);
            try out.flush();
            return 0;
        } else if (eql(a, "--version")) {
            try out.writeAll("zmarkdown 0.1.0\n");
            try out.flush();
            return 0;
        } else {
            if (value(a, "--raw-html=")) |v| {
                if (std.meta.stringToEnum(md.html.RawHtml, v)) |x| {
                    html.raw_html = x;
                    continue;
                }
            } else if (value(a, "--width=")) |v| {
                if (std.fmt.parseInt(u16, v, 10)) |x| {
                    width = x;
                    continue;
                } else |_| {}
            } else if (value(a, "--color=")) |v| {
                if (std.meta.stringToEnum(When, v)) |x| {
                    color = x;
                    continue;
                }
            }
            try err.print("zmarkdown: bad option: {s}\nTry 'zmarkdown --help'.\n", .{shown(arena, a)});
            return 2;
        }
    }
    if (files.items.len == 0) try files.append(arena, "-");

    const tty = Io.File.stdout().isTty(io) catch false;
    const styles = switch (color) {
        .always => true,
        .never => false,
        .auto => tty and variable(init, "NO_COLOR").len == 0 and !eql(variable(init, "TERM"), "dumb"),
    };
    var status: u8 = 0;
    for (files.items, 0..) |name, i| {
        const source = read(io, init.gpa, name, options.max_len) catch |e| {
            try out.flush();
            try err.print("zmarkdown: {s}: {s}\n", .{ shown(arena, name), switch (e) {
                error.FileNotFound => "no such file",
                error.AccessDenied, error.PermissionDenied => "permission denied",
                error.IsDir => "is a directory",
                error.StreamTooLong => "too long",
                error.OutOfMemory => "out of memory",
                else => "cannot be read",
            } });
            try err.flush();
            status = 1;
            continue;
        };
        defer init.gpa.free(source);
        var doc = try md.parse(init.gpa, source, options);
        defer doc.deinit();
        if (i > 0 and output == .terminal) try out.writeAll("\n");
        (switch (output) {
            .html => md.html.render(&doc, out, html),
            .text => md.text.render(&doc, out),
            .terminal => md.terminal.render(&doc, init.gpa, out, .{ .width = width orelse columns(init, tty), .styles = styles }),
        }) catch |e| return failed(&out_writer, err, e);
    }
    out.flush() catch |e| return failed(&out_writer, err, e);
    return status;
}

fn failed(out: *Io.File.Writer, err: *Io.Writer, e: anyerror) u8 {
    // Whoever read the output has seen enough.
    if (out.err) |x| if (x == error.BrokenPipe) return 1;
    err.print("zmarkdown: {s}\n", .{if (e == error.OutOfMemory) "out of memory" else "cannot write"}) catch {};
    return 1;
}

fn variable(init: std.process.Init, name: []const u8) []const u8 {
    const empty: []const u8 = "";
    return init.environ_map.get(name) orelse empty;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn value(a: []const u8, name: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, a, name)) a[name.len..] else null;
}

/// A name for a message, without control characters.
fn shown(arena: std.mem.Allocator, name: []const u8) []const u8 {
    const s = arena.dupe(u8, name) catch return "?";
    for (s) |*c| if (c.* < ' ' or c.* >= 0x7f) {
        c.* = '?';
    };
    return s;
}

fn read(io: Io, gpa: std.mem.Allocator, name: []const u8, most: usize) ![]u8 {
    const stdin = eql(name, "-");
    const file: Io.File = if (stdin) .stdin() else try Io.Dir.cwd().openFile(io, name, .{});
    defer if (!stdin) file.close(io);
    if (!stdin and (try file.stat(io)).kind == .directory) return error.IsDir;
    var b: [4096]u8 = undefined;
    var r = file.readerStreaming(io, &b);
    // `allocRemaining` refuses what reaches the limit.
    return r.interface.allocRemaining(gpa, .limited(most + 1)) catch |e| switch (e) {
        error.ReadFailed => r.err orelse error.ReadFailed,
        else => e,
    };
}

fn columns(init: std.process.Init, tty: bool) usize {
    if (init.environ_map.get("COLUMNS")) |s| {
        if (std.fmt.parseInt(u16, s, 10)) |n| return n else |_| {}
    }
    const posix = std.posix;
    if (tty and @TypeOf(posix.winsize) == type and @hasDecl(posix.T, "IOCGWINSZ")) {
        var size: posix.winsize = undefined;
        const rc = posix.system.ioctl(posix.STDOUT_FILENO, posix.T.IOCGWINSZ, @intFromPtr(&size));
        if (posix.errno(rc) == .SUCCESS and size.col > 0) return @min(size.col, 100);
    }
    return 80;
}
