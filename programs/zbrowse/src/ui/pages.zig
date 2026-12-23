//! Pages zbrowse writes itself: the start page, errors, and wrappers for plain text and
//! pictures. Anything taken from the outside is escaped.

const std = @import("std");
const Allocator = std.mem.Allocator;

const style =
    \\<style>:root{color-scheme:light dark}body{font:16px/1.55 system-ui;max-width:38em;margin:12vh auto;padding:0 1.5em;color:light-dark(#26262b,#e6e6ec);background:light-dark(#fff,#1c1b22)}
    \\h1{font-size:1.6em;line-height:1.25;margin:0 0 .6em}p{margin:.7em 0}code{font-size:.95em;overflow-wrap:anywhere}.d{color:light-dark(#6b6b76,#a0a0ad);font-size:.9em}
    \\kbd{font:13px ui-monospace;border:1px solid light-dark(#c9c9d2,#55535f);border-radius:4px;padding:1px 5px}td{padding:.2em 1em .2em 0}a{color:light-dark(#0b57d0,#8ab4f8)}</style>
;

pub fn escape(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    for (s) |c| switch (c) {
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '&' => try w.writeAll("&amp;"),
        '"' => try w.writeAll("&quot;"),
        '\'' => try w.writeAll("&#39;"),
        else => try w.writeByte(c),
    };
}

pub const home = "<!doctype html><meta charset=utf-8><title>zbrowse</title>" ++ style ++
    \\<h1>zbrowse</h1><p>A small web browser. Type an address above and press Return.</p>
    \\<p>It shows pages made of text and pictures. It does not run JavaScript, keep cookies, fill in
    \\forms, download files or remember anything after it closes.</p>
    \\<table><tr><td><kbd>&#8984;L</kbd><td>Address bar<tr><td><kbd>&#8984;[</kbd> <kbd>&#8984;]</kbd><td>Back, forward<tr><td><kbd>&#8984;R</kbd><td>Reload
    \\<tr><td><kbd>&#8984;F</kbd><td>Find in page<tr><td><kbd>&#8984;+</kbd> <kbd>&#8984;&minus;</kbd> <kbd>&#8984;0</kbd><td>Zoom<tr><td><kbd>&#8984;D</kbd><td>Dark or light</table>
;

/// An error page. `try_http` offers the unencrypted address of a site that refused https.
pub fn problem(gpa: Allocator, title: []const u8, why: []const u8, address: []const u8, try_http: ?[]const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("<!doctype html><meta charset=utf-8><title>");
    try escape(w, title);
    try w.writeAll("</title>" ++ style ++ "<h1>");
    try escape(w, title);
    try w.writeAll("</h1><p>");
    try escape(w, why);
    try w.writeAll("</p>");
    if (address.len > 0) {
        try w.writeAll("<p class=d><code>");
        try escape(w, address[0..@min(address.len, 600)]);
        try w.writeAll("</code></p>");
    }
    if (try_http) |u| {
        try w.writeAll("<p><a href=\"");
        try escape(w, u);
        try w.writeAll("\">Try without encryption</a>. Anyone on the way could read or change what you see.</p>");
    }
    return out.toOwnedSlice();
}

/// Plain text, as a page in the reader's own style.
pub fn plain(gpa: Allocator, title: []const u8, text: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("<!doctype html><meta charset=utf-8><title>");
    try escape(w, title);
    try w.writeAll("</title><style>:root{color-scheme:light dark}pre{white-space:pre-wrap;overflow-wrap:break-word;font:13px/1.45 ui-monospace}</style><pre>\n");
    try escape(w, text);
    return out.toOwnedSlice();
}

pub fn picture(gpa: Allocator, address: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("<!doctype html><meta charset=utf-8><title>Picture</title><style>:root{color-scheme:light dark}body{margin:0;text-align:center}img{max-width:100%}</style><img src=\"");
    try escape(w, address);
    try w.writeAll("\">");
    return out.toOwnedSlice();
}

test "nothing from outside is markup" {
    const a = std.testing.allocator;
    const p = try problem(a, "<b>", "\"&", "https://x/<script>", "http://x/'\"");
    defer a.free(p);
    try std.testing.expect(std.mem.indexOf(u8, p, "<script>") == null and std.mem.indexOf(u8, p, "<b>") == null);
    try std.testing.expect(std.mem.indexOf(u8, p, "http://x/&#39;&quot;\"") != null);
}
