//! What tools/compare_imap.py drives: a list of steps as JSON in, the answer to each out.

const std = @import("std");
const mail = @import("zig_mail");
const Connection = @import("net.zig").Connection;
const imap = mail.imap;
const data = mail.imap_data;

const Request = struct {
    server: []const u8,
    port: u16,
    mode: enum { starttls, implicit },
    ca: []const u8,
    user: []const u8,
    password: []const u8,
    /// Only this one, whatever else is offered.
    mechanism: []const u8,
    steps: []const Step,
};

const Step = struct {
    do: enum { list, create, rename, delete, select, unselect, status, append, search, fetch, sections, store, unstore, copy, move, expunge, idle },
    /// In UTF-8.
    name: []const u8 = "",
    to: []const u8 = "",
    message: []const u8 = "",
    uids: []const u32 = &.{},
    flags: []const []const u8 = &.{},
    subject: []const u8 = "",
    part: []const u32 = &.{},
    from: u32 = 0,
    count: u32 = 0,
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var buf: [1 << 16]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(init.io, &buf);
    const q = try std.json.parseFromSliceLeaky(Request, a, try in.interface.allocRemaining(a, .limited(256 << 20)), .{});
    const ca = try std.Io.Dir.cwd().readFileAlloc(init.io, q.ca, a, .limited(1 << 20));
    var n: Connection = undefined;
    try n.open(a, init.io, "127.0.0.1", q.port, q.server, ca);
    defer n.close();
    var c: imap.Client = .init(if (q.mode == .implicit) try n.encrypt(a) else n.plain());
    try c.hello(a);
    if (q.mode == .starttls) {
        try c.startTls(a);
        c.secured(try n.encrypt(a));
        try c.hello(a);
    }
    if (q.mechanism.len != 0) {
        const m = mail.sasl.Mechanism.parse(q.mechanism).?;
        if (!c.capabilities.auth.contains(m)) return error.NotOffered;
        c.capabilities.auth = .initOne(m);
    }
    c.login(a, .{ .user = q.user, .secret = .{ .password = q.password } }, .{ .ctx = null, .fillFn = random }) catch |e| {
        std.debug.print("{s}: {s}\n", .{ @errorName(e), c.refusal.text });
        return e;
    };
    var out_buf: [1 << 16]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    var j: std.json.Stringify = .{ .writer = &out.interface };
    try j.beginArray();
    try j.write(.{ .utf8 = c.utf8, .rev2 = c.capabilities.rev2 });
    for (q.steps) |s| step(a, &c, s, &j) catch |e| {
        if (e == error.WriteFailed) return e;
        try j.write(.{ .failed = @errorName(e), .text = c.refusal.text });
    };
    c.logout(a);
    try j.endArray();
    try out.interface.flush();
}

fn step(a: std.mem.Allocator, c: *imap.Client, s: Step, j: *std.json.Stringify) !void {
    const uids = try a.alloc(data.Range, s.uids.len);
    for (uids, s.uids) |*r, u| r.* = .one(u);
    switch (s.do) {
        .list => {
            const boxes = try c.list(a, .{ .wire = "*" });
            const names = try a.alloc([]const u8, boxes.len);
            for (names, boxes) |*to, b| to.* = b.text;
            return j.write(names);
        },
        .create => try c.create(a, try c.mailbox(a, s.name)),
        .rename => try c.rename(a, try c.mailbox(a, s.name), try c.mailbox(a, s.to)),
        .delete => try c.delete(a, try c.mailbox(a, s.name)),
        .select => {
            const r = try c.select(a, try c.mailbox(a, s.name), false);
            return j.write(.{ .exists = r.exists, .uid_next = r.uid_next, .uid_validity = r.uid_validity });
        },
        .unselect => try c.unselect(a),
        .status => return j.write(try c.status(a, try c.mailbox(a, s.name))),
        .append => return j.write(try c.append(a, try c.mailbox(a, s.name), s.message, try flags(s.flags), .{ .unix = 1_000_000_000, .offset_minutes = -210 })),
        .search => return j.write(try c.search(a, if (s.subject.len != 0) &.{.{ .subject = s.subject }} else &.{.unseen})),
        .fetch => {
            const got = try c.fetch(a, &.{.all}, .{ .flags = true, .received = true, .size = true, .envelope = true, .structure = true, .sections = &.{.{}} });
            try j.beginArray();
            for (got) |m| {
                try j.beginObject();
                try j.objectField("uid");
                try j.write(m.uid);
                try j.objectField("flags");
                try j.write(m.flags);
                try j.objectField("received");
                try j.write(m.received);
                try j.objectField("size");
                try j.write(m.size);
                try j.objectField("body");
                try hex(j, a, m.sections[0].?);
                const e = m.envelope.?;
                try j.objectField("subject");
                try hex(j, a, e.subject orelse "");
                try j.objectField("message_id");
                try hex(j, a, e.message_id orelse "");
                try j.objectField("to");
                try j.beginArray();
                for (e.to) |x| try hex(j, a, try std.mem.concat(a, u8, &.{ x.mailbox orelse "", "@", x.host orelse "" }));
                try j.endArray();
                // Every leaf as the server numbers it, and what is there.
                try j.objectField("parts");
                try j.beginArray();
                var path: [data.max_depth + 1]u32 = undefined;
                if (m.structure.?.isMultipart()) try leaves(a, c, j, m.uid, m.structure.?, &path, 0) else {
                    path[0] = 1;
                    try leaf(a, c, j, m.uid, m.structure.?, path[0..1]);
                }
                try j.endArray();
                try j.endObject();
            }
            return j.endArray();
        },
        .sections => {
            const got = try c.fetch(a, uids, .{ .sections = &.{
                .{ .part = s.part, .what = .header },
                .{ .part = s.part, .what = .text },
                .{ .part = s.part, .what = .fields, .names = &.{ "subject", "To" } },
                .{ .part = s.part, .what = .fields_not, .names = &.{ "To", "Subject" } },
                .{ .part = s.part, .from = s.from, .count = s.count },
            } });
            if (got.len != 1) return error.NotOne;
            try j.beginArray();
            for (got[0].sections) |x| try hex(j, a, x orelse return error.Missing);
            return j.endArray();
        },
        .store => try c.store(a, uids, .add, try flags(s.flags)),
        .unstore => try c.store(a, uids, .remove, try flags(s.flags)),
        .copy => return j.write(try c.copy(a, uids, try c.mailbox(a, s.to))),
        .move => return j.write(try c.move(a, uids, try c.mailbox(a, s.to))),
        .expunge => try c.expunge(a, uids),
        .idle => {
            try c.idle(a);
            try c.idleDone(a);
        },
    }
    return j.write(null);
}

fn leaves(a: std.mem.Allocator, c: *imap.Client, j: *std.json.Stringify, uid: u32, s: *const data.Structure, path: []u32, depth: usize) !void {
    for (s.children, 1..) |*x, i| {
        path[depth] = @intCast(i);
        if (x.isMultipart()) try leaves(a, c, j, uid, x, path, depth + 1) else try leaf(a, c, j, uid, x, path[0 .. depth + 1]);
    }
}

fn leaf(a: std.mem.Allocator, c: *imap.Client, j: *std.json.Stringify, uid: u32, s: *const data.Structure, path: []const u32) !void {
    const got = try c.fetch(a, &.{.one(uid)}, .{ .sections = &.{.{ .part = path }} });
    if (got.len != 1) return error.NotOne;
    const bytes = got[0].sections[0] orelse return error.Missing;
    if (bytes.len != s.size) return error.WrongSize;
    try j.beginArray();
    try hex(j, a, s.type);
    try hex(j, a, s.subtype);
    try hex(j, a, s.encoding);
    try hex(j, a, bytes);
    try j.endArray();
}

/// What the server says need not be UTF-8.
fn hex(j: *std.json.Stringify, a: std.mem.Allocator, s: []const u8) !void {
    try j.write(try std.fmt.allocPrint(a, "{x}", .{s}));
}

fn flags(words: []const []const u8) !data.Flags {
    var f: data.Flags = .{ .others = words };
    for (words, 0..) |w, i| if (std.mem.eql(u8, w, "\\Seen")) {
        f.seen = true;
        if (i != 0) return error.SeenFirst;
        f.others = words[1..];
    };
    return f;
}

fn random(_: ?*anyopaque, out: []u8) void {
    @import("zig_tls").system.entropy.fill(out);
}
