//! zmdns: browse, resolve, query and register services on the local link.

const std = @import("std");
const mdns = @import("zig_mdns");
const net = @import("net.zig");
const posix = std.posix;
const Engine = mdns.Engine;
const Name = mdns.Name;
const Record = mdns.Record;

const usage =
    \\Usage: zmdns [options] <command>
    \\
    \\  browse TYPE                     list services of a type, e.g. _http._tcp
    \\  resolve INSTANCE TYPE           host, port, attributes and addresses of a service
    \\  query NAME [TYPE]               any record; TYPE is A when not given
    \\  types                           list service types
    \\  register INSTANCE TYPE[,SUBTYPE...] PORT [KEY=VALUE...]
    \\                                  offer a service until interrupted
    \\
    \\Options:
    \\  -i INTERFACE                    only this interface (repeatable)
    \\  -t SECONDS                      stop after this time
    \\  -1                              stop at the first answer
    \\  -4, -6                          only IPv4 or IPv6 transport
    \\  --host LABEL                    host name for register, without .local
    \\  -h, --help                      show this help
    \\
    \\Names use the DNS escapes \. \\ and \DDD. Exit status 1: nothing was found in time.
    \\
;

const Command = enum { browse, resolve, query, types, register };

const Link = struct {
    engine: Engine,
    index: u32,
    name: [16]u8,
    name_len: u8,
    present: bool = true,
    addresses: [mdns.engine.max_addresses]mdns.Assigned = undefined,
    count: usize = 0,
    owner: mdns.Owner = .host,

    fn label(l: *const Link) []const u8 {
        return l.name[0..l.name_len];
    }

    /// Whether the interface has other addresses than before; they are taken over.
    fn update(l: *Link, a: []const mdns.Assigned) bool {
        const same = l.count == a.len and for (l.addresses[0..l.count], a) |x, y| {
            if (!x.address.eql(y.address) or x.prefix != y.prefix) break false;
        } else true;
        @memcpy(l.addresses[0..a.len], a);
        l.count = a.len;
        return !same;
    }
};

var interrupted: std.atomic.Value(bool) = .init(false);

fn onSignal(_: posix.SIG) callconv(.c) void {
    interrupted.store(true, .monotonic);
}

const App = struct {
    gpa: std.mem.Allocator,
    out: *std.Io.Writer,
    command: Command,
    once: bool = false,
    found: bool = false,
    /// What register claims.
    host: ?[]const u8 = null,
    links: std.ArrayList(*Link) = .empty,
    sockets: net.Sockets = undefined,

    fn refresh(app: *App, now: i64) !void {
        var list: net.List = .{};
        net.interfaces(&list);
        for (app.links.items) |l| {
            const i = for (list.slice()) |*x| {
                if (x.index == l.index and x.usable) break x;
            } else {
                if (l.present) try app.out.print("- link {s}\n", .{l.label()});
                l.present = false;
                continue;
            };
            const back = !l.present;
            l.present = true;
            if (l.update(i.assigned())) try l.engine.setHost(now, app.host, i.assigned());
            if (back) l.engine.restart(now);
            var elsewhere: [2 * mdns.engine.max_addresses]mdns.Address = undefined;
            var n: usize = 0;
            for (list.slice()) |*other| for (other.assigned()) |a| if (other.index != l.index and n < elsewhere.len) {
                elsewhere[n] = a.address;
                n += 1;
            };
            l.engine.setElsewhere(elsewhere[0..n]);
        }
    }
};

fn refuse(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zmdns: " ++ fmt ++ "\n", args);
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var words: std.ArrayList([]const u8) = .empty;
    var only: std.ArrayList([]const u8) = .empty;
    var limit: ?i64 = null;
    var once = false;
    var four = true;
    var six = true;
    var host: ?[]const u8 = null;
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    while (args.next()) |arg| {
        // What follows register is data, except options in front of it.
        const data = words.items.len > 1 and std.mem.eql(u8, words.items[0], "register");
        if (data or arg.len < 2 or arg[0] != '-') {
            try words.append(arena, arg);
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = posix.system.write(1, usage, usage.len);
            return;
        } else if (std.mem.eql(u8, arg, "-i")) {
            try only.append(arena, args.next() orelse refuse("-i needs an interface", .{}));
        } else if (std.mem.eql(u8, arg, "-t")) {
            limit = std.fmt.parseInt(u31, args.next() orelse "", 10) catch refuse("-t needs a number of seconds", .{});
        } else if (std.mem.eql(u8, arg, "-1")) {
            once = true;
        } else if (std.mem.eql(u8, arg, "-4")) {
            six = false;
        } else if (std.mem.eql(u8, arg, "-6")) {
            four = false;
        } else if (std.mem.eql(u8, arg, "--host")) {
            host = args.next() orelse refuse("--host needs a name", .{});
        } else refuse("unknown option: {s}\n{s}", .{ arg, usage });
    }
    if (!four and !six) refuse("-4 and -6 exclude each other", .{});
    const w = words.items;
    if (w.len == 0) refuse("no command\n{s}", .{usage});
    const command = std.meta.stringToEnum(Command, w[0]) orelse refuse("unknown command: {s}\n{s}", .{ w[0], usage });
    const enough = switch (command) {
        .browse => w.len == 2,
        .resolve => w.len == 3,
        .query => w.len == 2 or w.len == 3,
        .types => w.len == 1,
        .register => w.len >= 4,
    };
    if (!enough) refuse("wrong number of arguments for {t}\n{s}", .{ command, usage });

    var buffer: [4096]u8 = undefined;
    // Others may write to the same file, so its position has to move along.
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    var app: App = .{ .gpa = init.gpa, .out = &stdout.interface, .command = command, .once = once };

    var questions: [3]struct { name: Name, type: mdns.Type } = undefined;
    var question_count: usize = 1;
    var service: mdns.Service = undefined;
    switch (command) {
        .types => questions[0] = .{ .name = try mdns.name.join(&.{}, mdns.name.service_types), .type = .PTR },
        .browse => {
            const t, const subtypes = parseType(arena, w[1]);
            if (subtypes.len > 1) refuse("browse for one subtype at a time", .{});
            const n = if (subtypes.len == 1) t.subtype(subtypes[0]) else t.name();
            questions[0] = .{ .name = n catch refuse("not a service type: {s}", .{w[1]}), .type = .PTR };
        },
        .resolve => {
            const t, _ = parseType(arena, w[2]);
            const n = t.instance(w[1]) catch |e| refuse("not an instance name: {t}", .{e});
            questions[0] = .{ .name = n, .type = .SRV };
            questions[1] = .{ .name = n, .type = .TXT };
            question_count = 2;
        },
        .query => {
            const n = mdns.name.parse(w[1]) catch |e| refuse("not a name: {t}", .{e});
            questions[0] = .{ .name = n, .type = if (w.len == 3) parseRecordType(w[2]) else .A };
        },
        .register => {
            const t, const subtypes = parseType(arena, w[2]);
            const data = try arena.alloc(u8, 1300);
            service = .{
                .instance = w[1],
                .type = t,
                .port = std.fmt.parseInt(u16, w[3], 10) catch 0,
                .txt = mdns.txt.build(data, w[4..]) catch |e| refuse("attributes: {t}", .{e}),
                .subtypes = subtypes,
            };
            if (service.port == 0) refuse("not a port: {s}", .{w[3]});
            question_count = 0;
        },
    }

    app.sockets = .open(four, six);
    if (app.sockets.four == null and app.sockets.six == null) net.fatal("cannot open port {d}", .{mdns.port});
    if (command == .register) app.host = host orelse try ownName(arena, app.sockets.shared);

    var list: net.List = .{};
    net.interfaces(&list);
    for (list.slice()) |*i| {
        const chosen = if (only.items.len == 0) i.usable and !i.loopback and !i.point_to_point else for (only.items) |o| {
            if (std.mem.eql(u8, o, i.name())) break i.usable;
        } else false;
        if (!chosen or !app.sockets.join(i.index)) continue;
        const l = try arena.create(Link);
        l.* = .{
            .engine = try Engine.init(init.gpa, net.random, .{ .unicast = !app.sockets.shared }),
            .index = i.index,
            .name = i.name_buf,
            .name_len = i.name_len,
        };
        try app.links.append(arena, l);
    }
    if (app.links.items.len == 0) net.fatal("no interface to use", .{});

    const act: posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.INT, &act, null);
    posix.sigaction(.TERM, &act, null);

    var now = net.now();
    try app.refresh(now);
    for (app.links.items) |l| {
        for (questions[0..question_count]) |q| _ = try l.engine.ask(now, q.name, q.type);
        if (command == .register) l.owner = l.engine.offer(now, service) catch |e| refuse("cannot offer this: {t}", .{e});
    }
    const end = if (limit) |s| now + s * 1000 else std.math.maxInt(i64);
    var look = now + 5000;
    while (!interrupted.load(.monotonic) and now < end) {
        try pump(&app, now);
        if (app.once and app.found) break;
        try app.out.flush();
        var wake = @min(end, look);
        for (app.links.items) |l| if (l.present) {
            if (l.engine.nextWake()) |t| wake = @min(wake, t);
        };
        app.sockets.wait(wake -| now);
        now = net.now();
        if (now >= look) {
            try app.refresh(now);
            look = now + 5000;
        }
    }
    if (command == .register) for (app.links.items) |l| {
        l.engine.withdrawAll();
        send(&app, l, now);
    };
    try app.out.flush();
    for (app.links.items) |l| l.engine.deinit();
    if (command != .register and !app.found) std.process.exit(1);
}

fn pump(app: *App, now: i64) !void {
    var buf: [mdns.message.max_message + 1]u8 = undefined;
    // Not for ever: others must not keep us from sending.
    for (0..256) |_| {
        const r = app.sockets.receive(&buf) orelse break;
        for (app.links.items) |l| if (l.index == r.interface and l.present) l.engine.receive(now, r.packet);
    }
    for (app.links.items) |l| if (l.present) {
        send(app, l, now);
        while (l.engine.nextEvent(now)) |e| try show(app, l, now, e);
    };
}

fn send(app: *App, l: *Link, now: i64) void {
    var buf: [1452]u8 = undefined;
    while (l.engine.poll(now, &buf)) |out| app.sockets.send(out, l.index);
}

fn show(app: *App, l: *Link, now: i64, event: mdns.Event) !void {
    const w = app.out;
    switch (event) {
        .added, .removed => |r| {
            if (event == .added) app.found = true;
            // The host behind a service is looked up as soon as it is known.
            if (app.command == .resolve and event == .added and r.type == .SRV) if (mdns.message.Srv.parse(r.rdata)) |s| {
                const target = try mdns.name.join(&.{}, s.target);
                _ = l.engine.ask(now, target, .A) catch {};
                _ = l.engine.ask(now, target, .AAAA) catch {};
            };
            try w.print("{s} {s} ", .{ if (event == .added) "+" else "-", l.label() });
            try printRecord(w, r);
            try w.writeByte('\n');
        },
        .claimed, .renamed => |owner| {
            try w.print("{s} {s} ", .{ if (event == .claimed) "claimed" else "renamed", l.label() });
            try mdns.name.printText(w, l.engine.label(owner), "\\");
            try w.writeByte('\n');
        },
        .overflow => try w.print("! {s} too many records, some are not shown\n", .{l.label()}),
    }
}

fn printRecord(w: *std.Io.Writer, r: Record) !void {
    try mdns.name.print(w, r.name);
    if (std.enums.tagName(mdns.Type, r.type)) |t| try w.print(" {s}", .{t}) else try w.print(" TYPE{d}", .{@backingInt(r.type)});
    switch (r.type) {
        .A => try w.print(" {f}", .{mdns.Address{ .ip4 = r.rdata[0..4].* }}),
        .AAAA => try w.print(" {f}", .{mdns.Address{ .ip6 = r.rdata[0..16].* }}),
        .PTR, .CNAME, .NS, .DNAME => {
            try w.writeByte(' ');
            try mdns.name.print(w, r.rdata);
        },
        .SRV => if (mdns.message.Srv.parse(r.rdata)) |s| {
            try w.print(" {d} {d} {d} ", .{ s.priority, s.weight, s.port });
            try mdns.name.print(w, s.target);
        },
        .TXT => {
            var rest = r.rdata;
            while (rest.len != 0) {
                const n = @min(rest.len - 1, rest[0]);
                try w.writeAll(" \"");
                try mdns.name.printText(w, rest[1..][0..n], "\"\\");
                try w.writeByte('"');
                rest = rest[1 + n ..];
            }
        },
        .NSEC => {
            try w.writeAll(" only");
            for (1..256) |t| if (mdns.message.nsecHas(r.rdata, @fromBackingInt(@intCast(t))) orelse break) {
                if (std.enums.tagName(mdns.Type, @fromBackingInt(@intCast(t)))) |x| try w.print(" {s}", .{x}) else try w.print(" TYPE{d}", .{t});
            };
        },
        else => try w.print(" {x}", .{r.rdata}),
    }
}

fn parseType(arena: std.mem.Allocator, text: []const u8) struct { mdns.ServiceType, []const []const u8 } {
    var parts = std.mem.splitScalar(u8, text, ',');
    const t = mdns.ServiceType.parse(parts.first()) catch refuse("not a service type: {s} (write _name._tcp or _name._udp)", .{text});
    var subtypes: std.ArrayList([]const u8) = .empty;
    while (parts.next()) |p| subtypes.append(arena, p) catch refuse("out of memory", .{});
    return .{ t, subtypes.items };
}

fn parseRecordType(text: []const u8) mdns.Type {
    var buf: [16]u8 = undefined;
    if (text.len <= buf.len) if (std.meta.stringToEnum(mdns.Type, std.ascii.upperString(&buf, text))) |t| return t;
    const n = std.fmt.parseInt(u16, text, 10) catch refuse("not a record type: {s}", .{text});
    return @fromBackingInt(@intCast(n));
}

/// The machine's name, with something added when another responder on it may use that name.
fn ownName(arena: std.mem.Allocator, shared: bool) ![]const u8 {
    var uts: posix.utsname = undefined;
    const full = if (posix.errno(posix.system.uname(&uts)) == .SUCCESS) std.mem.sliceTo(&uts.nodename, 0) else "";
    var label = full[0 .. std.mem.indexOfScalar(u8, full, '.') orelse full.len];
    if (label.len == 0) label = "host";
    label = label[0..@min(label.len, 50)];
    if (!shared) return arena.dupe(u8, label);
    return std.fmt.allocPrint(arena, "{s}-{x:0>4}", .{ label, net.random.int(u16) });
}
