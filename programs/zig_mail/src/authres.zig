//! The Authentication-Results field, RFC 8601: written for the hosts and programs behind this
//! one, and recognized, so that a stranger's can be taken out.

const std = @import("std");
const Allocator = std.mem.Allocator;
const text = @import("text.zig");
const header = @import("header.zig");
const spf = @import("spf.zig");
const dkim = @import("dkim.zig");
const dmarc = @import("dmarc.zig");
const arc = @import("arc.zig");

pub const Property = struct { name: []const u8, value: []const u8 };

pub const Item = struct {
    method: []const u8,
    result: []const u8,
    reason: []const u8 = "",
    properties: []const Property = &.{},
};

/// What the checks of this library found; null for what was not checked.
pub const Findings = struct {
    spf: ?struct { result: spf.Result, query: spf.Query } = null,
    dkim: ?[]const dkim.Result = null,
    dmarc: ?struct { result: dmarc.Result, author: []const u8 } = null,
    arc: ?arc.Result = null,
};

pub fn items(a: Allocator, f: Findings) Allocator.Error![]const Item {
    var out: std.ArrayList(Item) = .empty;
    if (f.spf) |s| {
        const name, const checked = if (s.query.mail_from.len == 0) .{ "smtp.helo", s.query.helo } else .{ "smtp.mailfrom", s.query.mail_from };
        try out.append(a, .{ .method = "spf", .result = @tagName(s.result.status), .properties = try a.dupe(Property, &.{.{ .name = name, .value = checked }}) });
    }
    if (f.dkim) |list| {
        if (list.len == 0) try out.append(a, .{ .method = "dkim", .result = "none" });
        for (list) |r| {
            var p: std.ArrayList(Property) = .empty;
            for ([_]Property{ .{ .name = "header.d", .value = r.domain }, .{ .name = "header.i", .value = r.identity }, .{ .name = "header.s", .value = r.selector }, .{ .name = "header.b", .value = r.signature } }) |x| if (x.value.len != 0) try p.append(a, x);
            if (r.algorithm) |x| try p.append(a, .{ .name = "header.a", .value = if (x == .rsa) "rsa-sha256" else "ed25519-sha256" });
            const reason = if (r.reason == .none) "" else try std.mem.replaceOwned(u8, a, @tagName(r.reason), "_", " ");
            // Section 6.7.1: a signature that is only a test counts as none.
            try out.append(a, .{ .method = "dkim", .result = if (r.testing and r.status != .pass) "none" else @tagName(r.status), .reason = reason, .properties = p.items });
        }
    }
    if (f.dmarc) |d| try out.append(a, .{ .method = "dmarc", .result = @tagName(d.result.status), .properties = try a.dupe(Property, &.{.{ .name = "header.from", .value = d.author }}) });
    if (f.arc) |r| try out.append(a, .{ .method = "arc", .result = @tagName(r.status) });
    return out.items;
}

/// The value of the field, folded, without a line end. `id` names the host or its group of
/// hosts; readers go by it.
pub fn write(a: Allocator, id: []const u8, list: []const Item) (Allocator.Error || error{BadValue})![]const u8 {
    var out: text.List = .empty;
    if (id.len == 0) return error.BadValue;
    try value(a, &out, id);
    if (list.len == 0) try out.appendSlice(a, "; none");
    for (list) |i| {
        for ([_][]const u8{ i.method, i.result }) |s| if (!isKeyword(s)) return error.BadValue;
        try out.print(a, ";\r\n\t{s}={s}", .{ i.method, i.result });
        if (i.reason.len != 0) {
            try out.appendSlice(a, " reason=");
            try value(a, &out, i.reason);
        }
        for (i.properties) |p| {
            const dot = std.mem.indexOfScalar(u8, p.name, '.') orelse return error.BadValue;
            if (!isKeyword(p.name[0..dot]) or !isKeyword(p.name[dot + 1 ..])) return error.BadValue;
            try out.print(a, "\r\n\t {s}=", .{p.name});
            try value(a, &out, p.value);
        }
    }
    return out.items;
}

fn isKeyword(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    return s.len != 0 and s[0] != '-' and s[s.len - 1] != '-';
}

/// These come from the sender. Controls become "?" and what is too long for a line is cut.
fn value(a: Allocator, out: *text.List, full: []const u8) Allocator.Error!void {
    const s = full[0..@min(full.len, 400)];
    var plain = s.len != 0;
    var ats: usize = 0;
    for (s) |c| {
        if (c == '@') ats += 1 else if (!text.isAtext(c) and c != '.') plain = false;
        if (c == '/' or c == '=' or c == '?' or c >= 0x80) plain = false;
    }
    if (plain and ats <= 1) return out.appendSlice(a, s);
    try out.append(a, '"');
    for (s) |c| {
        if (c == '"' or c == '\\') try out.append(a, '\\');
        try out.append(a, if (text.isControl(c)) '?' else c);
    }
    try out.append(a, '"');
}

/// Whether a field that came with a message claims to be from `id`. Such fields, and those that
/// cannot be read, are to be removed at the border (section 5).
pub fn claims(a: Allocator, field_value: []const u8, id: []const u8) Allocator.Error!bool {
    var l: header.Lexer = .{ .s = try header.unfold(a, field_value) };
    l.skip() catch return true;
    var got: text.List = .empty;
    if (l.peek() == '"') {
        l.quoted(a, &got) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else true;
    } else try got.appendSlice(a, l.run(isIdByte) catch return true);
    l.skip() catch return true;
    if (l.peek()) |c| if (c != ';' and !std.ascii.isDigit(c)) return true;
    return std.ascii.eqlIgnoreCase(got.items, id);
}

fn isIdByte(c: u8) bool {
    return c > ' ' and c != 0x7f and c != ';' and c != '(' and c != '"';
}
