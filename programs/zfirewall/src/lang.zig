//! The rule language: text in, checked `Table` out. No allocation; the grammar has no
//! recursion, so neither does the parser. README.md documents the language.

const std = @import("std");
const t = @import("types.zig");
const table = @import("table.zig");
const lim = @import("limit.zig");

const Table = table.Table;
const Span = table.Span;

pub const max_source = 256 * 1024;
pub const max_sets = 64;
pub const max_set_name = 31;
pub const max_label = 63;
pub const max_warnings = 16;
/// Comparisons `compile` spends on finding rules that can never be reached: milliseconds.
pub const max_lint_work = 1 << 22;

pub const Problem = enum {
    source_too_long,
    unexpected_byte,
    unterminated_string,
    expected_statement,
    expected_end,
    expected_direction,
    expected_verdict,
    expected_interface,
    expected_address,
    expected_port,
    expected_protocol,
    expected_icmp_type,
    expected_set_name,
    expected_open_brace,
    expected_close_brace,
    expected_equals,
    expected_number,
    expected_period,
    expected_string,
    expected_source,
    bad_address,
    bad_prefix_length,
    host_bits_set,
    bad_port_range,
    number_out_of_range,
    unknown_set,
    set_is_ports,
    set_is_addresses,
    duplicate_set,
    duplicate_clause,
    duplicate_default,
    empty_set,
    negated_any,
    port_without_protocol,
    type_without_icmp,
    type_is_tracked,
    family_conflict,
    limit_on_drop,
    bad_label,
    too_many_rules,
    too_many_addresses,
    too_many_ports,
    too_many_limits,
    too_many_sets,
    too_many_skips,
    too_much_label_text,

    pub fn text(p: Problem) []const u8 {
        return switch (p) {
            .source_too_long => "the rule file is longer than 256 KiB",
            .unexpected_byte => "this character has no meaning here",
            .unterminated_string => "the string has no closing quote on its line",
            .expected_statement => "expected accept, drop, default, set or skip",
            .expected_end => "expected the end of the statement (a new line or ;)",
            .expected_direction => "expected in or out",
            .expected_verdict => "expected accept or drop",
            .expected_interface => "expected an interface name of at most 15 characters",
            .expected_address => "expected an address, a prefix, a { list }, a $set or any",
            .expected_port => "expected a port, a range like 8000-8100, a { list } or a $set",
            .expected_protocol => "expected tcp, udp, icmp, icmpv6 or a number from 0 to 255",
            .expected_icmp_type => "expected an ICMP type name or a number from 0 to 255",
            .expected_set_name => "expected a set name: a letter, then letters, digits, - or _",
            .expected_open_brace => "expected {",
            .expected_close_brace => "expected , or }",
            .expected_equals => "expected =",
            .expected_number => "expected a number",
            .expected_period => "expected second, minute, hour or day",
            .expected_string => "expected a quoted string",
            .expected_source => "expected source",
            .bad_address => "this is not an IPv4 or IPv6 address",
            .bad_prefix_length => "the prefix length is too large or not a number",
            .host_bits_set => "bits after the prefix length are set, so this is not a network address",
            .bad_port_range => "the range ends before it begins",
            .number_out_of_range => "the number is out of range",
            .unknown_set => "no set of this name is defined above",
            .set_is_ports => "this set holds ports, not addresses",
            .set_is_addresses => "this set holds addresses, not ports",
            .duplicate_set => "a set of this name is already defined",
            .duplicate_clause => "this rule already says that",
            .duplicate_default => "this default is already set",
            .empty_set => "a list needs at least one entry",
            .negated_any => "! any matches nothing",
            .port_without_protocol => "a port needs tcp or udp in the same rule",
            .type_without_icmp => "a type needs icmp or icmpv6 in the same rule",
            .type_is_tracked => "connection tracking decides this ICMP type, so no rule ever sees it",
            .family_conflict => "this rule mixes IPv4 and IPv6 and can never match",
            .limit_on_drop => "a limit belongs on an accept rule: past it, the packet falls to the next rule",
            .bad_label => "a label is 1 to 63 printable ASCII characters",
            .too_many_rules => "more than 256 rules",
            .too_many_addresses => "more than 1024 addresses in all",
            .too_many_ports => "more than 512 ports and ranges in all",
            .too_many_limits => "more than 64 rate limits",
            .too_many_sets => "more than 64 sets",
            .too_many_skips => "more than 8 skipped interfaces",
            .too_much_label_text => "more than 4096 bytes of labels",
        };
    }
};

pub const Warning = struct {
    kind: enum {
        /// An earlier rule matches everything this one does.
        unreachable_rule,
        /// IPv6 is accepted somewhere, but neighbour solicitations are not let in.
        no_neighbour_discovery,
        /// The search for unreachable rules stopped at `max_lint_work`.
        not_all_compared,
    },
    /// Rule indexes; `by` is the earlier rule.
    rule: u16 = 0,
    by: u16 = 0,
};

/// What went wrong and where. Lines and columns count from 1; columns count bytes.
pub const Report = struct {
    problem: ?Problem = null,
    line: u32 = 0,
    column: u32 = 0,
    warnings: [max_warnings]Warning = undefined,
    n_warnings: u8 = 0,

    pub fn warningSlice(r: *const Report) []const Warning {
        return r.warnings[0..r.n_warnings];
    }

    fn warn(r: *Report, w: Warning) void {
        if (r.n_warnings == max_warnings) return;
        r.warnings[r.n_warnings] = w;
        r.n_warnings += 1;
    }
};

pub const Error = error{Invalid};

/// Compile `source` into `out`. On error `out` holds an unfinished table that must not be
/// used, and `report` says what is wrong; it is never null-problem after an error.
pub fn compile(source: []const u8, out: *Table, report: *Report) Error!void {
    report.* = .{};
    out.reset();
    var c: Compiler = .{ .src = source, .out = out, .report = report };
    if (source.len > max_source) return c.failAt(.source_too_long, 0);
    try c.advance();
    while (c.tok.kind != .eof) try c.statement();
    out.complete = true;
    lint(out, report);
}

const Token = struct {
    kind: Kind,
    at: usize,
    text: []const u8,

    const Kind = enum { eof, end, word, string, open, close, comma, equals, bang, slash };
};

const Set = struct { name: []const u8, span: Span, is_ports: bool };

const Compiler = struct {
    src: []const u8,
    out: *Table,
    report: *Report,
    pos: usize = 0,
    tok: Token = undefined,
    /// Inside { }, where a new line does not end the statement.
    in_list: bool = false,
    sets: [max_sets]Set = undefined,
    n_sets: usize = 0,
    seen_default: [2]bool = .{ false, false },

    // ---- errors ----

    fn failAt(c: *Compiler, p: Problem, at: usize) Error {
        var line: u32 = 1;
        var start: usize = 0;
        for (c.src[0..@min(at, c.src.len, max_source)], 0..) |b, i| if (b == '\n') {
            line += 1;
            start = i + 1;
        };
        c.report.problem = p;
        c.report.line = line;
        c.report.column = @intCast(@min(at - start, max_source) + 1);
        return error.Invalid;
    }

    fn fail(c: *Compiler, p: Problem) Error {
        return c.failAt(p, c.tok.at);
    }

    fn lineOf(c: *Compiler, at: usize) u32 {
        return @intCast(std.mem.count(u8, c.src[0..at], "\n") + 1);
    }

    // ---- tokens ----

    fn isWord(b: u8) bool {
        return switch (b) {
            'a'...'z', 'A'...'Z', '0'...'9', '.', ':', '-', '_', '$', '@', '+' => true,
            else => false,
        };
    }

    fn advance(c: *Compiler) Error!void {
        const s = c.src;
        while (c.pos < s.len) {
            const at = c.pos;
            const kind: Token.Kind = switch (s[at]) {
                ' ', '\t', '\r' => {
                    c.pos += 1;
                    continue;
                },
                '#' => {
                    while (c.pos < s.len and s[c.pos] != '\n') c.pos += 1;
                    continue;
                },
                '\n' => {
                    c.pos += 1;
                    if (c.in_list) continue;
                    c.tok = .{ .kind = .end, .at = at, .text = s[at..c.pos] };
                    return;
                },
                ';' => .end,
                '{' => .open,
                '}' => .close,
                ',' => .comma,
                '=' => .equals,
                '!' => .bang,
                '/' => .slash,
                '"' => {
                    var i = at + 1;
                    while (i < s.len and s[i] != '"' and s[i] != '\n') i += 1;
                    if (i == s.len or s[i] == '\n') return c.failAt(.unterminated_string, at);
                    c.pos = i + 1;
                    c.tok = .{ .kind = .string, .at = at, .text = s[at + 1 .. i] };
                    return;
                },
                else => |b| {
                    if (!isWord(b)) return c.failAt(.unexpected_byte, at);
                    while (c.pos < s.len and isWord(s[c.pos])) c.pos += 1;
                    c.tok = .{ .kind = .word, .at = at, .text = s[at..c.pos] };
                    return;
                },
            };
            c.pos += 1;
            c.tok = .{ .kind = kind, .at = at, .text = s[at..c.pos] };
            return;
        }
        c.tok = .{ .kind = .eof, .at = s.len, .text = "" };
    }

    fn isWordTok(c: *const Compiler, word: []const u8) bool {
        return c.tok.kind == .word and std.mem.eql(u8, c.tok.text, word);
    }

    fn eat(c: *Compiler, word: []const u8) Error!bool {
        if (!c.isWordTok(word)) return false;
        try c.advance();
        return true;
    }

    fn end(c: *Compiler) Error!void {
        switch (c.tok.kind) {
            .end => try c.advance(),
            .eof => {},
            else => return c.fail(.expected_end),
        }
    }

    // ---- statements ----

    fn statement(c: *Compiler) Error!void {
        if (c.tok.kind == .end) return c.advance();
        if (c.isWordTok("accept") or c.isWordTok("drop")) return c.rule();
        if (try c.eat("default")) return c.defaultStatement();
        if (try c.eat("set")) return c.setStatement();
        if (try c.eat("skip")) return c.skipStatement();
        return c.fail(.expected_statement);
    }

    fn direction(c: *Compiler) Error!t.Direction {
        if (try c.eat("in")) return .in;
        if (try c.eat("out")) return .out;
        return c.fail(.expected_direction);
    }

    fn verdict(c: *Compiler) Error!t.Verdict {
        if (try c.eat("accept")) return .accept;
        if (try c.eat("drop")) return .drop;
        return c.fail(.expected_verdict);
    }

    fn defaultStatement(c: *Compiler) Error!void {
        const at = c.tok.at;
        const d = try c.direction();
        const v = try c.verdict();
        if (c.seen_default[@intFromEnum(d)]) return c.failAt(.duplicate_default, at);
        c.seen_default[@intFromEnum(d)] = true;
        if (d == .in) c.out.default_in = v else c.out.default_out = v;
        try c.end();
    }

    fn interface(c: *Compiler) Error!t.Iface {
        if (c.tok.kind != .word and c.tok.kind != .string) return c.fail(.expected_interface);
        const i = t.Iface.init(c.tok.text) orelse return c.fail(.expected_interface);
        try c.advance();
        return i;
    }

    fn skipStatement(c: *Compiler) Error!void {
        if (!try c.eat("on")) return c.fail(.expected_interface);
        const at = c.tok.at;
        const i = try c.interface();
        if (c.out.skipsIface(i)) return c.failAt(.duplicate_clause, at);
        if (c.out.n_skips == table.max_skips) return c.failAt(.too_many_skips, at);
        c.out.skips[c.out.n_skips] = i;
        c.out.n_skips += 1;
        try c.end();
    }

    fn setStatement(c: *Compiler) Error!void {
        const name = c.tok.text;
        if (c.tok.kind != .word or !isSetName(name)) return c.fail(.expected_set_name);
        if (c.findSet(name) != null) return c.fail(.duplicate_set);
        if (c.n_sets == max_sets) return c.fail(.too_many_sets);
        try c.advance();
        if (c.tok.kind != .equals) return c.fail(.expected_equals);
        try c.advance();
        if (c.tok.kind != .open) return c.fail(.expected_open_brace);
        // The first entry says which kind of set this is; go back and read the list as that.
        const open = c.tok;
        const after_open = c.pos;
        try c.openList();
        const is_ports = c.looksLikePort();
        c.tok = open;
        c.pos = after_open;
        const span = if (is_ports) try c.portList() else try c.addressList();
        c.sets[c.n_sets] = .{ .name = name, .span = span, .is_ports = is_ports };
        c.n_sets += 1;
        try c.end();
    }

    /// An address has a dot or a colon in it; a port never does.
    fn looksLikePort(c: *const Compiler) bool {
        if (c.tok.kind != .word) return false;
        if (c.tok.text[0] == '$') return if (c.findSet(c.tok.text[1..])) |s| s.is_ports else false;
        return std.mem.indexOfAny(u8, c.tok.text, ".:") == null;
    }

    fn isSetName(s: []const u8) bool {
        if (s.len == 0 or s.len > max_set_name or !std.ascii.isAlphabetic(s[0])) return false;
        for (s) |b| if (!std.ascii.isAlphanumeric(b) and b != '-' and b != '_') return false;
        return true;
    }

    fn findSet(c: *const Compiler, name: []const u8) ?Set {
        for (c.sets[0..c.n_sets]) |s| if (std.mem.eql(u8, s.name, name)) return s;
        return null;
    }

    // ---- rules ----

    fn rule(c: *Compiler) Error!void {
        const start = c.tok.at;
        if (c.out.n_rules == table.max_rules) return c.fail(.too_many_rules);
        var r: table.Rule = .{ .verdict = try c.verdict(), .direction = try c.direction(), .line = c.lineOf(start) };
        var type_name: ?struct { text: []const u8, at: usize } = null;
        var ports_at: ?usize = null;
        var seen: struct { from: bool = false, to: bool = false } = .{};
        while (c.tok.kind != .end and c.tok.kind != .eof) {
            const at = c.tok.at;
            if (c.tok.kind != .word) return c.fail(.expected_end);
            if (try c.eat("on")) {
                if (!r.iface.isAny()) return c.failAt(.duplicate_clause, at);
                r.iface = try c.interface();
            } else if (c.isWordTok("ipv4") or c.isWordTok("ipv6")) {
                if (r.family != null) return c.fail(.duplicate_clause);
                r.family = if (c.isWordTok("ipv4")) .v4 else .v6;
                try c.advance();
            } else if (c.isWordTok("proto") or protocolName(c.tok.text) != null) {
                if (r.protocol != null) return c.fail(.duplicate_clause);
                _ = try c.eat("proto");
                if (c.tok.kind != .word) return c.fail(.expected_protocol);
                r.protocol = protocolName(c.tok.text) orelse digits(u8, c.tok.text) orelse
                    return c.fail(.expected_protocol);
                try c.advance();
            } else if (try c.eat("type")) {
                if (type_name != null) return c.failAt(.duplicate_clause, at);
                if (c.tok.kind != .word) return c.fail(.expected_icmp_type);
                type_name = .{ .text = c.tok.text, .at = c.tok.at };
                try c.advance();
            } else if (c.isWordTok("from") or c.isWordTok("to")) {
                const is_from = c.isWordTok("from");
                const seen_it = if (is_from) &seen.from else &seen.to;
                if (seen_it.*) return c.fail(.duplicate_clause);
                seen_it.* = true;
                try c.advance();
                const addr = if (is_from) &r.src else &r.dst;
                const port = if (is_from) &r.sport else &r.dport;
                if (!c.isWordTok("port")) addr.* = try c.addresses();
                if (c.isWordTok("port")) {
                    ports_at = ports_at orelse c.tok.at;
                    try c.advance();
                    port.* = try c.ports();
                }
            } else if (try c.eat("limit")) {
                if (r.limit != null) return c.failAt(.duplicate_clause, at);
                if (r.verdict != .accept) return c.failAt(.limit_on_drop, at);
                r.limit = try c.limit(at);
            } else if (try c.eat("label")) {
                if (r.label.len != 0) return c.failAt(.duplicate_clause, at);
                r.label = try c.labelText();
            } else return c.fail(.expected_end);
        }
        try c.finishRule(&r, start, ports_at, if (type_name) |n| .{ n.text, n.at } else null);
        c.out.rules[c.out.n_rules] = r;
        c.out.n_rules += 1;
        try c.end();
    }

    /// Checks that need the whole rule.
    fn finishRule(c: *Compiler, r: *table.Rule, start: usize, ports_at: ?usize, type_name: ?struct { []const u8, usize }) Error!void {
        if (ports_at) |at| if (r.protocol != t.proto.tcp and r.protocol != t.proto.udp)
            return c.failAt(.port_without_protocol, at);
        const icmp_family: ?t.Family = switch (r.protocol orelse 255) {
            t.proto.icmp => .v4,
            t.proto.icmpv6 => .v6,
            else => null,
        };
        if (type_name) |n| {
            const family = icmp_family orelse return c.failAt(.type_without_icmp, n[1]);
            r.icmp_type = icmpType(family, n[0]) orelse {
                for (tracked_names) |name| if (std.mem.eql(u8, name, n[0])) return c.failAt(.type_is_tracked, n[1]);
                return c.failAt(.expected_icmp_type, n[1]);
            };
            if (icmpTypeName(family, r.icmp_type.?) == null) return c.failAt(.type_is_tracked, n[1]);
        }
        // Every clause that names an IP version must leave one version in common.
        var four = true;
        var six = true;
        for ([_]?t.Family{ r.family, icmp_family }) |f| if (f) |family| {
            if (family == .v4) six = false else four = false;
        };
        for ([_]Span{ r.src, r.dst }) |s| {
            // A negated list matches every address of the other version, so it rules out nothing.
            if (s.len == 0 or s.negated) continue;
            var has4 = false;
            var has6 = false;
            for (c.out.prefixesOf(s)) |p| if (p.addr.family == .v4) {
                has4 = true;
            } else {
                has6 = true;
            };
            four = four and has4;
            six = six and has6;
        }
        if (!four and !six) return c.failAt(.family_conflict, start);
    }

    fn protocolName(s: []const u8) ?u8 {
        inline for (.{ t.proto.tcp, t.proto.udp, t.proto.icmp, t.proto.icmpv6 }) |p|
            if (std.mem.eql(u8, s, t.proto.name(p).?)) return p;
        return null;
    }

    fn limit(c: *Compiler, at: usize) Error!u8 {
        if (c.out.n_limits == table.max_limits) return c.failAt(.too_many_limits, at);
        var l: lim.Limit = .{ .count = try c.number(lim.max_count), .period = 0, .burst = 5, .per_source = false };
        if (c.tok.kind != .slash) return c.fail(.expected_period);
        try c.advance();
        const seconds: u64 = for (periods) |p| {
            if (try c.eat(p[0])) break p[1];
        } else return c.fail(.expected_period);
        l.period = seconds * std.time.ns_per_s;
        if (try c.eat("burst")) l.burst = try c.number(lim.max_burst);
        if (try c.eat("per")) {
            if (!try c.eat("source")) return c.fail(.expected_source);
            l.per_source = true;
        }
        c.out.limits[c.out.n_limits] = l;
        c.out.n_limits += 1;
        return c.out.n_limits - 1;
    }

    fn number(c: *Compiler, max: u32) Error!u32 {
        if (c.tok.kind != .word) return c.fail(.expected_number);
        for (c.tok.text) |b| if (!std.ascii.isDigit(b)) return c.fail(.expected_number);
        const n = digits(u32, c.tok.text) orelse return c.fail(.number_out_of_range);
        if (n == 0 or n > max) return c.fail(.number_out_of_range);
        try c.advance();
        return n;
    }

    fn labelText(c: *Compiler) Error!Span {
        if (c.tok.kind != .string) return c.fail(.expected_string);
        const s = c.tok.text;
        if (s.len == 0 or s.len > max_label) return c.fail(.bad_label);
        for (s) |b| if (b < ' ' or b > '~') return c.fail(.bad_label);
        if (c.out.n_text + s.len > table.max_text) return c.fail(.too_much_label_text);
        const span: Span = .{ .first = c.out.n_text, .len = @intCast(s.len) };
        @memcpy(c.out.text[span.first..][0..s.len], s);
        c.out.n_text += span.len;
        try c.advance();
        return span;
    }

    // ---- addresses and ports ----

    fn bang(c: *Compiler) Error!bool {
        if (c.tok.kind != .bang) return false;
        try c.advance();
        return true;
    }

    /// `any` | [!] (address | list | $set)
    fn addresses(c: *Compiler) Error!Span {
        const negated = try c.bang();
        if (c.isWordTok("any")) {
            if (negated) return c.fail(.negated_any);
            try c.advance();
            return .{};
        }
        var span: Span = undefined;
        if (c.tok.kind == .open) {
            span = try c.addressList();
        } else if (c.tok.kind == .word and c.tok.text[0] == '$') {
            const set = c.findSet(c.tok.text[1..]) orelse return c.fail(.unknown_set);
            if (set.is_ports) return c.fail(.set_is_ports);
            span = set.span;
            try c.advance();
        } else {
            span = .{ .first = c.out.n_prefixes, .len = 1 };
            try c.addPrefix(try c.prefix());
        }
        span.negated = negated;
        return span;
    }

    fn ports(c: *Compiler) Error!Span {
        const negated = try c.bang();
        var span: Span = undefined;
        if (c.tok.kind == .open) {
            span = try c.portList();
        } else if (c.tok.kind == .word and c.tok.text[0] == '$') {
            const set = c.findSet(c.tok.text[1..]) orelse return c.fail(.unknown_set);
            if (!set.is_ports) return c.fail(.set_is_addresses);
            span = set.span;
            try c.advance();
        } else {
            span = .{ .first = c.out.n_ports, .len = 1 };
            try c.addPorts(try c.portRange());
        }
        span.negated = negated;
        return span;
    }

    /// Steps over `{` and, after each entry, `,` or `}`. True while another entry follows.
    fn openList(c: *Compiler) Error!void {
        c.in_list = true;
        try c.advance();
        if (c.tok.kind == .close) return c.fail(.empty_set);
    }

    fn nextInList(c: *Compiler) Error!bool {
        if (c.tok.kind == .comma) {
            try c.advance();
            if (c.tok.kind != .close) return true; // a trailing comma is fine
        }
        if (c.tok.kind != .close) return c.fail(.expected_close_brace);
        c.in_list = false;
        try c.advance();
        return false;
    }

    fn addressList(c: *Compiler) Error!Span {
        const first = c.out.n_prefixes;
        try c.openList();
        while (true) {
            if (c.tok.kind == .word and c.tok.text[0] == '$') {
                const set = c.findSet(c.tok.text[1..]) orelse return c.fail(.unknown_set);
                if (set.is_ports) return c.fail(.set_is_ports);
                for (set.span.first..set.span.first + set.span.len) |i| try c.addPrefix(c.out.prefixes[i]);
                try c.advance();
            } else try c.addPrefix(try c.prefix());
            if (!try c.nextInList()) break;
        }
        return .{ .first = first, .len = c.out.n_prefixes - first };
    }

    fn portList(c: *Compiler) Error!Span {
        const first = c.out.n_ports;
        try c.openList();
        while (true) {
            if (c.tok.kind == .word and c.tok.text[0] == '$') {
                const set = c.findSet(c.tok.text[1..]) orelse return c.fail(.unknown_set);
                if (!set.is_ports) return c.fail(.set_is_addresses);
                for (set.span.first..set.span.first + set.span.len) |i| try c.addPorts(c.out.ports[i]);
                try c.advance();
            } else try c.addPorts(try c.portRange());
            if (!try c.nextInList()) break;
        }
        return .{ .first = first, .len = c.out.n_ports - first };
    }

    fn addPrefix(c: *Compiler, p: t.Prefix) Error!void {
        if (c.out.n_prefixes == table.max_prefixes) return c.fail(.too_many_addresses);
        c.out.prefixes[c.out.n_prefixes] = p;
        c.out.n_prefixes += 1;
    }

    fn addPorts(c: *Compiler, p: t.PortRange) Error!void {
        if (c.out.n_ports == table.max_ports) return c.fail(.too_many_ports);
        c.out.ports[c.out.n_ports] = p;
        c.out.n_ports += 1;
    }

    fn prefix(c: *Compiler) Error!t.Prefix {
        if (c.tok.kind != .word) return c.fail(.expected_address);
        const at = c.tok.at;
        const addr = parseAddr(c.tok.text) orelse
            return c.fail(if (std.mem.indexOfAny(u8, c.tok.text, ".:") == null) .expected_address else .bad_address);
        try c.advance();
        if (c.tok.kind != .slash) return .init(addr, addr.bits());
        try c.advance();
        if (c.tok.kind != .word) return c.fail(.bad_prefix_length);
        const len = digits(u8, c.tok.text) orelse return c.fail(.bad_prefix_length);
        if (len > addr.bits()) return c.fail(.bad_prefix_length);
        const p = t.Prefix.init(addr, len);
        if (!p.addr.eql(addr)) return c.failAt(.host_bits_set, at);
        try c.advance();
        return p;
    }

    fn portRange(c: *Compiler) Error!t.PortRange {
        if (c.tok.kind != .word) return c.fail(.expected_port);
        var parts = std.mem.splitScalar(u8, c.tok.text, '-');
        const first = digits(u16, parts.first()) orelse return c.fail(.expected_port);
        const last = if (parts.next()) |s| digits(u16, s) orelse return c.fail(.expected_port) else first;
        if (parts.next() != null) return c.fail(.expected_port);
        if (last < first) return c.fail(.bad_port_range);
        try c.advance();
        return .{ .first = first, .last = last };
    }
};

const periods = [_]struct { []const u8, u64 }{
    .{ "second", 1 }, .{ "minute", 60 }, .{ "hour", 3600 }, .{ "day", 86400 },
};

/// Digits only: `std.fmt.parseInt` also takes signs and underscores.
fn digits(comptime T: type, s: []const u8) ?T {
    for (s) |b| if (!std.ascii.isDigit(b)) return null;
    return std.fmt.parseInt(T, s, 10) catch null;
}

/// Dotted-quad IPv4 without leading zeros, or IPv6 text (RFC 4291 section 2.2), no zone.
pub fn parseAddr(s: []const u8) ?t.Addr {
    if (std.mem.indexOfScalar(u8, s, ':') == null) return .v4(parse4(s) orelse return null);
    var out: [16]u8 = @splat(0);
    var n: usize = 0; // bytes written
    var gap: ?usize = null; // where "::" stands
    var rest = s;
    if (std.mem.startsWith(u8, rest, "::")) {
        gap = 0;
        rest = rest[2..];
    }
    while (rest.len > 0) {
        const colon = std.mem.indexOfScalar(u8, rest, ':');
        const group = rest[0 .. colon orelse rest.len];
        if (std.mem.indexOfScalar(u8, group, '.') != null) {
            if (colon != null or n > 12) return null;
            out[n..][0..4].* = parse4(group) orelse return null;
            n += 4;
            break;
        }
        if (group.len == 0 or group.len > 4 or n > 14) return null;
        var value: u16 = 0;
        for (group) |b| value = value << 4 | (std.fmt.charToDigit(b, 16) catch return null);
        std.mem.writeInt(u16, out[n..][0..2], value, .big);
        n += 2;
        const c = colon orelse break;
        rest = rest[c + 1 ..];
        if (rest.len == 0) return null; // a single trailing colon
        if (rest[0] == ':') {
            if (gap != null) return null;
            gap = n;
            rest = rest[1..];
        }
    }
    if (gap) |g| {
        if (n == 16) return null; // "::" must stand for something
        std.mem.copyBackwards(u8, out[16 - (n - g) ..], out[g..n]);
        @memset(out[g .. 16 - (n - g)], 0);
    } else if (n != 16) return null;
    return .v6(out);
}

fn parse4(s: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, s, '.');
    for (&out) |*b| {
        const part = parts.next() orelse return null;
        if (part.len == 0 or part.len > 3 or (part.len > 1 and part[0] == '0')) return null;
        for (part) |d| if (!std.ascii.isDigit(d)) return null;
        b.* = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    return if (parts.next() == null) out else null;
}

const TypeName = struct { t.Family, u8, []const u8 };

/// The types a rule can be asked about, by their names in the IANA registries. The others are
/// errors and replies, which connection tracking settles, or types no host needs.
const type_names = [_]TypeName{
    .{ .v4, 5, "redirect" },
    .{ .v4, 8, "echo-request" },
    .{ .v4, 9, "router-advertisement" },
    .{ .v4, 10, "router-solicitation" },
    .{ .v4, 13, "timestamp-request" },
    .{ .v6, 128, "echo-request" },
    .{ .v6, 130, "listener-query" },
    .{ .v6, 131, "listener-report" },
    .{ .v6, 132, "listener-done" },
    .{ .v6, 133, "router-solicitation" },
    .{ .v6, 134, "router-advertisement" },
    .{ .v6, 135, "neighbour-solicitation" },
    .{ .v6, 136, "neighbour-advertisement" },
    .{ .v6, 137, "redirect" },
    .{ .v6, 143, "listener-report-v2" },
};

const tracked_names = [_][]const u8{
    "echo-reply",     "destination-unreachable", "time-exceeded", "parameter-problem",
    "packet-too-big", "timestamp-reply",
};

pub fn icmpType(family: t.Family, s: []const u8) ?u8 {
    for (type_names) |n| if (n[0] == family and std.mem.eql(u8, n[2], s)) return n[1];
    return digits(u8, s);
}

pub fn icmpTypeName(family: t.Family, value: u8) ?[]const u8 {
    for (type_names) |n| if (n[0] == family and n[1] == value) return n[2];
    return null;
}

fn lint(out: *const Table, report: *Report) void {
    const rules = out.ruleSlice();
    var work: u32 = max_lint_work;
    for (rules, 0..) |*r, i| {
        for (rules[0..i], 0..) |*earlier, j| if (out.covers(earlier, r, &work)) {
            report.warn(.{ .kind = .unreachable_rule, .rule = @intCast(i), .by = @intCast(j) });
            break;
        };
    }
    if (work == 0) report.warn(.{ .kind = .not_all_compared });
    if (out.default_in == .accept) return;
    var any_v6 = false;
    for (rules) |*r| {
        if (r.direction != .in or r.verdict != .accept) continue;
        if (r.family == .v4 or r.protocol == t.proto.icmp) continue;
        var v6 = r.src.len == 0 or r.src.negated;
        for (out.prefixesOf(r.src)) |p| v6 = v6 or p.addr.family == .v6;
        if (!v6) continue;
        if (r.protocol == null or (r.protocol == t.proto.icmpv6 and (r.icmp_type == null or r.icmp_type == 135))) return;
        any_v6 = true;
    }
    if (any_v6) report.warn(.{ .kind = .no_neighbour_discovery });
}

// ---- printing ----

/// One rule in the language itself, without its new line; it compiles back to the same rule.
pub fn writeRule(tab: *const Table, r: *const table.Rule, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{s} {s}", .{ @tagName(r.verdict), @tagName(r.direction) });
    if (!r.iface.isAny()) try w.print(" on \"{s}\"", .{r.iface.slice()});
    if (r.family) |f| try w.print(" ip{s}", .{@tagName(f)});
    if (r.protocol) |p| {
        if (t.proto.name(p)) |n| try w.print(" {s}", .{n}) else try w.print(" proto {d}", .{p});
    }
    if (r.icmp_type) |i| {
        const family: t.Family = if (r.protocol == t.proto.icmpv6) .v6 else .v4;
        if (icmpTypeName(family, i)) |n| try w.print(" type {s}", .{n}) else try w.print(" type {d}", .{i});
    }
    for ([_][]const u8{ "from", "to" }, [_]Span{ r.src, r.dst }, [_]Span{ r.sport, r.dport }) |word, addrs, ports| {
        if (addrs.len == 0 and ports.len == 0) continue;
        try w.print(" {s}", .{word});
        if (addrs.len != 0) {
            try w.writeAll(if (addrs.negated) " ! " else " ");
            if (addrs.len > 1) try w.writeAll("{ ");
            for (tab.prefixesOf(addrs), 0..) |p, i| {
                if (i != 0) try w.writeAll(", ");
                try p.format(w);
            }
            if (addrs.len > 1) try w.writeAll(" }");
        }
        if (ports.len != 0) {
            try w.writeAll(if (ports.negated) " port ! " else " port ");
            if (ports.len > 1) try w.writeAll("{ ");
            for (tab.portsOf(ports), 0..) |p, i| {
                if (i != 0) try w.writeAll(", ");
                if (p.first == p.last) try w.print("{d}", .{p.first}) else try w.print("{d}-{d}", .{ p.first, p.last });
            }
            if (ports.len > 1) try w.writeAll(" }");
        }
    }
    if (r.limit) |i| {
        const l = tab.limits[i];
        const name = for (periods) |p| {
            if (l.period == p[1] * std.time.ns_per_s) break p[0];
        } else "second";
        try w.print(" limit {d}/{s} burst {d}", .{ l.count, name, l.burst });
        if (l.per_source) try w.writeAll(" per source");
    }
    if (r.label.len != 0) try w.print(" label \"{s}\"", .{tab.label(r)});
}

/// The whole table as a rule file. Sets are written out where they are used.
pub fn write(tab: *const Table, w: *std.Io.Writer) std.Io.Writer.Error!void {
    for (tab.skipSlice()) |*s| try w.print("skip on \"{s}\"\n", .{s.slice()});
    try w.print("default in {s}\ndefault out {s}\n", .{ @tagName(tab.default_in), @tagName(tab.default_out) });
    for (tab.ruleSlice()) |*r| {
        try writeRule(tab, r, w);
        try w.writeByte('\n');
    }
}
