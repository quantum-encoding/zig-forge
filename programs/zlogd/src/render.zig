//! Entries as text and as JSON.
const std = @import("std");
const entry = @import("entry.zig");
const time = @import("time.zig");
const Writer = std.Io.Writer;

/// Text from a sender, made safe for a terminal and for one line: control characters, bytes that
/// are not UTF-8, line separators and characters that reorder text are shown as escapes, and a
/// backslash is doubled so an escape cannot be faked.
pub fn writeSafe(w: *Writer, s: []const u8) Writer.Error!void {
    var i: usize = 0;
    var plain: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        const cp: ?u21 = if (len == 0 or len > s.len - i) null else std.unicode.utf8Decode(s[i..][0..len]) catch null;
        const step: usize = if (cp == null) 1 else len;
        if (cp == null or mustEscape(cp.?)) {
            try w.writeAll(s[plain..i]);
            if (cp) |c| switch (c) {
                '\\' => try w.writeAll("\\\\"),
                '\n' => try w.writeAll("\\n"),
                '\r' => try w.writeAll("\\r"),
                '\t' => try w.writeAll("\\t"),
                else => if (c < 0x80) try w.print("\\x{x:0>2}", .{c}) else try w.print("\\u{{{x}}}", .{c}),
            } else try w.print("\\x{x:0>2}", .{s[i]});
            plain = i + step;
        }
        i += step;
    }
    try w.writeAll(s[plain..]);
}

fn mustEscape(c: u21) bool {
    return switch (c) {
        0...0x1f, '\\', 0x7f...0x9f => true,
        // Marks and isolates that change the order of what is shown, line and paragraph
        // separators, invisible characters, and tag characters.
        0x61c, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff, 0xe0000...0xe007f => true,
        else => false,
    };
}

fn jsonEscape(w: *Writer, c: u21) Writer.Error!void {
    switch (c) {
        '"', '\\' => try w.print("\\{c}", .{@as(u8, @intCast(c))}),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        // Past the first 65536 a character is a surrogate pair (RFC 8259 §7).
        else => if (c < 0x10000) try w.print("\\u{x:0>4}", .{c}) else {
            const v = c - 0x10000;
            try w.print("\\u{x:0>4}\\u{x:0>4}", .{ 0xd800 + (v >> 10), 0xdc00 + (v & 0x3ff) });
        },
    }
}

/// One line. A name the sender chose for itself is marked with `~`; an unmarked one is a unit
/// init vouched for, or `kernel`.
pub fn short(w: *Writer, v: *const entry.View) Writer.Error!void {
    var tb: [30]u8 = undefined;
    try w.print("{s} {t} ", .{ time.format(&tb, v.head.realtime, .micros), v.head.severity });
    if (v.head.source == .kernel) {
        try w.writeAll("kernel");
    } else if (v.get(.unit)) |u| {
        try writeSafe(w, u);
    } else {
        try w.writeByte('~');
        try writeSafe(w, v.get(.tag) orelse "");
    }
    if (v.getInt(.pid)) |p| try w.print("[{d}]", .{p});
    if (v.get(.unit) == null) if (v.getInt(.uid)) |u| try w.print(" uid={d}", .{u});
    try w.writeAll(": ");
    try writeSafe(w, v.get(.message) orelse "");
    if (v.head.flags.truncated) try w.writeAll(" [truncated]");
    if (v.head.flags.partial) try w.writeAll(" [continued]");
    try w.writeByte('\n');
}

/// Every field, one per line, under a line with the entry's number.
pub fn verbose(w: *Writer, stream: entry.Stream, seq: u64, v: *const entry.View) Writer.Error!void {
    var tb: [30]u8 = undefined;
    try w.print("entry {s}{d}\n  time: {s}\n  boot: {x} +{d}.{d:0>6}s\n  source: {t}\n  priority: {t}.{t}\n", .{
        if (stream == .user) "user/" else "",      seq,
        time.format(&tb, v.head.realtime, .nanos), v.head.boot,
        v.head.monotonic / std.time.ns_per_s,      v.head.monotonic % std.time.ns_per_s / 1000,
        v.head.source,                             v.head.facility,
        v.head.severity,
    });
    var it = v.iterate();
    while (it.next()) |f| {
        if (!f.id.known()) continue;
        try w.print("  {s}{t}", .{ if (f.id.attested()) "" else "~", f.id });
        if (f.name.len > 0) try w.print(" {s}", .{f.name});
        try w.writeAll(": ");
        if (f.int()) |n| try w.print("{d}", .{n}) else try writeSafe(w, f.value);
        try w.writeByte('\n');
    }
}

/// One JSON object on one line. What the sender claims about itself is under "claimed", apart
/// from what the kernel and init attest. Numbers that can pass 2^53 are strings.
pub fn json(w: *Writer, stream: entry.Stream, seq: u64, v: *const entry.View) Writer.Error!void {
    var js: std.json.Stringify = .{ .writer = w };
    var tb: [30]u8 = undefined;
    const h = v.head;
    try js.beginObject();
    try js.objectField("stream");
    try js.write(@tagName(stream));
    try js.objectField("seq");
    try js.print("\"{d}\"", .{seq});
    try js.objectField("time");
    try js.write(time.format(&tb, h.realtime, .nanos));
    try js.objectField("monotonic_ns");
    try js.print("\"{d}\"", .{h.monotonic});
    try js.objectField("boot");
    try js.print("\"{x}\"", .{h.boot});
    try js.objectField("source");
    try js.write(@tagName(h.source));
    try js.objectField("facility");
    try js.write(@tagName(h.facility));
    try js.objectField("severity");
    try js.write(@tagName(h.severity));
    inline for (.{ "truncated", "unparsed", "partial", "fields_dropped" }) |name| if (@field(h.flags, name)) {
        try js.objectField(name);
        try js.write(true);
    };
    var claims = false;
    var structured = false;
    var kernel_dict = false;
    var it = v.iterate();
    while (it.next()) |f| {
        if (!f.id.known()) continue;
        switch (f.id) {
            .structured => structured = true,
            .kernel_dict => kernel_dict = true,
            .message => {
                try js.objectField("message");
                try bytes(&js, f.value);
            },
            else => if (f.id.attested()) {
                try js.objectField(@tagName(f.id));
                if (f.int()) |n| {
                    if (f.id == .kernel_seq) try js.print("\"{d}\"", .{n}) else try js.write(n);
                } else try bytes(&js, f.value);
            } else {
                claims = true;
            },
        }
    }
    if (claims) {
        try js.objectField("claimed");
        try js.beginObject();
        it = v.iterate();
        while (it.next()) |f| {
            const name = switch (f.id) {
                .tag, .hostname, .msgid => @tagName(f.id),
                .claimed_pid => "pid",
                .claimed_time => "time",
                else => continue,
            };
            try js.objectField(name);
            try bytes(&js, f.value);
        }
        try js.endObject();
    }
    if (structured) try pairs(&js, v, .structured, "structured");
    if (kernel_dict) try pairs(&js, v, .kernel_dict, "kernel_dict");
    try js.endObject();
    try w.writeByte('\n');
}

/// `[["id param","value"],...]`: names may repeat, so not an object.
fn pairs(js: *std.json.Stringify, v: *const entry.View, id: entry.FieldId, name: []const u8) Writer.Error!void {
    try js.objectField(name);
    try js.beginArray();
    var it = v.iterate();
    while (it.next()) |f| if (f.id == id) {
        try js.beginArray();
        try js.write(f.name);
        try bytes(js, f.value);
        try js.endArray();
    };
    try js.endArray();
}

/// A string, or for bytes that are not UTF-8 an array of numbers (as journalctl does). What
/// `writeSafe` escapes is written as `\uXXXX`: the same string to a parser, harmless on a terminal.
fn bytes(js: *std.json.Stringify, s: []const u8) Writer.Error!void {
    if (std.unicode.utf8ValidateSlice(s)) {
        try js.beginWriteRaw();
        try js.writer.writeByte('"');
        var plain: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const c = std.unicode.utf8Decode(s[i..][0..len]) catch s[i];
            if (c == '"' or mustEscape(c)) {
                try js.writer.writeAll(s[plain..i]);
                try jsonEscape(js.writer, c);
                plain = i + len;
            }
            i += len;
        }
        try js.writer.writeAll(s[plain..]);
        try js.writer.writeByte('"');
        return js.endWriteRaw();
    }
    try js.beginArray();
    for (s) |c| try js.write(c);
    try js.endArray();
}
