//! zmail: read and write mail from the command line. See README.md.

const std = @import("std");
const mail = @import("zig_mail");

const usage =
    \\zmail: read and write Internet mail
    \\
    \\  zmail show [FILE]               the message's structure and headers, as JSON
    \\  zmail text [FILE]               the first text part, as UTF-8
    \\  zmail extract FILE DIR          save every part that has a file name into DIR
    \\  zmail write [options] < TEXT    a message, on standard output
    \\
    \\Without FILE, or with "-", the message is read from standard input.
    \\
    \\Options for write:
    \\  --from ADDR, --to LIST, --cc LIST, --subject TEXT, --message-id-domain NAME
    \\  --attach FILE     may be repeated
    \\  --utf8            UTF-8 in headers, for transports with SMTPUTF8
    \\
    \\Exit status: 0 done, 1 failed, 2 wrong usage.
    \\
;

const max_message = 256 << 20;

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zmail: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

fn wrong(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zmail: " ++ fmt ++ "\n", args);
    std.process.exit(2);
}

const Context = struct {
    a: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,

    fn read(c: Context, path: []const u8) []const u8 {
        if (std.mem.eql(u8, path, "-")) {
            var buf: [4096]u8 = undefined;
            var r = std.Io.File.stdin().readerStreaming(c.io, &buf);
            return r.interface.allocRemaining(c.a, .limited(max_message)) catch |e| fail("standard input: {s}", .{@errorName(e)});
        }
        return std.Io.Dir.cwd().readFileAlloc(c.io, path, c.a, .limited(max_message)) catch |e| fail("{s}: {s}", .{ path, @errorName(e) });
    }

    fn message(c: Context, path: []const u8) mail.Message {
        return mail.Message.parse(c.a, c.read(path), .{}) catch |e| fail("{s}: {s}", .{ path, @errorName(e) });
    }
};

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    var it = try init.minimal.args.iterateAllocator(a);
    _ = it.next();
    var args: std.ArrayList([]const u8) = .empty;
    while (it.next()) |x| try args.append(a, x);
    var buf: [16384]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const c: Context = .{ .a = a, .io = init.io, .out = &stdout.interface };
    if (args.items.len == 0) {
        std.debug.print("{s}", .{usage});
        return 2;
    }
    const rest = args.items[1..];
    const command = args.items[0];
    if (std.mem.eql(u8, command, "help") or std.mem.eql(u8, command, "--help")) {
        try c.out.writeAll(usage);
    } else if (std.mem.eql(u8, command, "show")) {
        if (rest.len > 1) wrong("show takes one file", .{});
        try show(c, if (rest.len == 1) rest[0] else "-");
    } else if (std.mem.eql(u8, command, "text")) {
        if (rest.len > 1) wrong("text takes one file", .{});
        try showText(c, if (rest.len == 1) rest[0] else "-");
    } else if (std.mem.eql(u8, command, "extract")) {
        if (rest.len != 2) wrong("extract takes a file and a directory", .{});
        try extract(c, rest[0], rest[1]);
    } else if (std.mem.eql(u8, command, "write")) {
        try write(c, rest);
    } else wrong("unknown command {s}; see zmail help", .{command});
    try c.out.flush();
    return 0;
}

fn show(c: Context, path: []const u8) !void {
    const m = c.message(path);
    const root = m.root();
    var j: std.json.Stringify = .{ .writer = c.out, .options = .{ .whitespace = .indent_1 } };
    try j.beginObject();
    try j.objectField("subject");
    try j.write(try root.textOf(c.a, "Subject"));
    try j.objectField("date");
    try j.write(if (root.sentAt()) |d| d.unix else null);
    for ([_][]const u8{ "From", "To", "Cc" }) |name| {
        try j.objectField(name);
        const f = root.field(name) orelse {
            try j.write(null);
            continue;
        };
        const list = mail.address.parseMailboxes(c.a, f.value) catch |e| {
            try j.write(@errorName(e));
            continue;
        };
        try j.beginArray();
        for (list) |x| try j.write([_][]const u8{ try utf8(c, x.name), try utf8(c, x.local), try utf8(c, x.domain) });
        try j.endArray();
    }
    try j.objectField("parts");
    try j.beginArray();
    for (m.parts) |*p| {
        try j.beginObject();
        try j.objectField("depth");
        try j.write(p.depth);
        try j.objectField("type");
        try j.write(p.content_type.main);
        try j.objectField("params");
        try j.beginArray();
        for (p.content_type.params) |x| try j.write([_][]const u8{ try utf8(c, x.name), x.value });
        try j.endArray();
        if (try p.fileName(c.a)) |name| {
            try j.objectField("filename");
            try j.write(name);
        }
        try j.objectField("encoding");
        try j.write(@tagName(p.encoding));
        inline for (comptime std.meta.fieldNames(mail.message.Defects)) |name| if (@field(p.defects, name)) {
            try j.objectField(name);
            try j.write(true);
        };
        try j.objectField("headers");
        try j.beginArray();
        for (p.fields) |f| try j.write([_][]const u8{ f.name, try utf8(c, try mail.header.unfold(c.a, f.value)) });
        try j.endArray();
        if (p.first_child == null) {
            const d = try p.decoded(c.a);
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(d.bytes, &hash, .{});
            try j.objectField("size");
            try j.write(d.bytes.len);
            try j.objectField("sha256");
            try j.write(&std.fmt.bytesToHex(hash, .lower));
        }
        try j.endObject();
    }
    try j.endArray();
    try j.endObject();
    try c.out.writeByte('\n');
}

fn utf8(c: Context, s: []const u8) ![]const u8 {
    var out: mail.text.List = .empty;
    try mail.text.appendUtf8(c.a, &out, s, .replace);
    return out.items;
}

fn showText(c: Context, path: []const u8) !void {
    const m = c.message(path);
    const part = for (m.parts) |*p| {
        if (std.mem.eql(u8, p.content_type.main, "text/plain")) break p;
    } else for (m.parts) |*p| {
        if (std.mem.eql(u8, p.content_type.major(), "text")) break p;
    } else fail("no text part", .{});
    const body = part.textBody(c.a) catch |e| fail("{s}", .{@errorName(e)});
    // It goes to a terminal, so only line ends and tabs are let through.
    var it = std.mem.splitScalar(u8, body, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try c.out.writeByte('\n');
        first = false;
        try c.out.writeAll(try utf8(c, std.mem.trimEnd(u8, line, "\r")));
    }
}

fn extract(c: Context, path: []const u8, dir_path: []const u8) !void {
    const m = c.message(path);
    var dir = std.Io.Dir.cwd().openDir(c.io, dir_path, .{}) catch |e| fail("{s}: {s}", .{ dir_path, @errorName(e) });
    defer dir.close(c.io);
    for (m.parts, 0..) |*p, i| {
        if (p.first_child != null) continue;
        const given = try p.fileName(c.a) orelse continue;
        const name = try mail.safeFileName(c.a, given) orelse try std.fmt.allocPrint(c.a, "part-{d}", .{i});
        const bytes = (try p.decoded(c.a)).bytes;
        // Never over a file that is there, nor through a link.
        var target = name;
        var n: usize = 1;
        const file = while (true) : (n += 1) {
            break dir.createFile(c.io, target, .{ .exclusive = true }) catch |e| {
                if (e != error.PathAlreadyExists or n > 1000) fail("{s}: {s}", .{ target, @errorName(e) });
                target = try std.fmt.allocPrint(c.a, "{d}-{s}", .{ n, name });
                continue;
            };
        };
        defer file.close(c.io);
        file.writeStreamingAll(c.io, bytes) catch |e| fail("{s}: {s}", .{ target, @errorName(e) });
        try c.out.print("{s}\n", .{target});
    }
}

fn mailboxes(c: Context, option: []const u8, list: []const u8) []const mail.Mailbox {
    return mail.address.parseMailboxes(c.a, list) catch |e| wrong("{s} {s}: {s}", .{ option, list, @errorName(e) });
}

fn write(c: Context, args: []const []const u8) !void {
    var draft: mail.Draft = .{
        .from = &.{},
        .date = .{ .unix = std.Io.Clock.real.now(c.io).toSeconds() },
        .body = .{ .text = .{ .text = "" } },
    };
    var utf8_headers = false;
    var domain: ?[]const u8 = null;
    var parts: std.ArrayList(mail.Body) = .empty;
    try parts.append(c.a, draft.body);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const o = args[i];
        if (std.mem.eql(u8, o, "--utf8")) {
            utf8_headers = true;
            continue;
        }
        i += 1;
        if (i == args.len) wrong("{s} needs a value", .{o});
        const v = args[i];
        if (std.mem.eql(u8, o, "--from")) draft.from = mailboxes(c, o, v) //
        else if (std.mem.eql(u8, o, "--to")) draft.to = mailboxes(c, o, v) //
        else if (std.mem.eql(u8, o, "--cc")) draft.cc = mailboxes(c, o, v) //
        else if (std.mem.eql(u8, o, "--subject")) draft.subject = v //
        else if (std.mem.eql(u8, o, "--message-id-domain")) domain = v //
        else if (std.mem.eql(u8, o, "--attach")) {
            try parts.append(c.a, .{ .data = .{ .bytes = c.read(v), .disposition = .{ .file_name = std.fs.path.basename(v) } } });
        } else wrong("unknown option {s}", .{o});
    }
    if (draft.from.len == 0) wrong("--from is needed", .{});
    var random: std.Io = c.io;
    const entropy: mail.Entropy = .{
        .ctx = &random,
        .fillFn = struct {
            fn f(ctx: ?*anyopaque, out: []u8) void {
                const io: *std.Io = @ptrCast(@alignCast(ctx.?));
                // A boundary or an identifier that can be guessed is worse than no message.
                io.randomSecure(out) catch |e| fail("no randomness: {s}", .{@errorName(e)});
            }
        }.f,
    };
    draft.message_id = mail.compose.messageId(c.a, entropy, domain orelse draft.from[0].domain) catch |e| wrong("--message-id-domain: {s}", .{@errorName(e)});
    parts.items[0] = .{ .text = .{ .text = c.read("-") } };
    draft.body = if (parts.items.len == 1) parts.items[0] else .{ .multipart = .{ .parts = parts.items } };
    mail.compose.write(c.out, &draft, .{ .utf8 = utf8_headers, .entropy = entropy }) catch |e| fail("{s}", .{@errorName(e)});
}
