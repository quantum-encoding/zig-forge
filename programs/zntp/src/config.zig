//! The configuration file: one setting per line, `#` starts a comment.

const std = @import("std");
const client = @import("client.zig");
const time = @import("time.zig");

pub const Server = struct {
    host: []const u8,
    port: u16 = 123,
    /// Authenticated (RFC 8915), or not used at all.
    nts: bool = false,
    /// Where NTS keys are established, over TCP.
    nts_port: u16 = 4460,
};

/// Public servers of five operators, none of which smears leap seconds against the others by
/// more than the selection tolerates outside a leap day.
pub const default_servers = [_]Server{
    .{ .host = "time.cloudflare.com" },
    .{ .host = "ntp.se" },
    .{ .host = "ptbtime1.ptb.de" },
    .{ .host = "ntp1.npl.co.uk" },
    .{ .host = "ntp.nict.jp" },
};

pub const Config = struct {
    servers: [client.max_sources]Server = undefined,
    server_count: usize = 0,
    min_poll: u5 = 6,
    max_poll: u5 = 10,
    min_agree: ?usize = null,
    /// Largest change after boot, seconds.
    sanity_bound: u32 = 1000,
    drift_file: ?[]const u8 = "/var/lib/zntp.drift",
    /// PEM file with the certificates NTS servers must chain to; null for the system's.
    trusted_certs: ?[]const u8 = null,
    /// User and group of the process that talks to the network.
    user_id: u32 = 65534,

    pub fn list(c: *const Config) []const Server {
        return if (c.server_count == 0) &default_servers else c.servers[0..c.server_count];
    }

    pub fn addServer(c: *Config, s: Server) error{TooManyServers}!void {
        if (c.server_count == c.servers.len) return error.TooManyServers;
        c.servers[c.server_count] = s;
        c.server_count += 1;
    }
};

pub const Problem = struct { line: usize = 0, text: []const u8 = "" };
pub const Error = error{BadConfig};

/// Strings in the result point into `text`. On error `problem` says where and why.
pub fn parse(text: []const u8, problem: *Problem) Error!Config {
    var c: Config = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        problem.* = .{ .line = number };
        const line = raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len];
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        const key = words.next() orelse continue;
        const value = words.next() orelse return fail(problem, "a value is missing");
        if (std.mem.eql(u8, key, "server")) {
            var s: Server = .{ .host = value };
            var nts_port_given = false;
            if (!validHost(value)) return fail(problem, "not a host name or address");
            while (words.next()) |option| {
                if (std.mem.eql(u8, option, "nts")) {
                    s.nts = true;
                } else if (std.mem.eql(u8, option, "port")) {
                    s.port = try number_(u16, words.next() orelse "", 1, 65535, problem);
                } else if (std.mem.eql(u8, option, "ntsport")) {
                    s.nts_port = try number_(u16, words.next() orelse "", 1, 65535, problem);
                    nts_port_given = true;
                } else return fail(problem, "unknown server option");
            }
            if (nts_port_given and !s.nts) return fail(problem, "ntsport without nts");
            c.addServer(s) catch return fail(problem, "too many servers");
            continue;
        }
        if (std.mem.eql(u8, key, "minpoll")) {
            c.min_poll = try number_(u5, value, client.poll_floor, client.poll_ceiling, problem);
        } else if (std.mem.eql(u8, key, "maxpoll")) {
            c.max_poll = try number_(u5, value, client.poll_floor, client.poll_ceiling, problem);
        } else if (std.mem.eql(u8, key, "minsources")) {
            c.min_agree = try number_(usize, value, 1, client.max_sources, problem);
        } else if (std.mem.eql(u8, key, "maxchange")) {
            c.sanity_bound = try number_(u32, value, 1, 86_400, problem);
        } else if (std.mem.eql(u8, key, "driftfile")) {
            if (std.mem.eql(u8, value, "none")) {
                c.drift_file = null;
            } else {
                if (value[0] != '/' or value.len > 200) return fail(problem, "not an absolute path");
                c.drift_file = value;
            }
        } else if (std.mem.eql(u8, key, "trustedcerts")) {
            if (value[0] != '/') return fail(problem, "not an absolute path");
            c.trusted_certs = value;
        } else if (std.mem.eql(u8, key, "userid")) {
            c.user_id = try number_(u32, value, 1, 65535, problem);
        } else return fail(problem, "unknown setting");
        if (words.next() != null) return fail(problem, "more than one value");
    }
    if (c.min_poll > c.max_poll) return fail(problem, "minpoll is larger than maxpoll");
    if (c.min_agree) |n| if (n > c.list().len) return fail(problem, "minsources is larger than the number of servers");
    return c;
}

/// `HOST`, `HOST:PORT` or `[IPv6]:PORT`, as given on the command line.
pub fn parseServer(text: []const u8) ?Server {
    var s: Server = .{ .host = text };
    var port: ?[]const u8 = null;
    if (text.len > 0 and text[0] == '[') {
        const end = std.mem.indexOfScalar(u8, text, ']') orelse return null;
        s.host = text[1..end];
        const rest = text[end + 1 ..];
        if (rest.len > 0) {
            if (rest[0] != ':') return null;
            port = rest[1..];
        }
    } else if (std.mem.count(u8, text, ":") == 1) {
        const at = std.mem.indexOfScalar(u8, text, ':').?;
        s.host = text[0..at];
        port = text[at + 1 ..];
    }
    if (port) |p| s.port = std.fmt.parseInt(u16, p, 10) catch return null;
    if (s.port == 0 or !validHost(s.host)) return null;
    return s;
}

/// Characters of host names and IP literals only: the name also goes into log lines.
pub fn validHost(host: []const u8) bool {
    if (host.len == 0 or host.len > 253 or host[0] == '-') return false;
    for (host) |ch| switch (ch) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '-', ':', '_' => {},
        else => return false,
    };
    return true;
}

fn number_(comptime T: type, text: []const u8, low: T, high: T, problem: *Problem) Error!T {
    const v = std.fmt.parseInt(T, text, 10) catch return fail(problem, "not a number in range");
    if (v < low or v > high) return fail(problem, "not a number in range");
    return v;
}

fn fail(problem: *Problem, why: []const u8) Error {
    problem.text = why;
    return error.BadConfig;
}
