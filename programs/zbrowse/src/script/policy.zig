//! What a page's script may do. docs/SCRIPTS.md has the same rules as a table.

const std = @import("std");
const url_mod = @import("../url.zig");
const Url = url_mod.Url;

pub const Rules = struct {
    /// Scripts from a CDN or any other origin than the page's own.
    code_from_other_origins: bool,
    /// `fetch` from one port of this computer to another.
    fetch_other_local_ports: bool,
    /// `fetch` and the like from the page's own origin. Not for a page that was opened as a single
    /// file: what lies beside it is not all the page's.
    read_own_origin: bool = true,

    pub fn of(source: Source) Rules {
        var r = rules;
        r.read_own_origin = source != .file;
        return r;
    }
};

/// Both can be opened once a page runs in a process of its own.
pub const rules: Rules = .{ .code_from_other_origins = false, .fetch_other_local_ports = false };

pub const limits = struct {
    /// Bytes of the engine and of all text scripts wrote into the page.
    pub const memory = 256 << 20;
    /// On top of it once a page's scripts are ended: laying it out still takes a little.
    pub const memory_after = 64 << 20;
    /// Processor time for one task: a script, a callback, an event.
    pub const task_ms = 5_000;
    /// The same in the engine's units of work, for hosts without a clock.
    pub const task_work = 2_000_000_000;
    /// Processor time for all scripts of a page in a command.
    pub const command_ms = 10_000;
    /// How many times as long both may last by the clock on the wall: other programs may want the
    /// processor too, and a script that waits does not use it.
    pub const wall = 6;
    /// How far a command moves the page's clock ahead while it waits for nothing but timers.
    pub const command_ahead_ms = 5_000;
    pub const calls = 10_000;
    pub const native_stack = 4 << 20;
    pub const timers = 10_000;
    /// Of `URL.createObjectURL`. Each keeps its bytes until it is revoked.
    pub const object_urls = 5_000;
    /// Rejected promises that are remembered for `rejectionhandled`.
    pub const told_rejections = 1_000;
    /// Entries a page may add to its history, and bytes of all addresses it shows in its life.
    pub const history = 1_000;
    pub const address_bytes = 8 << 20;
    pub const requests_at_once = 32;
    pub const requests_waiting = 1_000;
    pub const modules = 4_000;
    pub const answer_bytes = 24 << 20;
    pub const sent_bytes = 8 << 20;
    pub const console_lines = 1_000;
    /// Bytes of HTML a page may add to itself with `document.write`.
    pub const written = 4 << 20;
    pub const console_bytes = 4_000;
    /// Events dispatched from inside events.
    pub const nested_events = 200;
};

/// Where the page's bytes came from, as the host saw it, whatever the address says.
pub const Source = enum {
    /// A folder the user named, read by the host itself.
    folder,
    /// A single file the user named.
    file,
    /// A server on this computer.
    this_computer,
    elsewhere,
};

/// Whether scripts run on the page at `u`. The user's switch comes on top of this.
pub fn mayRun(u: *const Url, source: Source) bool {
    const host = u.host orelse return false;
    if (!u.isHttp()) return false;
    return switch (source) {
        // Such names never leave the computer.
        .folder, .file => std.mem.endsWith(u8, host, ".localhost"),
        .this_computer => isThisComputer(host),
        .elsewhere => false,
    };
}

pub fn mayLoadCode(r: Rules, page: *const Url, u: *const Url) bool {
    if (!u.isHttp() or u.host == null) return false;
    if (u.sameOrigin(page)) return true;
    return r.code_from_other_origins and !isPrivate(u.host.?);
}

pub const Reach = enum { refused, same_origin, cross_origin };

/// What `fetch` and `XMLHttpRequest` may ask for. The network code checks the address a name
/// leads to once more.
pub fn mayFetch(r: Rules, page: *const Url, u: *const Url) Reach {
    if (!u.isHttp() or u.host == null) return .refused;
    if (u.sameOrigin(page)) return if (r.read_own_origin) .same_origin else .refused;
    const host = u.host.?;
    if (!isPrivate(host)) return .cross_origin;
    if (r.fetch_other_local_ports and isThisComputer(host) and isThisComputer(page.host orelse "")) return .cross_origin;
    return .refused;
}

/// Whether a page may show `u` as its own address, with `history.pushState`.
pub fn mayShow(page: *const Url, u: *const Url) bool {
    // zig-lens-ignore: EQL-FOR-SECRETS both addresses are the page's own
    return u.sameOrigin(page) and std.mem.eql(u8, page.username, u.username) and std.mem.eql(u8, page.password, u.password);
}

/// `localhost`, 127.0.0.0/8 or [::1], as the URL parser writes them.
pub fn isThisComputer(host: []const u8) bool {
    if (std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "[::1]")) return true;
    const ip = ipv4(host) orelse return false;
    return ip >> 24 == 127;
}

/// Names and addresses that are not on the public web, as far as can be told from the host alone.
pub fn isPrivate(host_in: []const u8) bool {
    const host = if (std.mem.endsWith(u8, host_in, ".")) host_in[0 .. host_in.len - 1] else host_in;
    if (host.len == 0) return true;
    // Of the IPv6 addresses only 2000::/3 is given out, and parts of it lead back to IPv4.
    if (host[0] == '[') {
        const first = std.fmt.parseInt(u16, host[1 .. std.mem.indexOfScalar(u8, host, ':') orelse return true], 16) catch return true;
        return first & 0xe000 != 0x2000 or first == 0x2002 or std.mem.startsWith(u8, host, "[2001:0:") or std.mem.startsWith(u8, host, "[2001::");
    }
    if (ipv4(host)) |ip| {
        const a = ip >> 24;
        const b = ip >> 16 & 255;
        return a == 0 or a == 10 or a == 127 or a >= 224 or (a == 100 and b & 0xc0 == 64) or (a == 169 and b == 254) or
            (a == 172 and b & 0xf0 == 16) or (a == 192 and (b == 168 or ip >> 8 == 0xc00000 or ip >> 8 == 0xc00002)) or
            (a == 198 and (b & 0xfe == 18 or ip >> 8 == 0xc63364)) or ip >> 8 == 0xcb0071;
    }
    if (std.mem.indexOfScalar(u8, host, '.') == null) return true;
    inline for (.{ ".localhost", ".local", ".internal", ".home.arpa", ".lan" }) |end| if (std.ascii.endsWithIgnoreCase(host, end)) return true;
    return false;
}

/// The URL parser has already turned every spelling of an IPv4 address into this one.
fn ipv4(host: []const u8) ?u32 {
    var ip: u32 = 0;
    var parts: usize = 0;
    var it = std.mem.splitScalar(u8, host, '.');
    while (it.next()) |p| : (parts += 1) {
        if (parts == 4) return null;
        for (p) |c| if (!std.ascii.isDigit(c)) return null;
        ip = ip << 8 | (std.fmt.parseInt(u8, p, 10) catch return null);
    }
    return if (parts == 4) ip else null;
}

// ---- tests ------------------------------------------------------------------------------------------

const testing = std.testing;

const T = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),

    fn url(t: *T, s: []const u8) !Url {
        return url_mod.parse(t.arena.allocator(), s, null);
    }
};

test "scripts run on local folders and localhost, and nowhere else" {
    var t: T = .{};
    defer t.arena.deinit();
    const cases = .{
        .{ "http://folder.localhost/", Source.folder, true },
        .{ "http://localhost:5173/", Source.this_computer, true },
        .{ "https://localhost/", Source.this_computer, true },
        .{ "http://127.0.0.1/", Source.this_computer, true },
        .{ "http://2130706433/", Source.this_computer, true },
        .{ "http://127.200.3.4:80/", Source.this_computer, true },
        .{ "http://[::1]:3000/", Source.this_computer, true },
        // A public name that leads to this computer is somebody else's page.
        .{ "http://rebind.example.com/", Source.this_computer, false },
        .{ "http://localhost.example.com/", Source.this_computer, false },
        .{ "http://app.localhost/", Source.this_computer, false },
        .{ "http://192.168.1.10/", Source.this_computer, false },
        .{ "http://[::ffff:127.0.0.1]/", Source.this_computer, false },
        // The name alone does not make a page local.
        .{ "http://localhost/", Source.elsewhere, false },
        .{ "http://127.0.0.1/", Source.elsewhere, false },
        .{ "http://folder.localhost/", Source.elsewhere, false },
        .{ "https://example.com/", Source.elsewhere, false },
        .{ "http://folder.localhost/a.html", Source.file, true },
        .{ "https://example.com/", Source.file, false },
        .{ "https://example.com/", Source.folder, false },
        .{ "file:///etc/hosts", Source.folder, false },
        .{ "data:text/html,x", Source.folder, false },
    };
    inline for (cases) |c| {
        const u = try t.url(c[0]);
        testing.expectEqual(c[2], mayRun(&u, c[1])) catch |e| {
            std.debug.print("{s} from {t}\n", .{ c[0], c[1] });
            return e;
        };
    }
}

test "code from other origins: refused, and what opening it would allow" {
    var t: T = .{};
    defer t.arena.deinit();
    try testing.expect(!rules.code_from_other_origins);
    const page = try t.url("http://localhost:5173/app/");
    const open: Rules = .{ .code_from_other_origins = true, .fetch_other_local_ports = false };
    const cases = .{
        // address, by the rules, once opened
        .{ "http://localhost:5173/a.js", true, true },
        .{ "https://cdn.example.com/react.js", false, true },
        .{ "http://localhost:5174/a.js", false, false },
        .{ "https://localhost:5173/a.js", false, false },
        .{ "http://127.0.0.1:5173/a.js", false, false },
        .{ "http://192.168.0.1/a.js", false, false },
        .{ "file:///a.js", false, false },
        .{ "data:text/javascript,alert(1)", false, false },
        .{ "blob:http://localhost:5173/x", false, false },
    };
    inline for (cases) |c| {
        const u = try t.url(c[0]);
        try testing.expectEqual(c[1], mayLoadCode(rules, &page, &u));
        try testing.expectEqual(c[2], mayLoadCode(open, &page, &u));
    }
}

test "fetch: own origin and the public web; other local ports refused, and what opening them would allow" {
    var t: T = .{};
    defer t.arena.deinit();
    try testing.expect(!rules.fetch_other_local_ports);
    const page = try t.url("http://localhost:5173/");
    const open: Rules = .{ .code_from_other_origins = false, .fetch_other_local_ports = true };
    const cases = .{
        .{ "http://localhost:5173/api", Reach.same_origin, Reach.same_origin },
        .{ "https://api.example.com/", Reach.cross_origin, Reach.cross_origin },
        .{ "https://8.8.8.8/", Reach.cross_origin, Reach.cross_origin },
        .{ "https://[2606:4700::1111]/", Reach.cross_origin, Reach.cross_origin },
        .{ "http://localhost:8080/", Reach.refused, Reach.cross_origin },
        .{ "http://127.0.0.1:5173/", Reach.refused, Reach.cross_origin },
        .{ "http://[::1]:9/", Reach.refused, Reach.cross_origin },
    };
    inline for (cases) |c| {
        const u = try t.url(c[0]);
        try testing.expectEqual(c[1], mayFetch(rules, &page, &u));
        try testing.expectEqual(c[2], mayFetch(open, &page, &u));
    }
    // The local network and other schemes stay closed either way.
    for ([_][]const u8{
        "http://10.0.0.1/",       "http://192.168.1.1/",     "http://172.16.0.1/",         "http://169.254.169.254/latest", "http://100.64.0.1/",
        "http://0.0.0.0/",        "http://router/",             "http://nas.local/",             "http://a.internal/",
        "http://[fe80::1]/",      "http://[fd00::1]/",       "http://[::ffff:10.0.0.1]/",  "http://[2002:7f00:1::]/",       "http://[::]/",
        "http://app.localhost/",  "http://224.0.0.1/",       "ftp://example.com/",         "file:///etc/passwd",            "ws://example.com/",
        "http://printer.local./",
    }) |s| {
        const u = try t.url(s);
        try testing.expectEqual(Reach.refused, mayFetch(rules, &page, &u));
        try testing.expectEqual(Reach.refused, mayFetch(open, &page, &u));
    }
    // From a folder's page nothing else on this computer opens up.
    const folder = try t.url("http://folder.localhost/");
    const other = try t.url("http://localhost:8080/");
    try testing.expectEqual(Reach.refused, mayFetch(open, &folder, &other));
}

test "a page opened as a single file reads nothing of what lies beside it" {
    var t: T = .{};
    defer t.arena.deinit();
    const page = try t.url("http://folder.localhost/a.html");
    const beside = try t.url("http://folder.localhost/b.json");
    const web = try t.url("https://api.example.com/");
    for ([_]Source{ .folder, .file, .this_computer }) |s| {
        try testing.expectEqual(@as(Reach, if (s == .file) .refused else .same_origin), mayFetch(.of(s), &page, &beside));
        try testing.expectEqual(Reach.cross_origin, mayFetch(.of(s), &page, &web));
        // Scripts beside it are its code all the same.
        try testing.expect(mayLoadCode(.of(s), &page, &beside));
    }
}

test "a page can show only addresses of its own origin as its own" {
    var t: T = .{};
    defer t.arena.deinit();
    const page = try t.url("http://localhost:5173/a");
    for ([_][]const u8{ "http://localhost:5173/b?c#d", "http://localhost:5173/" }) |s| {
        const u = try t.url(s);
        try testing.expect(mayShow(&page, &u));
    }
    for ([_][]const u8{ "http://localhost:5174/", "https://localhost:5173/", "https://bank.example/", "http://me@localhost:5173/" }) |s| {
        const u = try t.url(s);
        try testing.expect(!mayShow(&page, &u));
    }
}
