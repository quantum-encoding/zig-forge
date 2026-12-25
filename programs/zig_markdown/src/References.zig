//! Link reference definitions, found by their labels. They are sorted and searched rather
//! than hashed, so that no choice of labels makes finding them slow.

const std = @import("std");
const chars = @import("chars.zig");
const scan = @import("scan.zig");
const Document = @import("Document.zig");
const appendValid = @import("blocks.zig").appendValid;
const Span = Document.Span;
const References = @This();

pub const Definition = struct {
    label_start: usize,
    label_len: usize,
    destination: Span,
    title: Span,
};

doc: *Document,
list: std.ArrayList(Definition) = .empty,
labels: std.ArrayList(u8) = .empty,
scratch: std.ArrayList(u8) = .empty,
/// How many bytes of destinations and titles may still be used. Without a limit, a short
/// document that uses a long definition many times becomes a very long page.
budget: usize,

pub fn deinit(r: *References) void {
    r.list.deinit(r.doc.gpa);
    r.labels.deinit(r.doc.gpa);
    r.scratch.deinit(r.doc.gpa);
}

/// `text` with characters for references and, except in links in <>, without backslashes
/// that escape something.
pub fn decode(r: *References, how: enum { with_escapes, only_references }, text: []const u8) !Span {
    const out = &r.doc.decoded;
    const gpa = r.doc.gpa;
    const start = out.items.len;
    var from: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfAnyPos(u8, text, i, "\\&")) |at| {
        i = at + 1;
        if (text[at] == '\\') {
            if (how == .only_references or i == text.len or !chars.isPunctuation(text[i])) continue;
            try appendValid(gpa, out, text[from..at]);
            from = i;
            i += 1;
        } else if (chars.reference(text[at..])) |c| {
            try appendValid(gpa, out, text[from..at]);
            try out.appendSlice(gpa, c.bytes[0..c.bytes_len]);
            i = at + c.len;
            from = i;
        }
    }
    try appendValid(gpa, out, text[from..]);
    if (out.items.len >= Document.decoded_bit) return error.InputTooLong;
    return .{ .start = @as(u32, @intCast(start)) | Document.decoded_bit, .len = @intCast(out.items.len - start) };
}

pub fn define(r: *References, text: []const u8, d: scan.Definition) !void {
    const start = r.labels.items.len;
    try normalize(r.doc.gpa, &r.labels, text[d.label.start..d.label.end]);
    try r.list.append(r.doc.gpa, .{
        .label_start = start,
        .label_len = r.labels.items.len - start,
        .destination = try r.decode(.with_escapes, text[d.destination.start..d.destination.end]),
        .title = if (d.title) |t| try r.decode(.with_escapes, text[t.start..t.end]) else .{},
    });
}

fn labelOf(r: *const References, d: Definition) []const u8 {
    return r.labels.items[d.label_start..][0..d.label_len];
}

fn lessThan(r: *const References, a: Definition, b: Definition) bool {
    return std.mem.lessThan(u8, r.labelOf(a), r.labelOf(b));
}

/// To be called once, before `find`. Of definitions of one label the first one stays first.
pub fn sort(r: *References) void {
    std.sort.block(Definition, r.list.items, @as(*const References, r), lessThan);
}

pub fn find(r: *References, label: []const u8) !?Definition {
    if (r.list.items.len == 0 or label.len > 999) return null;
    r.scratch.clearRetainingCapacity();
    try normalize(r.doc.gpa, &r.scratch, label);
    var lo: usize = 0;
    var hi = r.list.items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.lessThan(u8, r.labelOf(r.list.items[mid]), r.scratch.items)) lo = mid + 1 else hi = mid;
    }
    if (lo == r.list.items.len) return null;
    const d = r.list.items[lo];
    if (!std.mem.eql(u8, r.labelOf(d), r.scratch.items)) return null;
    const size = d.destination.len + @as(usize, d.title.len);
    if (size > r.budget) return null;
    r.budget -= size;
    return d;
}

/// Folds case, and makes one space of each run of space, and none at the ends.
fn normalize(gpa: std.mem.Allocator, out: *std.ArrayList(u8), label: []const u8) !void {
    const text = std.mem.trim(u8, label, " \t\n");
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == ' ' or text[i] == '\t' or text[i] == '\n') {
            while (text[i] == ' ' or text[i] == '\t' or text[i] == '\n') i += 1;
            try out.append(gpa, ' ');
            continue;
        }
        const d = chars.decode(text[i..]);
        i += d.len;
        var folded: [3]u21 = undefined;
        for (chars.fold(d.c, &folded)) |c| {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(c, &b) catch continue;
            try out.appendSlice(gpa, b[0..n]);
        }
    }
}
