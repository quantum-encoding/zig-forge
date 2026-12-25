//! IMAP (RFC 9051, and servers that only know RFC 3501), the client's side, over the caller's
//! transport. Messages are named by their unique identifiers only: the other numbers change
//! under one's feet.
//!
//! Lines and literals are told apart before anything is parsed, so an answer that makes no sense
//! costs one call and not the connection.

const std = @import("std");
const Allocator = std.mem.Allocator;
const data = @import("imap_data.zig");
const date = @import("date.zig");
const line = @import("line.zig");
const sasl = @import("sasl.zig");
const text = @import("text.zig");
const Entropy = @import("compose.zig").Entropy;
const Transport = line.Transport;
const Lexer = data.Lexer;
const Range = data.Range;

pub const Limits = struct {
    /// Bytes of one answer, literals included: the largest message that can be read at once.
    response: usize = 64 << 20,
    /// Bytes of all the answers to one command.
    command: usize = 1 << 30,
    /// The same without the literals. Every list that is made of an answer grows with these bytes
    /// only, and takes many times their size in memory.
    text: usize = 32 << 20,
    /// Messages, mailboxes, or ranges of a search or a copy that one command can give.
    items: usize = 1_000_000,
};

pub const Capabilities = struct {
    rev1: bool = false,
    rev2: bool = false,
    starttls: bool = false,
    login_disabled: bool = false,
    sasl_ir: bool = false,
    enable: bool = false,
    idle: bool = false,
    move: bool = false,
    uidplus: bool = false,
    unselect: bool = false,
    /// Literals without waiting: of any length, or up to 4096 bytes.
    literal_plus: bool = false,
    literal_minus: bool = false,
    auth: sasl.Set = .empty,

    fn parse(words: []const u8) Capabilities {
        var c: Capabilities = .{};
        const names = .{ .rev1 = "IMAP4rev1", .rev2 = "IMAP4rev2", .starttls = "STARTTLS", .login_disabled = "LOGINDISABLED", .sasl_ir = "SASL-IR", .enable = "ENABLE", .idle = "IDLE", .move = "MOVE", .uidplus = "UIDPLUS", .unselect = "UNSELECT", .literal_plus = "LITERAL+", .literal_minus = "LITERAL-" };
        var it = std.mem.tokenizeAny(u8, words, " \r\n");
        while (it.next()) |w| {
            inline for (comptime std.meta.fieldNames(@TypeOf(names))) |n| if (std.ascii.eqlIgnoreCase(w, @field(names, n))) {
                @field(c, n) = true;
            };
            if (std.ascii.startsWithIgnoreCase(w, "AUTH=")) if (sasl.Mechanism.parse(w["AUTH=".len..])) |m| c.auth.insert(m);
        }
        if (c.rev2) {
            // Part of it (RFC 9051 appendix E).
            inline for (.{ "sasl_ir", "enable", "idle", "move", "uidplus", "unselect", "literal_minus" }) |n| @field(c, n) = true;
        }
        return c;
    }
};

pub const Code = struct {
    /// "TRYCREATE", as the server writes it.
    name: []const u8,
    args: []const u8,

    pub fn is(c: Code, name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(c.name, name);
    }
};

/// What the server says of a command, or of itself.
pub const Status = struct {
    kind: enum { ok, no, bad, bye, preauth } = .ok,
    code: ?Code = null,
    /// UTF-8 without controls. Written by the server.
    text: []const u8 = "",
};

pub const Error = line.Error || error{
    OutOfMemory,
    /// The server does not speak IMAP, or said something nobody asked for.
    BadResponse,
    /// The server said no; `Client.refusal` says what.
    Refused,
    /// More than `Limits` allows.
    TooLarge,
};

pub const ArgumentError = Error || error{BadArgument};
pub const OptionalError = ArgumentError || error{Unsupported};

/// A mailbox as it is called on this connection.
pub const Name = struct {
    wire: []const u8,

    pub const inbox: Name = .{ .wire = "INBOX" };
};

pub const Mailbox = struct {
    name: Name,
    /// The name to show: UTF-8 without controls.
    text: []const u8,
    /// Between the levels of a name; null if there are none.
    delimiter: ?u8,
    /// "\Noselect", "\HasChildren", "\Sent" (RFC 6154).
    attributes: []const []const u8,

    pub fn has(m: Mailbox, attribute: []const u8) bool {
        for (m.attributes) |x| if (std.ascii.eqlIgnoreCase(x, attribute)) return true;
        return false;
    }

    pub fn isSelectable(m: Mailbox) bool {
        return !m.has("\\Noselect") and !m.has("\\NonExistent");
    }
};

pub const Selected = struct {
    /// Unique identifiers kept from another time are good only if this is the same.
    uid_validity: u32 = 0,
    /// The next message gets this one or a higher one. 0 if the server did not say.
    uid_next: u32 = 0,
    exists: u32 = 0,
    read_only: bool = false,
    /// The flags that can be kept; "\*" among the others allows new ones.
    permanent_flags: ?data.Flags = null,
};

pub const MailboxStatus = struct {
    messages: u32 = 0,
    unseen: u32 = 0,
    uid_next: u32 = 0,
    uid_validity: u32 = 0,
};

/// Something that happened to the selected mailbox while a command ran.
pub const Change = union(enum) {
    /// So many messages now.
    exists: u32,
    /// The message with this number is gone, and all behind it have moved up by one.
    expunged: u32,
    message: data.Message,
    /// To be shown to the user.
    alert: []const u8,
};

pub const Observer = struct {
    ctx: *anyopaque,
    /// `change` is good until this returns. Do not use the client in here.
    changedFn: *const fn (ctx: *anyopaque, change: Change) void,
};

pub const Items = struct {
    flags: bool = false,
    received: bool = false,
    size: bool = false,
    envelope: bool = false,
    structure: bool = false,
    sections: []const data.Section = &.{},
};

pub const Key = union(enum) {
    all,
    answered,
    deleted,
    draft,
    flagged,
    seen,
    unanswered,
    undeleted,
    undraft,
    unflagged,
    unseen,
    keyword: []const u8,
    unkeyword: []const u8,
    /// Parts of the field, in UTF-8, without regard to case.
    from: []const u8,
    to: []const u8,
    cc: []const u8,
    bcc: []const u8,
    subject: []const u8,
    body: []const u8,
    /// Header or body.
    text: []const u8,
    /// An empty value finds every message with the field.
    header: struct { name: []const u8, value: []const u8 },
    /// By the day the server got the message; the time does not count.
    before: date.Date,
    on: date.Date,
    since: date.Date,
    sentbefore: date.Date,
    senton: date.Date,
    sentsince: date.Date,
    larger: u32,
    smaller: u32,
    uid: []const Range,
    not: *const Key,
    either: [2]*const Key,
    /// All of them.
    group: []const Key,
};

/// Where the copies are, if the server tells (RFC 4315). The n-th of `from` is the n-th of `to`.
pub const Copied = struct {
    uid_validity: u32,
    from: []const Range,
    to: []const Range,
};

pub const Appended = struct { uid_validity: u32, uid: u32 };

pub const Client = struct {
    in: line.Input,
    limits: Limits = .{},
    observer: ?Observer = null,
    capabilities: Capabilities = .{},
    /// Why the last call gave `error.Refused`, or the server's goodbye with `error.Closed`.
    refusal: Status = .{},
    /// Messages in the selected mailbox.
    exists: u32 = 0,
    /// Broken: after an error in the conversation itself, every call gives `error.Closed`.
    state: enum { new, greeted, ready, authenticated, selected, idle, broken } = .new,
    /// The server takes UTF-8 for names and searches.
    utf8: bool = false,
    known: bool = false,
    tag: u32 = 0,
    /// Counts for `Limits.text`.
    text_read: usize = 0,

    /// What a call returns is in the `a` it got; `refusal` in that of the call that failed.
    pub fn init(transport: Transport) Client {
        return .{ .in = .{ .transport = transport } };
    }

    /// Waits for the greeting and asks what the server can do. If it lets this client in as it
    /// is, the state is `.authenticated` afterwards and `login` is not to be called.
    pub fn hello(c: *Client, a: Allocator) Error!void {
        if (c.state == .broken) return error.Closed;
        std.debug.assert(c.state == .new or c.state == .greeted);
        c.known = false;
        var preauth = false;
        if (c.state == .new) {
            var buf: text.List = .empty;
            const s = switch (try c.next(a, &buf)) {
                .status => |s| s,
                else => return c.broken(error.BadResponse),
            };
            c.learn(s);
            switch (s.kind) {
                .ok => {},
                .preauth => preauth = true,
                .bye => return c.goodbye(s),
                .no, .bad => return c.broken(error.BadResponse),
            }
            c.state = .greeted;
        }
        if (!c.known) try c.simple(a, "CAPABILITY");
        if (!c.known) return c.broken(error.BadResponse);
        c.state = if (preauth) .authenticated else .ready;
        if (preauth) try c.enable(a);
    }

    /// Asks for TLS. When this returns, do the handshake on the same connection, call `secured`,
    /// then `hello` again. On an error do not go on without TLS, or whoever sits in between
    /// decides. A server that lets the client in before TLS is one such error.
    pub fn startTls(c: *Client, a: Allocator) (Error || error{Unsupported})!void {
        if (c.state == .broken) return error.Closed;
        std.debug.assert(!c.in.transport.secure);
        if (c.state != .ready) return c.broken(error.BadResponse);
        if (!c.capabilities.starttls) return error.Unsupported;
        try c.simple(a, "STARTTLS");
        c.state = .broken; // until `secured`
        // What came behind the answer was not protected and must not be read as if it were.
        if (!c.in.isEmpty()) return error.BadResponse;
    }

    /// The connection inside TLS. Nothing said before counts.
    pub fn secured(c: *Client, transport: Transport) void {
        std.debug.assert(transport.secure and c.in.isEmpty());
        c.* = .{ .in = .{ .transport = transport }, .limits = c.limits, .observer = c.observer, .state = .greeted };
    }

    /// Only over a connection that is secure.
    pub fn login(c: *Client, a: Allocator, credentials: sasl.Credentials, entropy: Entropy) (Error || sasl.Error || error{NotSecure})!void {
        if (c.state == .broken) return error.Closed;
        std.debug.assert(c.state == .ready);
        if (!c.in.transport.secure) return error.NotSecure;
        c.known = false;
        if (sasl.Exchange.init(credentials, c.capabilities.auth, c.in.transport.binding, entropy)) |x| {
            var exchange = x;
            try c.authenticate(a, &exchange);
        } else |e| {
            if (e != error.NoMechanism or credentials.secret != .password or c.capabilities.login_disabled) return e;
            var cmd = try c.command(a, "LOGIN");
            cmd.string(credentials.user) catch |x| return if (x == error.OutOfMemory) error.OutOfMemory else error.BadCredentials;
            cmd.string(credentials.secret.password) catch |x| return if (x == error.OutOfMemory) error.OutOfMemory else error.BadCredentials;
            _ = try c.run(&cmd, Nothing{});
        }
        c.state = .authenticated;
        if (!c.known) try c.simple(a, "CAPABILITY");
        try c.enable(a);
    }

    fn authenticate(c: *Client, a: Allocator, x: *sasl.Exchange) (Error || sasl.Error)!void {
        const name = @tagName(x.mechanism);
        var pending = try x.initial(a);
        c.tag += 1;
        if (pending != null and c.capabilities.sasl_ir) {
            try c.write(try std.fmt.allocPrint(a, "A{d} AUTHENTICATE {s} {b64}\r\n", .{ c.tag, name, pending.? }));
            pending = null;
        } else try c.write(try std.fmt.allocPrint(a, "A{d} AUTHENTICATE {s}\r\n", .{ c.tag, name }));
        var failure: ?sasl.Error = null;
        var budget = c.limits.command;
        c.text_read = 0;
        while (true) {
            var buf: text.List = .empty;
            const r = try c.next(a, &buf);
            budget = std.math.sub(usize, budget, buf.items.len) catch return c.broken(error.TooLarge);
            switch (r) {
                .tagged => |s| {
                    c.learn(s);
                    if (failure) |e| {
                        if (s.kind == .ok) c.state = .broken;
                        return e;
                    }
                    if (s.kind != .ok) return c.refused(s);
                    x.finish() catch |e| {
                        c.state = .broken;
                        return e;
                    };
                    return;
                },
                .status, .data => _ = c.handle(a, r, Nothing{}) catch |e| return c.broken(e),
                .more => |challenge| {
                    if (failure != null) return c.broken(error.BadResponse);
                    const answer = if (pending) |s| s else c.challenged(a, x, challenge) catch |e| {
                        // Without the server's proof there is nothing more to say to it.
                        if (e == error.OutOfMemory or e == error.ServerNotVerified) {
                            c.state = .broken;
                            return e;
                        }
                        failure = e;
                        try c.write("*\r\n");
                        continue;
                    };
                    pending = null;
                    try c.write(try std.fmt.allocPrint(a, "{b64}\r\n", .{answer}));
                },
            }
        }
    }

    fn challenged(_: *Client, a: Allocator, x: *sasl.Exchange, challenge: []const u8) sasl.Error![]const u8 {
        const decoder = std.base64.standard.Decoder;
        const s = std.mem.trim(u8, challenge, " ");
        const raw = try a.alloc(u8, decoder.calcSizeForSlice(s) catch return error.BadChallenge);
        decoder.decode(raw, s) catch return error.BadChallenge;
        return x.respond(a, raw);
    }

    /// The new revision, with its UTF-8 names, if the server has both.
    fn enable(c: *Client, a: Allocator) Error!void {
        c.utf8 = c.capabilities.rev2 and !c.capabilities.rev1;
        if (!c.capabilities.rev2 or !c.capabilities.rev1) return;
        const Sink = struct {
            c: *Client,
            fn take(s: @This(), _: Allocator, e: Event) Error!bool {
                if (e != .data or !e.data.is("ENABLED")) return false;
                var it = std.mem.tokenizeAny(u8, e.data.lexer.s[e.data.lexer.i..], " \r\n");
                while (it.next()) |w| if (std.ascii.eqlIgnoreCase(w, "IMAP4rev2")) {
                    s.c.utf8 = true;
                };
                return false;
            }
        };
        var cmd = try c.command(a, "ENABLE IMAP4rev2");
        _ = c.run(&cmd, Sink{ .c = c }) catch |e| if (e != error.Refused) return e;
    }

    /// `name` in UTF-8, with the server's delimiter between the levels.
    pub fn mailbox(c: *const Client, a: Allocator, name: []const u8) error{ OutOfMemory, BadArgument }!Name {
        if (name.len == 0 or !std.unicode.utf8ValidateSlice(name) or text.hasControl(name)) return error.BadArgument;
        return .{ .wire = if (c.utf8) name else try data.encodeName(a, name) };
    }

    /// `pattern`: a name in which "*" stands for anything and "%" for anything within one level.
    pub fn list(c: *Client, a: Allocator, pattern: Name) ArgumentError![]const Mailbox {
        try c.need(.authenticated);
        const Sink = struct {
            out: std.ArrayList(Mailbox) = .empty,
            c: *const Client,
            fn take(s: *@This(), m: Allocator, e: Event) Error!bool {
                if (e != .data or !e.data.is("LIST")) return false;
                if (s.out.items.len == s.c.limits.items) return error.TooLarge;
                var l = e.data.lexer;
                l.spaces();
                const attributes = try l.words(m);
                l.spaces();
                const delimiter = try l.nstring(m) orelse "";
                l.spaces();
                const wire = try l.astring(m);
                const decoded = if (s.c.utf8) wire else try data.decodeName(m, wire) orelse wire;
                var shown: text.List = .empty;
                try text.appendUtf8(m, &shown, decoded, .replace);
                try s.out.append(m, .{ .name = .{ .wire = wire }, .text = shown.items, .delimiter = if (delimiter.len == 1) delimiter[0] else null, .attributes = attributes });
                return true;
            }
        };
        var cmd = try c.command(a, "LIST \"\"");
        try cmd.string(pattern.wire);
        var sink: Sink = .{ .c = c };
        _ = try c.run(&cmd, &sink);
        return sink.out.items;
    }

    /// `read_only`: nothing done here changes the mailbox, \Seen included.
    pub fn select(c: *Client, a: Allocator, name: Name, read_only: bool) ArgumentError!Selected {
        try c.need(.authenticated);
        const Sink = struct {
            r: Selected = .{},
            fn take(s: *@This(), m: Allocator, e: Event) Error!bool {
                const code = if (e == .code) e.code else return false;
                if (code.is("UIDVALIDITY")) s.r.uid_validity = try data.parseNumber(u32, code.args);
                if (code.is("UIDNEXT")) s.r.uid_next = try data.parseNumber(u32, code.args);
                if (!code.is("PERMANENTFLAGS")) return false;
                var l: Lexer = .{ .s = code.args };
                s.r.permanent_flags = try .parse(m, &l);
                return true;
            }
        };
        var cmd = try c.command(a, if (read_only) "EXAMINE" else "SELECT");
        try cmd.string(name.wire);
        // Even a refusal closes the mailbox that was open.
        c.state = .authenticated;
        c.exists = 0;
        var sink: Sink = .{};
        const s = try c.run(&cmd, &sink);
        c.state = .selected;
        sink.r.exists = c.exists;
        sink.r.read_only = if (s.code) |code| code.is("READ-ONLY") else read_only;
        return sink.r;
    }

    /// Closes the mailbox, and removes nothing.
    pub fn unselect(c: *Client, a: Allocator) (Error || error{Unsupported})!void {
        try c.need(.selected);
        if (!c.capabilities.unselect) return error.Unsupported;
        try c.simple(a, "UNSELECT");
        c.state = .authenticated;
    }

    pub fn status(c: *Client, a: Allocator, name: Name) ArgumentError!MailboxStatus {
        try c.need(.authenticated);
        const Sink = struct {
            name: Name,
            r: ?MailboxStatus = null,
            fn take(s: *@This(), m: Allocator, e: Event) Error!bool {
                if (e != .data or !e.data.is("STATUS")) return false;
                var l = e.data.lexer;
                l.spaces();
                const got = try l.astring(m);
                if (!std.mem.eql(u8, got, s.name.wire) and !(std.ascii.eqlIgnoreCase(got, "INBOX") and std.ascii.eqlIgnoreCase(s.name.wire, "INBOX"))) return false;
                l.spaces();
                try l.expect('(');
                var r: MailboxStatus = .{};
                while (true) {
                    l.spaces();
                    if (l.take(')')) break;
                    const item = try l.word();
                    l.spaces();
                    const names = .{ .messages = "MESSAGES", .unseen = "UNSEEN", .uid_next = "UIDNEXT", .uid_validity = "UIDVALIDITY" };
                    inline for (comptime std.meta.fieldNames(MailboxStatus)) |n| {
                        if (std.ascii.eqlIgnoreCase(item, @field(names, n))) {
                            @field(r, n) = try l.number(u32);
                            break;
                        }
                    } else try l.skip();
                }
                s.r = r;
                return false;
            }
        };
        var cmd = try c.command(a, "STATUS");
        try cmd.string(name.wire);
        try cmd.raw(" (MESSAGES UNSEEN UIDNEXT UIDVALIDITY)");
        var sink: Sink = .{ .name = name };
        _ = try c.run(&cmd, &sink);
        return sink.r orelse error.BadResponse;
    }

    pub fn create(c: *Client, a: Allocator, name: Name) ArgumentError!void {
        return c.named(a, "CREATE", &.{name});
    }

    /// With all that is in it.
    pub fn delete(c: *Client, a: Allocator, name: Name) ArgumentError!void {
        return c.named(a, "DELETE", &.{name});
    }

    pub fn rename(c: *Client, a: Allocator, from: Name, to: Name) ArgumentError!void {
        return c.named(a, "RENAME", &.{ from, to });
    }

    pub fn subscribe(c: *Client, a: Allocator, name: Name) ArgumentError!void {
        return c.named(a, "SUBSCRIBE", &.{name});
    }

    pub fn unsubscribe(c: *Client, a: Allocator, name: Name) ArgumentError!void {
        return c.named(a, "UNSUBSCRIBE", &.{name});
    }

    fn named(c: *Client, a: Allocator, verb: []const u8, names: []const Name) ArgumentError!void {
        try c.need(.authenticated);
        var cmd = try c.command(a, verb);
        for (names) |n| try cmd.string(n.wire);
        _ = try c.run(&cmd, Nothing{});
    }

    /// Messages that are not there are left out, and so is their order: sort by `uid` if it
    /// matters.
    pub fn fetch(c: *Client, a: Allocator, uids: []const Range, items: Items) ArgumentError![]data.Message {
        try c.need(.selected);
        var cmd = try c.command(a, "UID FETCH");
        const wanted = try cmd.ranges(uids);
        try cmd.raw(" (UID");
        inline for (.{ "flags", "received", "size", "envelope", "structure" }, .{ "FLAGS", "INTERNALDATE", "RFC822.SIZE", "ENVELOPE", "BODYSTRUCTURE" }) |n, word| if (@field(items, n)) try cmd.raw(" " ++ word);
        for (items.sections) |s| {
            var w: std.Io.Writer.Allocating = .init(a);
            s.write(&w.writer) catch |e| return if (e == error.WriteFailed) error.OutOfMemory else error.BadArgument;
            try cmd.raw(" ");
            try cmd.raw(w.written());
        }
        try cmd.raw(")");
        const Sink = struct {
            c: *const Client,
            wanted: []const Range,
            sections: []const data.Section,
            out: std.ArrayList(data.Message) = .empty,
            by_uid: std.AutoHashMapUnmanaged(u32, usize) = .empty,

            fn take(s: *@This(), m: Allocator, e: Event) Error!bool {
                if (e != .message or e.message.uid == 0 or !contains(s.wanted, e.message.uid)) return false;
                const at = try s.by_uid.getOrPut(m, e.message.uid);
                if (at.found_existing) {
                    s.out.items[at.value_ptr.*].merge(e.message);
                    return true;
                }
                at.value_ptr.* = s.out.items.len;
                if (s.out.items.len == s.c.limits.items) return error.TooLarge;
                try s.out.append(m, e.message);
                return true;
            }
        };
        var sink: Sink = .{ .c = c, .wanted = wanted, .sections = items.sections };
        _ = try c.run(&cmd, &sink);
        return sink.out.items;
    }

    /// The messages for which all of `keys` hold.
    pub fn search(c: *Client, a: Allocator, keys: []const Key) ArgumentError![]const Range {
        try c.need(.selected);
        if (keys.len == 0) return error.BadArgument;
        var cmd = try c.command(a, "UID SEARCH");
        const start = cmd.bytes.items.len;
        for (keys) |k| try cmd.key(k);
        // Names of the character set only where they are needed: not every server knows any.
        if (!c.utf8 and !text.isAscii(cmd.bytes.items)) {
            const charset = " CHARSET UTF-8";
            try cmd.bytes.insertSlice(a, start, charset);
            for (cmd.stops.items) |*s| s.* += charset.len;
        }
        const Sink = struct {
            tag: u32,
            max: usize,
            out: std.ArrayList(Range) = .empty,

            fn take(s: *@This(), m: Allocator, e: Event) Error!bool {
                if (e != .data) return false;
                var l = e.data.lexer;
                if (e.data.is("SEARCH")) {
                    while (!l.atEnd()) {
                        if (l.peek() == '(') { // MODSEQ
                            try l.skip();
                            continue;
                        }
                        const n = try l.number(u32);
                        if (n == 0) return error.BadResponse;
                        const items = s.out.items;
                        if (items.len != 0 and items[items.len - 1].last +| 1 == n) items[items.len - 1].last = n else try addRange(m, &s.out, s.max, .one(n));
                    }
                } else if (e.data.is("ESEARCH")) {
                    l.spaces();
                    if (l.take('(')) {
                        if (!std.ascii.eqlIgnoreCase(try l.word(), "TAG")) return error.BadResponse;
                        l.spaces();
                        const tag = try l.astring(m);
                        l.spaces();
                        try l.expect(')');
                        if (tag.len < 2 or tag[0] != 'A' or (data.parseNumber(u32, tag[1..]) catch 0) != s.tag) return false;
                    }
                    var uid = false;
                    while (!l.atEnd()) {
                        const w = try l.word();
                        if (std.ascii.eqlIgnoreCase(w, "UID")) {
                            uid = true;
                            continue;
                        }
                        l.spaces();
                        if (std.ascii.eqlIgnoreCase(w, "ALL")) {
                            // Without "UID" they are numbers of the other kind.
                            if (!uid) return error.BadResponse;
                            try addRanges(m, &s.out, s.max, try l.word());
                        } else try l.skip();
                    }
                }
                return false;
            }
        };
        var sink: Sink = .{ .tag = c.tag, .max = c.limits.items };
        _ = try c.run(&cmd, &sink);
        return data.normalize(sink.out.items);
    }

    pub const Store = enum { add, remove, replace };

    pub fn store(c: *Client, a: Allocator, uids: []const Range, how: Store, flags: data.Flags) ArgumentError!void {
        try c.need(.selected);
        var cmd = try c.command(a, "UID STORE");
        _ = try cmd.ranges(uids);
        try cmd.raw(switch (how) {
            .add => " +FLAGS.SILENT ",
            .remove => " -FLAGS.SILENT ",
            .replace => " FLAGS.SILENT ",
        });
        try cmd.flags(flags);
        _ = try c.run(&cmd, Nothing{});
    }

    pub fn copy(c: *Client, a: Allocator, uids: []const Range, to: Name) ArgumentError!?Copied {
        return c.transfer(a, "UID COPY", uids, to);
    }

    pub fn move(c: *Client, a: Allocator, uids: []const Range, to: Name) OptionalError!?Copied {
        if (!c.capabilities.move) return error.Unsupported;
        return c.transfer(a, "UID MOVE", uids, to);
    }

    fn transfer(c: *Client, a: Allocator, verb: []const u8, uids: []const Range, to: Name) ArgumentError!?Copied {
        try c.need(.selected);
        const Sink = struct {
            max: usize,
            r: ?Copied = null,
            fn take(s: *@This(), m: Allocator, e: Event) Error!bool {
                if (e != .code or !e.code.is("COPYUID")) return false;
                var it = std.mem.tokenizeScalar(u8, e.code.args, ' ');
                const validity = try data.parseNumber(u32, it.next() orelse return error.BadResponse);
                // In the order in which they are written: it says which became which.
                var from: std.ArrayList(Range) = .empty;
                try addRanges(m, &from, s.max, it.next() orelse return error.BadResponse);
                var into: std.ArrayList(Range) = .empty;
                try addRanges(m, &into, s.max, it.next() orelse return error.BadResponse);
                if (count(from.items) != count(into.items)) return error.BadResponse;
                s.r = .{ .uid_validity = validity, .from = from.items, .to = into.items };
                return true;
            }
        };
        var cmd = try c.command(a, verb);
        _ = try cmd.ranges(uids);
        try cmd.string(to.wire);
        var sink: Sink = .{ .max = c.limits.items };
        _ = try c.run(&cmd, &sink);
        return sink.r;
    }

    /// Removes those of the messages that have \Deleted.
    pub fn expunge(c: *Client, a: Allocator, uids: []const Range) OptionalError!void {
        try c.need(.selected);
        // Without it only "EXPUNGE", which removes what others have marked as well.
        if (!c.capabilities.uidplus) return error.Unsupported;
        var cmd = try c.command(a, "UID EXPUNGE");
        _ = try cmd.ranges(uids);
        _ = try c.run(&cmd, Nothing{});
    }

    /// Removes every message in the mailbox that has \Deleted, whoever marked it.
    pub fn expungeAll(c: *Client, a: Allocator) Error!void {
        try c.need(.selected);
        try c.simple(a, "EXPUNGE");
    }

    /// Puts a message into a mailbox. Lines may end with LF alone; CRLF is sent. Null if the
    /// server does not tell the new message's identifier. After `error.Closed` or
    /// `error.TransportFailed` it may be there or not.
    pub fn append(c: *Client, a: Allocator, to: Name, message: []const u8, flags: data.Flags, received: ?date.Date) ArgumentError!?Appended {
        try c.need(.authenticated);
        var bytes: text.List = .empty;
        try bytes.ensureTotalCapacity(a, message.len + message.len / 32);
        var at: usize = 0;
        while (at < message.len) {
            const l = text.lineAt(message, at);
            at = l.next;
            if (std.mem.indexOfAny(u8, l.text, "\r\x00") != null) return error.BadArgument;
            try bytes.appendSlice(a, l.text);
            if (l.ended) try bytes.appendSlice(a, "\r\n");
        }
        if (bytes.items.len == 0) return error.BadArgument; // would cancel the command (RFC 3502)
        var cmd = try c.command(a, "APPEND");
        try cmd.string(to.wire);
        try cmd.raw(" ");
        try cmd.flags(flags);
        if (received) |d| {
            var w: std.Io.Writer.Allocating = .init(a);
            data.writeDate(&w.writer, d, true) catch |e| return if (e == error.WriteFailed) error.OutOfMemory else error.BadArgument;
            try cmd.bytes.print(a, " \"{s}\"", .{w.written()});
        }
        try cmd.literal(bytes.items);
        const s = try c.run(&cmd, Nothing{});
        const code = s.code orelse return null;
        if (!code.is("APPENDUID")) return null;
        var it = std.mem.tokenizeScalar(u8, code.args, ' ');
        const validity = data.parseNumber(u32, it.next() orelse "") catch return null;
        return .{ .uid_validity = validity, .uid = data.parseNumber(u32, it.next() orelse "") catch return null };
    }

    /// Lets the server tell what has changed.
    pub fn noop(c: *Client, a: Allocator) Error!void {
        try c.need(.authenticated);
        try c.simple(a, "NOOP");
    }

    /// The server tells what changes as it happens, until `idleDone`; no other call in between.
    /// End it after less than 29 minutes and begin again, or the server may hang up.
    pub fn idle(c: *Client, a: Allocator) (Error || error{Unsupported})!void {
        try c.need(.selected);
        if (!c.capabilities.idle) return error.Unsupported;
        c.tag += 1;
        try c.write(try std.fmt.allocPrint(a, "A{d} IDLE\r\n", .{c.tag}));
        if (try c.until(a, Nothing{}, true)) |s| return if (s.kind == .ok) c.broken(error.BadResponse) else c.refused(s);
        c.state = .idle;
    }

    /// Reads one answer and tells the observer. Blocks: wait until there is something to read on
    /// the connection, unless `in.isEmpty()` is false. `a` can be emptied after each call.
    pub fn idleNext(c: *Client, a: Allocator) Error!void {
        if (c.state == .broken) return error.Closed;
        std.debug.assert(c.state == .idle);
        c.text_read = 0;
        var buf: text.List = .empty;
        const r = try c.next(a, &buf);
        if (r == .tagged or r == .more) return c.broken(error.BadResponse);
        _ = try c.handle(a, r, Nothing{});
    }

    pub fn idleDone(c: *Client, a: Allocator) Error!void {
        if (c.state == .broken) return error.Closed;
        std.debug.assert(c.state == .idle);
        try c.write("DONE\r\n");
        const s = (try c.until(a, Nothing{}, false)).?;
        c.state = .selected;
        if (s.kind != .ok) return c.refused(s);
    }

    /// Says goodbye. Errors do not matter here.
    pub fn logout(c: *Client, a: Allocator) void {
        if (c.state == .broken) return;
        c.simple(a, "LOGOUT") catch {};
        c.state = .broken;
    }

    fn need(c: *Client, state: enum { authenticated, selected }) error{Closed}!void {
        if (c.state == .broken) return error.Closed;
        std.debug.assert(c.state == .selected or c.state == .authenticated and state == .authenticated);
    }

    fn command(c: *Client, a: Allocator, verb: []const u8) Error!Command {
        c.tag += 1;
        var cmd: Command = .{ .a = a, .c = c };
        try cmd.bytes.print(a, "A{d} {s}", .{ c.tag, verb });
        return cmd;
    }

    fn simple(c: *Client, a: Allocator, verb: []const u8) Error!void {
        var cmd = try c.command(a, verb);
        _ = try c.run(&cmd, Nothing{});
    }

    /// Sends the command, waits before each literal that needs it, and gives the answers to
    /// `sink`, whose `take` tells whether it kept anything of them.
    fn run(c: *Client, cmd: *Command, sink: anytype) Error!Status {
        try cmd.raw("\r\n");
        var at: usize = 0;
        for (cmd.stops.items) |stop| {
            try c.write(cmd.bytes.items[at..stop]);
            at = stop;
            // Refused already: without the go-ahead the literal would be taken for commands. And a
            // yes to what was not sent yet is none.
            if (try c.until(cmd.a, sink, true)) |s| return if (s.kind == .ok) c.broken(error.BadResponse) else c.refused(s);
        }
        try c.write(cmd.bytes.items[at..]);
        const s = (try c.until(cmd.a, sink, false)).?;
        return if (s.kind == .ok) s else c.refused(s);
    }

    /// Reads up to the answer that ends the command, or with `go` up to the go-ahead: null.
    fn until(c: *Client, a: Allocator, sink: anytype, go: bool) Error!?Status {
        var budget = c.limits.command;
        c.text_read = 0;
        var failure: ?Error = null;
        var buf: text.List = .empty;
        while (true) {
            buf.clearRetainingCapacity();
            const r = try c.next(a, &buf);
            budget = std.math.sub(usize, budget, buf.items.len) catch return c.broken(error.TooLarge);
            const kept = c.handle(a, r, sink) catch |e| kept: {
                if (c.state == .broken) return e;
                if (e != error.BadResponse) return c.broken(e);
                failure = e;
                break :kept true;
            };
            if (r == .tagged) return failure orelse r.tagged;
            if (r == .more) {
                if (!go) return c.broken(error.BadResponse);
                if (failure) |_| return c.broken(error.BadResponse);
                return null;
            }
            if (kept) buf = .empty;
        }
    }

    /// Whether something in the answer is still needed.
    fn handle(c: *Client, a: Allocator, r: Response, sink: anytype) Error!bool {
        switch (r) {
            .more => return false,
            .tagged, .status => |s| {
                c.learn(s);
                if (s.kind == .bye) {
                    // The answer to LOGOUT comes behind it, and nobody needs that one.
                    return c.goodbye(s);
                }
                const code = s.code orelse return false;
                if (code.is("ALERT")) c.tell(.{ .alert = s.text });
                return sink.take(a, .{ .code = code });
            },
            .data => |d| {
                if (d.number) |n| {
                    if (d.is("EXISTS")) {
                        c.exists = n;
                        c.tell(.{ .exists = n });
                    } else if (d.is("EXPUNGE")) {
                        if (n == 0 or n > c.exists) return error.BadResponse;
                        c.exists -= 1;
                        c.tell(.{ .expunged = n });
                    } else if (d.is("FETCH")) {
                        if (n == 0) return error.BadResponse;
                        var l = d.lexer;
                        l.spaces();
                        const sections: []const data.Section = if (@hasField(Pointee(@TypeOf(sink)), "sections")) sink.sections else &.{};
                        const m: data.Message = try .parse(a, &l, n, sections);
                        if (!l.atEnd()) return error.BadResponse;
                        if (try sink.take(a, .{ .message = m })) return true;
                        c.tell(.{ .message = m });
                    }
                    return false;
                }
                if (d.is("CAPABILITY")) {
                    c.capabilities = .parse(d.lexer.s[d.lexer.i..]);
                    c.known = true;
                }
                return sink.take(a, .{ .data = d });
            },
        }
    }

    fn learn(c: *Client, s: Status) void {
        const code = s.code orelse return;
        if (!code.is("CAPABILITY")) return;
        c.capabilities = .parse(code.args);
        c.known = true;
    }

    fn tell(c: *Client, change: Change) void {
        if (c.observer) |o| o.changedFn(o.ctx, change);
    }

    fn refused(c: *Client, s: Status) error{Refused} {
        c.refusal = s;
        return error.Refused;
    }

    fn goodbye(c: *Client, s: Status) error{Closed} {
        c.refusal = s;
        c.state = .broken;
        return error.Closed;
    }

    fn broken(c: *Client, e: Error) Error {
        c.state = .broken;
        return e;
    }

    fn write(c: *Client, bytes: []const u8) Error!void {
        c.in.transport.sendAll(bytes) catch |e| return c.broken(e);
    }

    /// One answer with its literals. What it returns points into `buf`, if not into `a`.
    fn next(c: *Client, a: Allocator, buf: *text.List) Error!Response {
        return c.read(a, buf) catch |e| c.broken(switch (e) {
            error.BadLine => error.BadResponse,
            else => |x| x,
        });
    }

    fn readLine(c: *Client, a: Allocator, buf: *text.List) (Error || error{BadLine})!void {
        const start = buf.items.len;
        try c.in.lineInto(a, buf, @min(c.limits.response - start, c.limits.text -| c.text_read));
        c.text_read += buf.items.len - start;
    }

    fn read(c: *Client, a: Allocator, buf: *text.List) (Error || error{BadLine})!Response {
        const max = c.limits.response;
        try c.readLine(a, buf);
        var s = buf.items[0 .. buf.items.len - 2];
        if (s.len != 0 and s[0] == '+') return .{ .more = s[1..] };
        const space = std.mem.indexOfScalar(u8, s, ' ') orelse return error.BadResponse;
        if (!std.mem.eql(u8, s[0..space], "*")) {
            var tag: [11]u8 = undefined;
            if (!std.mem.eql(u8, s[0..space], std.fmt.bufPrint(&tag, "A{d}", .{c.tag}) catch unreachable)) return error.BadResponse; // zig-lens-ignore: CATCH-UNREACHABLE a u32 has ten digits
            const r = try parseStatus(a, s[space + 1 ..]) orelse return error.BadResponse;
            if (r.kind == .bye or r.kind == .preauth) return error.BadResponse;
            return .{ .tagged = r };
        }
        if (try parseStatus(a, s[space + 1 ..])) |r| return .{ .status = r };
        // Only here can a line go on after a literal. Only what follows the last literal is looked
        // at: the end of a message must not be taken for the head of another one.
        var start: usize = 0;
        while (literalAtEnd(buf.items[start .. buf.items.len - 2])) |n| {
            if (n > max - buf.items.len) return error.TooLarge;
            // Once, with room for the rest of the line: growing step by step costs several times as much.
            try buf.ensureTotalCapacityPrecise(a, buf.items.len + n + 256);
            var left = n;
            while (left != 0) {
                const bytes = try c.in.some(left);
                try buf.appendSlice(a, bytes);
                left -= bytes.len;
            }
            start = buf.items.len;
            try c.readLine(a, buf);
        }
        s = buf.items[0 .. buf.items.len - 2];
        var l: Lexer = .{ .s = s, .i = space };
        l.spaces();
        var word = try l.word();
        var number: ?u32 = null;
        if (std.ascii.isDigit(word[0])) {
            number = try data.parseNumber(u32, word);
            l.spaces();
            word = try l.word();
        }
        return .{ .data = .{ .number = number, .word = word, .lexer = l } };
    }
};

fn Pointee(comptime T: type) type {
    return if (@typeInfo(T) == .pointer) std.meta.Child(T) else T;
}

const Data = struct {
    number: ?u32,
    word: []const u8,
    /// Behind the word.
    lexer: Lexer,

    fn is(d: Data, word: []const u8) bool {
        return std.ascii.eqlIgnoreCase(d.word, word);
    }
};

const Response = union(enum) {
    /// "+", and what follows it.
    more: []const u8,
    tagged: Status,
    status: Status,
    data: Data,
};

const Event = union(enum) {
    code: Code,
    data: Data,
    message: data.Message,
};

const Nothing = struct {
    fn take(_: Nothing, _: Allocator, _: Event) Error!bool {
        return false;
    }
};

/// Null if the first word is none of the five.
fn parseStatus(a: Allocator, s: []const u8) Allocator.Error!?Status {
    const end = std.mem.indexOfScalar(u8, s, ' ') orelse s.len;
    var r: Status = .{ .kind = inline for (.{ "OK", "NO", "BAD", "BYE", "PREAUTH" }, .{ .ok, .no, .bad, .bye, .preauth }) |w, k| {
        if (std.ascii.eqlIgnoreCase(s[0..end], w)) break k;
    } else return null };
    var rest = std.mem.trimStart(u8, s[end..], " ");
    if (rest.len != 0 and rest[0] == '[') if (std.mem.indexOfScalar(u8, rest, ']')) |close| {
        const code = rest[1..close];
        const space = std.mem.indexOfScalar(u8, code, ' ') orelse code.len;
        r.code = .{ .name = try a.dupe(u8, code[0..space]), .args = try a.dupe(u8, std.mem.trim(u8, code[space..], " ")) };
        rest = std.mem.trimStart(u8, rest[close + 1 ..], " ");
    };
    var out: text.List = .empty;
    try text.appendUtf8(a, &out, rest, .replace);
    r.text = out.items;
    return r;
}

/// The n of "{n}" at the end. An atom cannot have a brace in it, and a quoted string does not end
/// like that.
fn literalAtEnd(s: []const u8) ?usize {
    if (s.len < 3 or s[s.len - 1] != '}') return null;
    var i = s.len - 1;
    while (i != 0 and std.ascii.isDigit(s[i - 1])) i -= 1;
    if (i == 0 or s[i - 1] != '{' or i == s.len - 1) return null;
    return std.fmt.parseInt(usize, s[i .. s.len - 1], 10) catch std.math.maxInt(usize);
}

fn contains(ranges: []const Range, uid: u32) bool {
    var low: usize = 0;
    var high = ranges.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (uid > ranges[mid].last) low = mid + 1 else high = mid;
    }
    return low < ranges.len and uid >= ranges[low].first;
}

fn count(ranges: []const Range) u64 {
    var n: u64 = 0;
    for (ranges) |r| n += @as(u64, r.last - r.first) + 1;
    return n;
}

fn addRange(a: Allocator, out: *std.ArrayList(Range), max: usize, r: Range) Error!void {
    if (out.items.len >= max) return error.TooLarge;
    try out.append(a, r);
}

fn addRanges(a: Allocator, out: *std.ArrayList(Range), max: usize, s: []const u8) Error!void {
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |x| try addRange(a, out, max, try data.parseRange(x));
}

const Command = struct {
    a: Allocator,
    c: *const Client,
    bytes: text.List = .empty,
    /// Where the server has to say "+" before more is sent.
    stops: std.ArrayList(usize) = .empty,

    fn raw(cmd: *Command, s: []const u8) Allocator.Error!void {
        try cmd.bytes.appendSlice(cmd.a, s);
    }

    /// With a space in front.
    fn string(cmd: *Command, s: []const u8) (Allocator.Error || error{BadArgument})!void {
        if (s.len > 1000 or std.mem.indexOfAny(u8, s, "\r\n\x00") != null or !text.isAscii(s) and !(cmd.c.utf8 and std.unicode.utf8ValidateSlice(s))) return cmd.literal(s);
        try cmd.raw(" \"");
        for (s) |c| {
            if (c == '"' or c == '\\') try cmd.raw("\\");
            try cmd.bytes.append(cmd.a, c);
        }
        try cmd.raw("\"");
    }

    fn literal(cmd: *Command, s: []const u8) (Allocator.Error || error{BadArgument})!void {
        if (std.mem.indexOfScalar(u8, s, 0) != null) return error.BadArgument;
        const x = cmd.c.capabilities;
        const at_once = x.literal_plus or x.literal_minus and s.len <= 4096;
        try cmd.bytes.print(cmd.a, " {{{d}{s}}}\r\n", .{ s.len, if (at_once) "+" else "" });
        if (!at_once) try cmd.stops.append(cmd.a, cmd.bytes.items.len);
        try cmd.raw(s);
    }

    /// Returns them in order.
    fn ranges(cmd: *Command, uids: []const Range) (Allocator.Error || error{BadArgument})![]const Range {
        if (uids.len == 0) return error.BadArgument;
        for (uids) |r| if (r.first == 0 or r.first > r.last) return error.BadArgument;
        const sorted = data.normalize(try cmd.a.dupe(Range, uids));
        for (sorted, 0..) |r, i| {
            try cmd.bytes.print(cmd.a, "{c}{d}", .{ @as(u8, if (i == 0) ' ' else ','), r.first });
            if (r.last != r.first) try cmd.bytes.print(cmd.a, ":{d}", .{r.last});
        }
        return sorted;
    }

    fn flags(cmd: *Command, f: data.Flags) (Allocator.Error || error{BadArgument})!void {
        var w: std.Io.Writer.Allocating = .init(cmd.a);
        f.write(&w.writer) catch |e| return if (e == error.WriteFailed) error.OutOfMemory else error.BadArgument;
        try cmd.raw(w.written());
    }

    fn key(cmd: *Command, k: Key) (Allocator.Error || error{BadArgument})!void {
        switch (k) {
            .not, .either, .group, .uid => {},
            inline else => |_, tag| {
                try cmd.raw(" ");
                try cmd.raw(comptime name: {
                    const lower = @tagName(tag);
                    var upper: [lower.len]u8 = undefined;
                    _ = std.ascii.upperString(&upper, lower);
                    const out = upper;
                    break :name &out;
                });
            },
        }
        switch (k) {
            .keyword, .unkeyword => |s| {
                if (!data.isAtom(s)) return error.BadArgument;
                try cmd.raw(" ");
                try cmd.raw(s);
            },
            .from, .to, .cc, .bcc, .subject, .body, .text => |s| try cmd.searchString(s),
            .header => |h| {
                if (!data.isAtom(h.name)) return error.BadArgument;
                try cmd.string(h.name);
                try cmd.searchString(h.value);
            },
            .before, .on, .since, .sentbefore, .senton, .sentsince => |d| {
                var w: std.Io.Writer.Allocating = .init(cmd.a);
                data.writeDate(&w.writer, d, false) catch |e| return if (e == error.WriteFailed) error.OutOfMemory else error.BadArgument;
                try cmd.raw(" ");
                try cmd.raw(w.written());
            },
            .larger, .smaller => |n| try cmd.bytes.print(cmd.a, " {d}", .{n}),
            .uid => |r| {
                try cmd.raw(" UID");
                _ = try cmd.ranges(r);
            },
            .not => |x| {
                try cmd.raw(" NOT");
                try cmd.key(x.*);
            },
            .either => |x| {
                try cmd.raw(" OR");
                for (x) |y| try cmd.key(y.*);
            },
            .group => |list| {
                if (list.len == 0) return error.BadArgument;
                try cmd.raw(" (");
                const at = cmd.bytes.items.len;
                for (list) |x| try cmd.key(x);
                // The space in front of the first.
                _ = cmd.bytes.orderedRemove(at);
                for (cmd.stops.items) |*s| if (s.* > at) {
                    s.* -= 1;
                };
                try cmd.raw(")");
            },
            else => {},
        }
    }

    fn searchString(cmd: *Command, s: []const u8) (Allocator.Error || error{BadArgument})!void {
        if (!std.unicode.utf8ValidateSlice(s) or text.hasControl(s)) return error.BadArgument;
        try cmd.string(s);
    }
};

const t = std.testing;
const Script = line.Script;

const Run = struct {
    arena: std.heap.ArenaAllocator = .init(t.allocator),
    sent: std.Io.Writer.Allocating = .init(t.allocator),
    script: Script = undefined,
    changes: text.List = .empty,

    fn deinit(r: *Run) void {
        r.arena.deinit();
        r.sent.deinit();
    }

    fn start(r: *Run, peer: []const u8, piece: usize, secure: bool) Client {
        r.script = .{ .peer = peer, .piece = piece, .by_line = true, .sent_to = &r.sent.writer };
        r.sent.clearRetainingCapacity();
        r.changes = .empty;
        var c: Client = .init(r.script.transport());
        c.in.transport.secure = secure;
        c.observer = .{ .ctx = r, .changedFn = changed };
        return c;
    }

    /// Logged in, with the inbox open and 3 messages in it. `peer` begins with the answer to A2.
    fn open(r: *Run, capabilities: []const u8, peer: []const u8, piece: usize) !Client {
        const a = r.arena.allocator();
        var c = r.start(try std.mem.concat(a, u8, &.{ "* PREAUTH [CAPABILITY ", capabilities, "] hi\r\n* 3 EXISTS\r\nA1 OK [READ-WRITE] done\r\n", peer }), piece, true);
        try c.hello(a);
        _ = try c.select(a, .inbox, false);
        r.sent.clearRetainingCapacity();
        r.changes.clearRetainingCapacity();
        return c;
    }

    fn changed(ctx: *anyopaque, change: Change) void {
        const r: *Run = @ptrCast(@alignCast(ctx));
        const a = r.arena.allocator();
        (switch (change) {
            .exists => |n| r.changes.print(a, "exists {d};", .{n}),
            .expunged => |n| r.changes.print(a, "expunged {d};", .{n}),
            .message => |m| r.changes.print(a, "message {d} {d};", .{ m.seq, m.uid }),
            .alert => |s| r.changes.print(a, "alert {s};", .{s}),
        }) catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE a test
    }
};

const zeros: Entropy = .{ .ctx = null, .fillFn = struct {
    fn f(_: ?*anyopaque, out: []u8) void {
        @memset(out, 0);
    }
}.f };

const tim: sasl.Credentials = .{ .user = "tim", .secret = .{ .password = "tanstaaftanstaaf" } };

test "logging in to IMAP" {
    var run: Run = .{};
    defer run.deinit();
    const a = run.arena.allocator();
    const plain = "* OK [CAPABILITY IMAP4rev1 AUTH=PLAIN] hi\r\n";
    const ir = "* OK [CAPABILITY IMAP4rev1 SASL-IR AUTH=PLAIN] hi\r\n";
    const scram = "* OK [CAPABILITY IMAP4rev1 SASL-IR AUTH=PLAIN AUTH=SCRAM-SHA-256] hi\r\n";
    for ([_]struct { []const u8, []const u8, anyerror!void, []const u8 }{
        .{ ir, "A1 OK [CAPABILITY IMAP4rev1 IDLE] in\r\n", {}, "A1 AUTHENTICATE PLAIN AHRpbQB0YW5zdGFhZnRhbnN0YWFm\r\n" },
        .{ plain, "+ \r\n* CAPABILITY IMAP4rev1\r\nA1 OK in\r\n", {}, "A1 AUTHENTICATE PLAIN\r\nAHRpbQB0YW5zdGFhZnRhbnN0YWFm\r\n" },
        .{ plain, "+\r\nA1 OK in\r\n* CAPABILITY IMAP4rev1\r\nA2 OK\r\n", {}, "Fm\r\nA2 CAPABILITY\r\n" },
        .{ ir, "A1 NO [AUTHENTICATIONFAILED] no\r\n", error.Refused, "Fm\r\n" },
        .{ ir, "+ \r\nA1 BAD x\r\n", error.BadChallenge, "Fm\r\n*\r\n" },
        .{ ir, "* BYE go\r\n", error.Closed, "Fm\r\n" },
        .{ ir, "A2 OK in\r\n", error.BadResponse, "Fm\r\n" },
        // A yes without the server's signature.
        .{ scram, "A1 OK in\r\n", error.ServerNotVerified, "A1 AUTHENTICATE SCRAM-SHA-256 biwsbj10aW0scj1BQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUE=\r\n" },
        .{ "* OK hi\r\n* CAPABILITY IMAP4rev1\r\nA1 OK\r\n", "A2 OK [CAPABILITY IMAP4rev1] in\r\n", {}, "A1 CAPABILITY\r\nA2 LOGIN \"tim\" \"tanstaaftanstaaf\"\r\n" },
        .{ "* OK [CAPABILITY IMAP4rev1 LOGINDISABLED] hi\r\n", "", error.NoMechanism, "" },
        .{ ir, "A1 OK [CAPABILITY IMAP4rev1 IMAP4rev2] in\r\n* ENABLED IMAP4rev2\r\nA2 OK\r\n", {}, "Fm\r\nA2 ENABLE IMAP4rev2\r\n" },
    }, 0..) |x, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var c = run.start(try std.mem.concat(a, u8, &.{ x[0], x[1] }), 1, true);
        try c.hello(a);
        const r = c.login(a, tim, zeros);
        if (x[2]) |_| try r else |e| try t.expectError(e, r);
        try t.expectEqual(if (x[2]) |_| true else |_| false, c.state == .authenticated);
        try t.expectEqual(i == 10, c.utf8);
        try t.expect(std.mem.endsWith(u8, run.sent.written(), x[3]));
    }
    // What the greeting offered does not hold after the login.
    var c = run.start(ir ++ "A1 OK [CAPABILITY IMAP4rev1] in\r\n", 1, true);
    try c.hello(a);
    try c.login(a, tim, zeros);
    try t.expect(!c.capabilities.sasl_ir);

    c = run.start(ir, 1, false);
    try c.hello(a);
    try t.expectError(error.NotSecure, c.login(a, tim, zeros));
    try t.expectEqualStrings("", run.sent.written());
    for ([_][]const u8{ "* BYE no\r\n", "220 smtp\r\n", "A0 OK\r\n", "+ x\r\n", "* NO x\r\n", "* OK\n", "* OK hi\r\nA1 OK\r\n", "* 1 EXISTS\r\n" }, 0..) |bad, i| {
        c = run.start(bad, 1, true);
        try t.expectError(if (i == 0) error.Closed else error.BadResponse, c.hello(a));
        try t.expect(c.state == .broken);
    }
}

test "STARTTLS in IMAP" {
    var run: Run = .{};
    defer run.deinit();
    const a = run.arena.allocator();
    const hi = "* OK [CAPABILITY IMAP4rev1 STARTTLS LOGINDISABLED] hi\r\n";
    var c = run.start(hi ++ "A1 OK go\r\n", 1, false);
    try c.hello(a);
    try c.startTls(a);
    try t.expect(c.state == .broken);
    var inside: Script = .{ .peer = "* CAPABILITY IMAP4rev1 AUTH=PLAIN\r\nA1 OK\r\n", .sent_to = &run.sent.writer };
    var secure = inside.transport();
    secure.secure = true;
    c.secured(secure);
    try t.expect(!c.capabilities.starttls);
    try c.hello(a);
    try t.expect(c.capabilities.auth.contains(.PLAIN) and !c.capabilities.login_disabled);
    // What comes with the go-ahead is not taken into the encrypted part.
    c = run.start(hi ++ "A1 OK go\r\n* CAPABILITY AUTH=PLAIN\r\n", 1000, false);
    try c.hello(a);
    run.script.by_line = false;
    try t.expectError(error.BadResponse, c.startTls(a));
    // Let in before TLS: whoever wrote that may not be the server.
    c = run.start("* PREAUTH [CAPABILITY IMAP4rev1 STARTTLS] hi\r\n", 1000, false);
    try c.hello(a);
    try t.expectError(error.BadResponse, c.startTls(a));
    try t.expect(c.state == .broken);
    c = run.start("* OK [CAPABILITY IMAP4rev1] hi\r\n", 1000, false);
    try c.hello(a);
    try t.expectError(error.Unsupported, c.startTls(a));
}

test "mailboxes" {
    var run: Run = .{};
    defer run.deinit();
    const a = run.arena.allocator();
    for ([_]usize{ 1, 7, 1000 }) |piece| {
        var c = run.start("* PREAUTH [CAPABILITY IMAP4rev1] hi\r\n" ++
            "* LIST (\\HasNoChildren \\Sent) \"/\" Entw&APw-rfe\r\n* LIST (\\Noselect) NIL {8}\r\na\r\nb {3}\r\n* list () \"\\\\\" \"q\\\"\"\r\nA1 OK\r\n" ++
            "* 172 EXISTS\r\n* OK [UNSEEN 12] x\r\n* OK [UIDVALIDITY 3857529045] UIDs valid\r\n* OK [UIDNEXT 4392] x\r\n* FLAGS (\\Seen)\r\n* OK [PERMANENTFLAGS (\\Deleted \\Seen \\*)] Limited\r\nA2 OK [READ-WRITE] done\r\n" ++
            "* STATUS other (MESSAGES 9)\r\n* STATUS inbox (MESSAGES 231 UIDNEXT 44292 X (1 2) UNSEEN 7 UIDVALIDITY 1)\r\nA3 OK\r\n" ++
            "A4 NO [ALREADYEXISTS] \x1b[2Jthere\r\nA5 NO x\r\n", piece, true);
        try c.hello(a);
        const list = try c.list(a, .{ .wire = "*" });
        try t.expectEqual(3, list.len);
        try t.expectEqualStrings("Entw\u{fc}rfe", list[0].text);
        try t.expectEqualStrings("Entw&APw-rfe", list[0].name.wire);
        try t.expect(list[0].has("\\sent") and list[0].delimiter == '/' and list[0].isSelectable());
        // Neither shown nor sent back as a line of its own.
        try t.expectEqualStrings("a\u{FFFD}\u{FFFD}b {3}", list[1].text);
        try t.expect(list[1].delimiter == null and !list[1].isSelectable());
        try t.expectEqualStrings("q\"", list[2].name.wire);
        try t.expect(list[2].delimiter == '\\');

        const s = try c.select(a, .inbox, false);
        try t.expect(s.exists == 172 and s.uid_validity == 3857529045 and s.uid_next == 4392 and !s.read_only and s.permanent_flags.?.deleted);
        const st = try c.status(a, .inbox);
        try t.expectEqual(MailboxStatus{ .messages = 231, .unseen = 7, .uid_next = 44292, .uid_validity = 1 }, st);
        try t.expectError(error.Refused, c.create(a, try c.mailbox(a, "a\"\u{e9}")));
        try t.expect(c.refusal.code.?.is("ALREADYEXISTS"));
        try t.expectEqualStrings("\u{FFFD}[2Jthere", c.refusal.text);
        try t.expectEqualStrings("A1 LIST \"\" \"*\"\r\nA2 SELECT \"INBOX\"\r\nA3 STATUS \"INBOX\" (MESSAGES UNSEEN UIDNEXT UIDVALIDITY)\r\nA4 CREATE \"a\\\"&AOk-\"\r\n", run.sent.written());
        // A mailbox that cannot be opened leaves none open.
        try t.expectError(error.Refused, c.select(a, .inbox, true));
        try t.expect(c.state == .authenticated and c.exists == 0);
        for ([_][]const u8{ "", "a\r\nb", "\xff", "a\x00" }) |bad| try t.expectError(error.BadArgument, c.mailbox(a, bad));
    }
    // A name with a line end in it goes as a literal, and only when the server is ready.
    var c = run.start("* PREAUTH [CAPABILITY IMAP4rev1] hi\r\n+ go\r\nA1 OK\r\nA2 NO x\r\n", 1000, true);
    try c.hello(a);
    try c.subscribe(a, .{ .wire = "a\r\nb" });
    try t.expectError(error.Refused, c.subscribe(a, .{ .wire = "a\r\nA3 DELETE INBOX" }));
    try t.expectEqualStrings("A1 SUBSCRIBE {4}\r\na\r\nb\r\nA2 SUBSCRIBE {18}\r\n", run.sent.written());
    try t.expect(c.state == .authenticated);
    try t.expectError(error.BadArgument, c.subscribe(a, .{ .wire = "a\x00" }));
}

test "messages" {
    var run: Run = .{};
    defer run.deinit();
    const a = run.arena.allocator();
    for ([_]usize{ 1, 7, 1000 }) |piece| {
        var c = try run.open("IMAP4rev1 UIDPLUS MOVE", "* 1 FETCH (UID 7 FLAGS (\\Seen) BODY[] {13}\r\nA2 OK\r\n* 1 \r\n)\r\n" ++
            "* 2 FETCH (UID 9 BODY[] \"\")\r\n* 3 FETCH (FLAGS ())\r\n* 3 FETCH (UID 99 FLAGS ())\r\n* 2 EXPUNGE\r\n* 1 FETCH (UID 7 FLAGS (\\Deleted))\r\n* 5 EXISTS\r\n* OK [ALERT] sh\x07ut\r\nA2 OK\r\n", piece);
        const got = try c.fetch(a, &.{ .one(9), .{ .first = 5, .last = 8 } }, .{ .flags = true, .sections = &.{.{}} });
        try t.expectEqual(2, got.len);
        try t.expectEqual(7, got[0].uid);
        try t.expectEqualStrings("A2 OK\r\n* 1 ", got[0].sections[0].?[0..11]);
        try t.expect(got[0].flags.?.deleted and !got[0].flags.?.seen);
        try t.expectEqualStrings("", got[1].sections[0].?);
        try t.expectEqualStrings("message 3 0;message 3 99;expunged 2;exists 5;alert sh\u{FFFD}ut;", run.changes.items);
        try t.expect(c.exists == 5);
        try t.expectEqualStrings("A2 UID FETCH 5:9 (UID FLAGS BODY.PEEK[])\r\n", run.sent.written());
    }
    // One answer that makes no sense, and the connection is still good.
    for ([_][]const u8{ "* 1 FETCH (UID 7 ENVELOPE (x))\r\n", "* 1 FETCH UID\r\n", "* 1 FETCH (UID 7) x\r\n", "* 0 FETCH (UID 7)\r\n", "* 4 EXPUNGE\r\n", "* 0 EXPUNGE\r\n", "* 1 FETCH (UID 7 X {2}\r\n))\r\n", "* 1 FETCH (UID 7 BODY[] {2}\r\n{9}\r\n" }) |bad| {
        var c = try run.open("IMAP4rev1", try std.mem.concat(a, u8, &.{ bad, "A2 OK\r\nA3 OK\r\n" }), 1000);
        try t.expectError(error.BadResponse, c.fetch(a, &.{.all}, .{ .flags = true }));
        try c.noop(a);
    }
    for ([_][]const u8{ "A3 OK\r\n", "+ go\r\n", "x\r\n", "*\r\n", "* \r\n", "\r\n", "* 1 FETCH (UID 7)\nA2 OK\r\n", "A2 BYE x\r\n", "* 99999999999 EXISTS\r\n" }) |bad| {
        var c = try run.open("IMAP4rev1", bad, 1000);
        try t.expectError(error.BadResponse, c.noop(a));
        try t.expectError(error.Closed, c.noop(a));
    }
    var c = try run.open("IMAP4rev1", "* BYE idle too long\r\n", 1000);
    try t.expectError(error.Closed, c.noop(a));
    try t.expectEqualStrings("idle too long", c.refusal.text);

    c = try run.open("IMAP4rev1 UIDPLUS MOVE", "A2 OK\r\n* OK [COPYUID 38505 304,319:320 3956:3958] x\r\n* 1 EXPUNGE\r\nA3 OK\r\nA4 OK [COPYUID 38505 304,319:320 9,3:4] x\r\nA5 OK\r\nA6 OK [COPYUID 1 1:2 3] x\r\n", 1000);
    try c.store(a, &.{.from(3)}, .add, .{ .deleted = true, .others = &.{"$Junk"} });
    const moved = (try c.move(a, &.{ .one(304), .{ .first = 319, .last = 320 } }, .{ .wire = "x" })).?;
    try t.expect(moved.uid_validity == 38505 and moved.to[0].first == 3956 and c.exists == 2);
    // The order says which became which.
    const copied = (try c.copy(a, &.{.one(304)}, .{ .wire = "x" })).?;
    try t.expectEqualSlices(Range, &.{ .one(9), .{ .first = 3, .last = 4 } }, copied.to);
    try c.expunge(a, &.{.one(4)});
    try t.expectError(error.BadResponse, c.copy(a, &.{.one(1)}, .{ .wire = "x" }));
    try t.expectEqualStrings("A2 UID STORE 3:4294967295 +FLAGS.SILENT (\\Deleted $Junk)\r\nA3 UID MOVE 304,319:320 \"x\"\r\nA4 UID COPY 304 \"x\"\r\nA5 UID EXPUNGE 4\r\nA6 UID COPY 1 \"x\"\r\n", run.sent.written());
    for ([_][]const Range{ &.{}, &.{.one(0)}, &.{.{ .first = 2, .last = 1 }} }) |bad| try t.expectError(error.BadArgument, c.fetch(a, bad, .{}));
    c.capabilities = .{};
    try t.expectError(error.Unsupported, c.expunge(a, &.{.one(4)}));
    try t.expectError(error.Unsupported, c.move(a, &.{.one(4)}, .inbox));
}

test "searching" {
    var run: Run = .{};
    defer run.deinit();
    const a = run.arena.allocator();
    var c = try run.open("IMAP4rev1", "* SEARCH 2 3 4 9 7 (MODSEQ 5) \r\n* SEARCH\r\nA2 OK\r\n+ go\r\n* ESEARCH (TAG \"A1\") UID ALL 1:5\r\n* ESEARCH (TAG \"A3\") UID COUNT 3 ALL 4,1:2\r\nA3 OK\r\n* ESEARCH (TAG \"A4\") ALL 1\r\nA4 OK\r\n* SEARCH 0\r\nA5 OK\r\n", 1000);
    // A bar behind each write shows where the client waits.
    c.in.transport.sendFn = struct {
        fn f(ctx: *anyopaque, bytes: []const u8) error{TransportFailed}!void {
            const script: *Script = @ptrCast(@alignCast(ctx));
            script.sent_to.?.print("{s}|", .{bytes}) catch return error.TransportFailed;
        }
    }.f;
    const day: date.Date = .{ .unix = 0 };
    try t.expectEqualSlices(Range, &.{ .{ .first = 2, .last = 4 }, .one(7), .one(9) }, try c.search(a, &.{
        .unseen,
        .{ .from = "a\"b" },
        .{ .since = day },
        .{ .not = &.{ .header = .{ .name = "List-Id", .value = "" } } },
        .{ .either = .{ &.{ .larger = 5 }, &.{ .group = &.{ .seen, .{ .uid = &.{.one(3)} } } } } },
        .{ .keyword = "$Junk" },
    }));
    try t.expectEqualSlices(Range, &.{ .{ .first = 1, .last = 2 }, .one(4) }, try c.search(a, &.{.{ .group = &.{ .{ .subject = "\u{e9}" }, .all } }}));
    try t.expectError(error.BadResponse, c.search(a, &.{.all}));
    try t.expectError(error.BadResponse, c.search(a, &.{.all}));
    try t.expectEqualStrings("A2 UID SEARCH UNSEEN FROM \"a\\\"b\" SINCE 1-Jan-1970 NOT HEADER \"List-Id\" \"\" OR LARGER 5 (SEEN UID 3) KEYWORD $Junk\r\n|" ++
        "A3 UID SEARCH CHARSET UTF-8 (SUBJECT {2}\r\n|\u{e9} ALL)\r\n|A4 UID SEARCH ALL\r\n|A5 UID SEARCH ALL\r\n|", run.sent.written());
    for ([_]Key{ .{ .keyword = "a b" }, .{ .from = "a\r\nb" }, .{ .from = "\xff" }, .{ .header = .{ .name = "a\"", .value = "" } }, .{ .group = &.{} }, .{ .uid = &.{} } }) |bad| try t.expectError(error.BadArgument, c.search(a, &.{bad}));
}

test "appending and idling" {
    var run: Run = .{};
    defer run.deinit();
    const a = run.arena.allocator();
    var c = try run.open("IMAP4rev1 IDLE", "* 4 EXISTS\r\n+ go\r\nA2 OK [APPENDUID 38505 3955] x\r\nA3 NO [TRYCREATE] x\r\n+ idling\r\n* 5 EXISTS\r\n* OK still here\r\n* 1 EXPUNGE\r\nA4 OK\r\nA5 NO x\r\n", 1000);
    try t.expectEqual(Appended{ .uid_validity = 38505, .uid = 3955 }, (try c.append(a, .inbox, "a\nb\r\n.\r\n", .{ .seen = true }, .{ .unix = 0 })).?);
    try t.expectError(error.Refused, c.append(a, .{ .wire = "x" }, "A9 DELETE INBOX\r\n", .{}, null));
    try c.idle(a);
    for (0..3) |_| try c.idleNext(a);
    try c.idleDone(a);
    try t.expectEqualStrings("exists 4;exists 5;expunged 1;", run.changes.items);
    try t.expectError(error.Refused, c.idle(a));
    try t.expectEqualStrings("A2 APPEND \"INBOX\" (\\Seen) \" 1-Jan-1970 00:00:00 +0000\" {9}\r\na\r\nb\r\n.\r\n\r\nA3 APPEND \"x\" () {17}\r\nA4 IDLE\r\nDONE\r\nA5 IDLE\r\n", run.sent.written());
    for ([_][]const u8{ "", "a\rb", "a\x00" }) |bad| try t.expectError(error.BadArgument, c.append(a, .inbox, bad, .{}, null));

    // Literals without waiting, up to where the server allows it.
    c = try run.open("IMAP4rev1 LITERAL-", "A2 OK\r\n+ go\r\nA3 OK\r\n", 1000);
    const big = @as([4097]u8, @splat('x'));
    try t.expectEqual(null, try c.append(a, .inbox, big[0..4096], .{}, null));
    try t.expect(std.mem.indexOf(u8, run.sent.written(), "{4096+}\r\n") != null);
    _ = try c.append(a, .inbox, &big, .{}, null);
    try t.expect(std.mem.indexOf(u8, run.sent.written(), "{4097}\r\n") != null);
}

test "limits of IMAP" {
    var run: Run = .{};
    defer run.deinit();
    const a = run.arena.allocator();
    const Case = struct { []const u8, Limits, anyerror!void };
    for ([_]Case{
        .{ "* 1 FETCH (UID 1 BODY[] {10}\r\n0123456789)\r\nA2 OK\r\n", .{ .response = 43 }, {} },
        .{ "* 1 FETCH (UID 1 BODY[] {10}\r\n0123456789)\r\nA2 OK\r\n", .{ .response = 42 }, error.TooLarge },
        .{ "* 1 FETCH (UID 1 BODY[] {99999999999999999999999}\r\n", .{}, error.TooLarge },
        .{ "* 1 FETCH (UID 1)\r\n* 1 FETCH (UID 2)\r\nA2 OK\r\n", .{ .items = 2 }, {} },
        .{ "* 1 FETCH (UID 1)\r\n* 1 FETCH (UID 2)\r\nA2 OK\r\n", .{ .items = 1 }, error.TooLarge },
        .{ "* 1 FETCH (UID 1)\r\n* 1 FETCH (UID 2)\r\nA2 OK\r\n", .{ .command = 45 }, {} },
        .{ "* 1 FETCH (UID 1)\r\n* 1 FETCH (UID 2)\r\nA2 OK\r\n", .{ .command = 44 }, error.TooLarge },
    }, 0..) |x, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var c = try run.open("IMAP4rev1", x[0], 1000);
        c.limits = x[1];
        const r = c.fetch(a, &.{.all}, .{ .sections = &.{.{}} });
        if (x[2]) |_| _ = try r else |e| try t.expectError(e, r);
        try t.expectEqual(if (x[2]) |_| false else |_| true, c.state == .broken);
    }
}

test "a yes before everything was sent" {
    var run: Run = .{};
    defer run.deinit();
    const a = run.arena.allocator();
    const message = "Subject: x\r\n\r\nx\r\n";
    // One literal, and two: a name that has to be one, and the message.
    for ([_]Name{ .inbox, .{ .wire = "a\r\nb" } }, 1..) |name, literals| for (0..literals) |stop| {
        const go = repeat: {
            var s: []const u8 = "";
            for (0..stop) |_| s = try std.mem.concat(a, u8, &.{ s, "+ go\r\n" });
            break :repeat s;
        };
        var c = try run.open("IMAP4rev1", try std.mem.concat(a, u8, &.{ go, "A2 OK [APPENDUID 5 77] done\r\nA3 OK\r\n" }), 1000);
        try t.expectError(error.BadResponse, c.append(a, name, message, .{}, null));
        try t.expect(c.state == .broken);
        try t.expect(std.mem.indexOf(u8, run.sent.written(), message) == null);
        c = try run.open("IMAP4rev1", try std.mem.concat(a, u8, &.{ go, "A2 NO [OVERQUOTA] full\r\nA3 OK\r\n" }), 1000);
        try t.expectError(error.Refused, c.append(a, name, message, .{}, null));
        try t.expect(std.mem.indexOf(u8, run.sent.written(), message) == null);
        try c.noop(a);
    };
    var c = try run.open("IMAP4rev1", "+ go\r\n+ go\r\nA2 OK [APPENDUID 5 77] done\r\n", 1000);
    try t.expectEqual(77, (try c.append(a, .{ .wire = "a\r\nb" }, message, .{}, null)).?.uid);
}

test "limits of searches, copies and text" {
    var run: Run = .{};
    defer run.deinit();
    const a = run.arena.allocator();
    for ([_][2][]const u8{
        .{ "* SEARCH 1 3 5\r\nA2 OK\r\n", "* SEARCH 1 3 1 3\r\nA2 OK\r\n" },
        .{ "* SEARCH 1 3\r\n* SEARCH 5\r\nA2 OK\r\n", "* SEARCH 1 3\r\n* SEARCH 5 7\r\nA2 OK\r\n" },
        .{ "* ESEARCH UID ALL 1,3,5\r\nA2 OK\r\n", "* ESEARCH UID ALL 1,3,5,7\r\nA2 OK\r\n" },
        .{ "* ESEARCH UID ALL 1,3 ALL 5\r\nA2 OK\r\n", "* ESEARCH UID ALL 1,3 ALL 5,7\r\nA2 OK\r\n" },
    }) |x| for (x, 0..) |peer, i| {
        var c = try run.open("IMAP4rev1", peer, 1000);
        c.limits.items = 3;
        const r = c.search(a, &.{.all});
        if (i == 0) try t.expectEqual(3, (try r).len) else try t.expectError(error.TooLarge, r);
    };
    for ([_][]const u8{ "1,3,5 7:9", "1,3,5,7 1:4", "1:4 1,3,5,7" }, 0..) |lists, i| {
        var c = try run.open("IMAP4rev1", try std.mem.concat(a, u8, &.{ "A2 OK [COPYUID 5 ", lists, "] x\r\n" }), 1000);
        c.limits.items = 3;
        const r = c.copy(a, &.{.all}, .inbox);
        if (i == 0) try t.expectEqual(3, (try r).?.from.len) else try t.expectError(error.TooLarge, r);
    }
    // Literals do not count; all that is around them does, over all the answers to a command.
    const peer = "* 1 FETCH (UID 1 BODY[] {50}\r\n" ++ @as([50]u8, @splat('x')) ++ ")\r\n* 1 FETCH (UID 1)\r\nA2 OK\r\n";
    for ([_]usize{ peer.len - 50, peer.len - 51 }, 0..) |max, i| {
        var c = try run.open("IMAP4rev1", peer, 1000);
        c.limits.text = max;
        const r = c.fetch(a, &.{.all}, .{ .sections = &.{.{}} });
        if (i == 0) try t.expectEqual(50, (try r)[0].sections[0].?.len) else try t.expectError(error.TooLarge, r);
    }
    // Each command begins anew.
    var c = try run.open("IMAP4rev1", "* OK x\r\nA2 OK\r\n* OK x\r\nA3 OK\r\n", 1000);
    c.limits.text = "* OK x\r\nA2 OK\r\n".len;
    try c.noop(a);
    try c.noop(a);
}

test "memory for an answer" {
    // What costs the most for its length. README.md names the bound.
    const Shape = struct { []const u8, []const u8, []const u8 };
    const shapes = [_]Shape{
        .{ "* 1 FETCH (UID 1 FLAGS (", "a ", "))\r\n" },
        .{ "* 1 FETCH (UID 1 BODYSTRUCTURE (\"a\" \"b\" (", "\"\"\"\"", ") NIL NIL NIL 1))\r\n" },
        .{ "* 1 FETCH (UID 1 BODYSTRUCTURE (", "(\"\"\"\"()\"\"\"\"\"\"1)", "))\r\n" },
        .{ "* 1 FETCH (UID 1 BODYSTRUCTURE (", "(\"message\"\"rfc822\"()\"\"\"\"\"\"1(\"\"\"\"()()()()()()\"\"\"\")(\"\"\"\"()\"\"\"\"\"\"1)1)", "))\r\n" },
        .{ "* 1 FETCH (UID 1 ENVELOPE (NIL NIL (", "(\"\"\"\"\"\"\"\")", ") NIL NIL NIL NIL NIL NIL NIL))\r\n" },
        .{ "", "* 1 FETCH (UID #)\r\n", "" },
        .{ "", "* 1 FETCH (UID # FLAGS (a))\r\n", "" },
        .{ "", "* 1 FETCH (UID # BODYSTRUCTURE (\"\"\"\"()\"\"\"\"\"\"1))\r\n", "" },
    };
    for (shapes, 0..) |shape, i| {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        var peer: std.Io.Writer.Allocating = .init(t.allocator);
        defer peer.deinit();
        try peer.writer.writeAll(shape[0]);
        var n: usize = 0;
        while (peer.written().len < 1 << 18) : (n += 1) {
            const at = std.mem.indexOfScalar(u8, shape[1], '#') orelse {
                try peer.writer.writeAll(shape[1]);
                continue;
            };
            try peer.writer.print("{s}{d}{s}", .{ shape[1][0..at], n + 1, shape[1][at + 1 ..] });
        }
        try peer.writer.writeAll(shape[2]);
        try peer.writer.writeAll("A1 OK\r\n");
        var script: Script = .{ .peer = peer.written() };
        var c: Client = .init(script.transport());
        c.state = .selected;
        const got = c.fetch(arena.allocator(), &.{.all}, .{ .flags = true, .envelope = true, .structure = true }) catch |e| {
            std.debug.print("shape {d}: {s}\n", .{ i, @errorName(e) });
            return e;
        };
        try t.expect(got.len >= 1);
        try t.expect(arena.queryCapacity() / peer.written().len < 64);
    }
    for ([_]usize{ 1 << 20, 10 << 20 }) |n| {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        const body = try t.allocator.alloc(u8, n);
        defer t.allocator.free(body);
        @memset(body, 'x');
        const peer = try std.fmt.allocPrint(t.allocator, "* 1 FETCH (UID 1 BODY[] {{{d}}}\r\n{s})\r\nA1 OK\r\n", .{ n, body });
        defer t.allocator.free(peer);
        var script: Script = .{ .peer = peer };
        var c: Client = .init(script.transport());
        c.state = .selected;
        const got = try c.fetch(arena.allocator(), &.{.all}, .{ .sections = &.{.{}} });
        try t.expectEqual(n, got[0].sections[0].?.len);
        try t.expect(arena.queryCapacity() < 2 * n);
    }
}
