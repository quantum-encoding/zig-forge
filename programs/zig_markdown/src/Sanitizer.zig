//! Raw HTML without what could run, load, hide or cover something.
//!
//! Nothing is copied: a tag is written anew from the lists below, with decoded and freshly
//! quoted values. Elements are always closed, at the latest where the Markdown element ends
//! that they are in, and a closing tag closes only what was opened there. So a page around
//! the document stays intact.

const std = @import("std");
const chars = @import("chars.zig");
const scan = @import("scan.zig");
const url = @import("url.zig");
const html = @import("html.zig");
const Sanitizer = @This();

const Element = enum {
    a,
    abbr,
    b,
    blockquote,
    br,
    caption,
    center,
    cite,
    code,
    dd,
    del,
    details,
    dfn,
    div,
    dl,
    dt,
    em,
    figcaption,
    figure,
    h1,
    h2,
    h3,
    h4,
    h5,
    h6,
    hr,
    i,
    img,
    ins,
    kbd,
    li,
    mark,
    ol,
    p,
    pre,
    q,
    rp,
    rt,
    ruby,
    s,
    samp,
    small,
    span,
    strike,
    strong,
    sub,
    summary,
    sup,
    table,
    tbody,
    td,
    tfoot,
    th,
    thead,
    tr,
    tt,
    u,
    ul,
    @"var",
    wbr,

    fn isEmpty(e: Element) bool {
        return e == .br or e == .hr or e == .img or e == .wbr;
    }
};

const Attribute = enum { @"align", alt, colspan, height, href, open, rowspan, src, start, title, width };

fn allows(e: Element, a: Attribute) bool {
    return switch (a) {
        .title => true,
        .@"align" => switch (e) {
            .div, .p, .img, .table, .td, .th, .tr, .h1, .h2, .h3, .h4, .h5, .h6 => true,
            else => false,
        },
        .alt, .src => e == .img,
        .height, .width => e == .img or e == .td or e == .th or e == .table,
        .colspan, .rowspan => e == .td or e == .th,
        .href => e == .a,
        .open => e == .details,
        .start => e == .ol,
    };
}

/// What these hold is not text for the reader, so it goes with them.
const dropped = [_][]const u8{
    "applet", "iframe", "math", "noembed", "noframes", "noscript", "object", "script", "select", "style", "svg", "template", "textarea", "title", "xmp",
};

const elements = std.enums.values(Element).len;
const Open = struct { element: Element, scope: usize, before: ?usize };

gpa: std.mem.Allocator,
w: *std.Io.Writer,
any_scheme: bool,
/// Markdown elements that are open.
scope: usize = 0,
open: std.ArrayList(Open) = .empty,
/// Where in `open` each element was last.
last: [elements]?usize = @splat(null),
value: std.ArrayList(u8) = .empty,

pub fn deinit(z: *Sanitizer) void {
    z.open.deinit(z.gpa);
    z.value.deinit(z.gpa);
}

pub fn enter(z: *Sanitizer) void {
    z.scope += 1;
}

pub fn leave(z: *Sanitizer) !void {
    while (z.open.items.len > 0 and z.open.items[z.open.items.len - 1].scope == z.scope) try z.close();
    z.scope -= 1;
}

fn close(z: *Sanitizer) !void {
    const o = z.open.pop().?;
    z.last[@intFromEnum(o.element)] = o.before;
    try z.w.print("</{s}>", .{@tagName(o.element)});
}

pub fn write(z: *Sanitizer, s: []const u8) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, i, '<')) |at| {
        try z.text(s[i..at]);
        i = skip(s, at) orelse if (scan.tag(s, at)) |end| try z.tag(s, at, end) else {
            try z.w.writeAll("&lt;");
            i = at + 1;
            continue;
        };
    }
    try z.text(s[i..]);
}

/// Text, in which character references stay as they are.
fn text(z: *Sanitizer, s: []const u8) !void {
    var from: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, i, '&')) |at| {
        if (chars.reference(s[at..])) |r| {
            i = at + r.len;
            continue;
        }
        try keepReferences(z.w, s[from..at]);
        try z.w.writeAll("&amp;");
        i = at + 1;
        from = i;
    }
    try keepReferences(z.w, s[from..]);
}

fn keepReferences(w: *std.Io.Writer, s: []const u8) !void {
    var from: usize = 0;
    for (s, 0..) |c, i| {
        const as = switch (c) {
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            else => continue,
        };
        try w.writeAll(s[from..i]);
        try w.writeAll(as);
        from = i + 1;
    }
    try w.writeAll(s[from..]);
}

/// The end of a comment, a declaration or the like.
fn skip(s: []const u8, at: usize) ?usize {
    const rest = s[at..];
    const end: []const u8 = if (std.mem.startsWith(u8, rest, "<!-->"))
        return at + 5
    else if (std.mem.startsWith(u8, rest, "<!--->"))
        return at + 6
    else if (std.mem.startsWith(u8, rest, "<!--"))
        "-->"
    else if (std.mem.startsWith(u8, rest, "<![CDATA["))
        "]]>"
    else if (std.mem.startsWith(u8, rest, "<!") or std.mem.startsWith(u8, rest, "<?"))
        ">"
    else
        return null;
    return if (std.mem.indexOfPos(u8, s, at + 2, end)) |i| i + end.len else s.len;
}

/// Writes the tag from `at` to `end` if it is allowed. Returns where to go on.
fn tag(z: *Sanitizer, s: []const u8, at: usize, end: usize) !usize {
    const closing = s[at + 1] == '/';
    const start = at + 1 + @intFromBool(closing);
    const name_end = scan.tagName(s, start).?;
    var buffer: [16]u8 = undefined;
    if (name_end - start > buffer.len) return end;
    const name = std.ascii.lowerString(&buffer, s[start..name_end]);
    const e = std.meta.stringToEnum(Element, name) orelse {
        return if (!closing and isDropped(name)) endOf(s, end, name) else end;
    };
    if (closing) {
        const i = z.last[@intFromEnum(e)] orelse return end;
        if (z.open.items[i].scope != z.scope) return end;
        while (z.open.items.len > i) try z.close();
        return end;
    }
    try z.w.print("<{s}", .{name});
    try z.attributes(e, s, name_end);
    if (e.isEmpty()) {
        try z.w.writeAll(" />");
        return end;
    }
    try z.w.writeAll(">");
    const last = &z.last[@intFromEnum(e)];
    z.open.append(z.gpa, .{ .element = e, .scope = z.scope, .before = last.* }) catch return error.WriteFailed;
    last.* = z.open.items.len - 1;
    return end;
}

fn isDropped(name: []const u8) bool {
    for (dropped) |d| if (std.mem.eql(u8, d, name)) return true;
    return false;
}

/// The text of a piece of HTML, without tags, comments, scripts and the like.
pub const Text = struct {
    s: []const u8,
    i: usize = 0,

    pub fn next(t: *Text) ?[]const u8 {
        while (t.i < t.s.len) {
            const at = std.mem.indexOfScalarPos(u8, t.s, t.i, '<') orelse t.s.len;
            if (at > t.i) {
                defer t.i = at;
                return t.s[t.i..at];
            }
            if (skip(t.s, at)) |end| {
                t.i = end;
                continue;
            }
            const end = scan.tag(t.s, at) orelse {
                t.i = at + 1;
                return t.s[at..][0..1];
            };
            t.i = end;
            if (t.s[at + 1] == '/') continue;
            const name = t.s[at + 1 .. scan.tagName(t.s, at + 1).?];
            var buffer: [16]u8 = undefined;
            if (name.len <= buffer.len and isDropped(std.ascii.lowerString(&buffer, name))) t.i = endOf(t.s, end, name);
        }
        return null;
    }
};

fn endOf(s: []const u8, from: usize, name: []const u8) usize {
    var i = from;
    while (std.mem.indexOfPos(u8, s, i, "</")) |at| {
        i = at + 2;
        if (!std.ascii.startsWithIgnoreCase(s[i..], name)) continue;
        return (std.mem.indexOfScalarPos(u8, s, i, '>') orelse return s.len) + 1;
    }
    return s.len;
}

fn attributes(z: *Sanitizer, e: Element, s: []const u8, from: usize) !void {
    var seen: u32 = 0;
    var i = from;
    while (scan.attribute(s, i)) |a| {
        i = a.after;
        var buffer: [8]u8 = undefined;
        if (a.name.len > buffer.len) continue;
        const name = std.ascii.lowerString(&buffer, a.name);
        const which = std.meta.stringToEnum(Attribute, name) orelse continue;
        const bit = @as(u32, 1) << @intFromEnum(which);
        if (!allows(e, which) or seen & bit != 0) continue;
        seen |= bit;
        z.decode(a.value orelse "") catch return error.WriteFailed;
        const v = z.value.items;
        const ok = switch (which) {
            .title, .alt, .open => true,
            .@"align" => for ([_][]const u8{ "left", "center", "right", "justify" }) |x| {
                if (std.ascii.eqlIgnoreCase(x, v)) break true;
            } else false,
            .colspan, .rowspan, .start => isNumber(v),
            .height, .width => isNumber(if (std.mem.endsWith(u8, v, "%")) v[0 .. v.len - 1] else v),
            .href => z.any_scheme or url.isSafe(v, .link),
            .src => z.any_scheme or url.isSafe(v, .image),
        };
        if (!ok) continue;
        try z.w.print(" {s}=\"", .{name});
        switch (which) {
            .href, .src => try html.writeAddress(z.w, v),
            .open => {},
            else => try html.escape(z.w, v),
        }
        try z.w.writeAll("\"");
    }
}

fn isNumber(s: []const u8) bool {
    if (s.len == 0 or s.len > 4) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn decode(z: *Sanitizer, s: []const u8) !void {
    z.value.clearRetainingCapacity();
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, i, '&')) |at| {
        try z.value.appendSlice(z.gpa, s[i..at]);
        if (chars.reference(s[at..])) |r| {
            try z.value.appendSlice(z.gpa, r.bytes[0..r.bytes_len]);
            i = at + r.len;
        } else {
            try z.value.append(z.gpa, '&');
            i = at + 1;
        }
    }
    try z.value.appendSlice(z.gpa, s[i..]);
}
