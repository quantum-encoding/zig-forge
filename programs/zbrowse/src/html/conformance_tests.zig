//! The parser against the shared browser test data: html5lib-tests for the tokenizer and the
//! web-platform-tests `.dat` files for the tree builder (testdata/README.md).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const dom = @import("dom.zig");
const tk = @import("tokenizer.zig");
const parser = @import("parser.zig");

fn readFile(gpa: Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(8 << 20));
}

// ---- tokenizer ---------------------------------------------------------------------------------

const token_files = [_][]const u8{
    "contentModelFlags", "domjs",               "entities", "escapeFlag", "namedEntities", "numericEntities",
    "pendingSpecChanges", "test1",              "test2",    "test3",      "test4",         "unicodeChars",
    "unicodeCharsProblematic",
};

/// Undo the suite's `doubleEscaped` layer: `\uXXXX` left in the strings. Null when it holds a
/// lone surrogate, which UTF-8 input cannot carry.
fn unescape(arena: Allocator, s: []const u8) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 5 < s.len and s[i + 1] == 'u') {
            const cp = try std.fmt.parseInt(u21, s[i + 2 .. i + 6], 16);
            if (cp >= 0xD800 and cp <= 0xDFFF) return null;
            var b: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(cp, &b);
            try out.appendSlice(arena, b[0..n]);
            i += 6;
        } else {
            try out.append(arena, s[i]);
            i += 1;
        }
    }
    return out.items;
}

/// Tokens in the suite's own JSON shape, adjacent text joined.
fn tokensAsJson(arena: Allocator, input: []const u8, state: tk.State, last_start: []const u8) ![]const u8 {
    var t = tk.Tokenizer.init(arena, testing.allocator, input);
    defer t.deinit();
    t.setTextState(state);
    t.last_start = last_start;
    t.allow_cdata = state == .cdata_section;
    var out: std.Io.Writer.Allocating = .init(arena);
    var w: std.json.Stringify = .{ .writer = &out.writer };
    try w.beginArray();
    var text: std.ArrayList(u8) = .empty;
    while (true) {
        const tok = try t.next();
        if (tok == .chars) {
            try text.appendSlice(arena, tok.chars);
            continue;
        }
        if (text.items.len > 0) {
            try w.beginArray();
            try w.write("Character");
            try w.write(text.items);
            try w.endArray();
            text.clearRetainingCapacity();
        }
        switch (tok) {
            .chars => unreachable,
            .eof => break,
            .doctype => |d| {
                try w.beginArray();
                try w.write("DOCTYPE");
                try w.write(d.name);
                try w.write(d.public_id);
                try w.write(d.system_id);
                try w.write(!d.force_quirks);
                try w.endArray();
            },
            .start_tag => |s| {
                try w.beginArray();
                try w.write("StartTag");
                try w.write(s.name);
                try writeAttrs(&w, s.attrs);
                if (s.self_closing) try w.write(true);
                try w.endArray();
            },
            .end_tag => |s| {
                try w.beginArray();
                try w.write("EndTag");
                try w.write(s.name);
                try w.endArray();
            },
            .comment => |c| {
                try w.beginArray();
                try w.write("Comment");
                try w.write(c);
                try w.endArray();
            },
            .pi => |x| {
                try w.beginArray();
                try w.write("ProcessingInstruction");
                try w.write(x.target);
                try w.write(x.data);
                try w.endArray();
            },
        }
    }
    try w.endArray();
    return out.written();
}

fn writeAttrs(w: *std.json.Stringify, attrs: []const dom.Attr) !void {
    try w.beginObject();
    for (attrs) |a| {
        try w.objectField(a.name);
        try w.write(a.value);
    }
    try w.endObject();
}

fn initialState(name: []const u8) ?tk.State {
    const map = .{
        .{ "Data state", tk.State.data },               .{ "PLAINTEXT state", tk.State.plaintext },
        .{ "RCDATA state", tk.State.rcdata },           .{ "RAWTEXT state", tk.State.rawtext },
        .{ "Script data state", tk.State.script_data }, .{ "CDATA section state", tk.State.cdata_section },
    };
    inline for (map) |m| if (std.mem.eql(u8, m[0], name)) return m[1];
    return null;
}

test "html5lib tokenizer tests" {
    var run: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    for (token_files) |f| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const path = try std.fmt.allocPrint(arena, "testdata/html5lib/tokenizer/{s}.test", .{f});
        const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, try readFile(arena, path), .{});
        for (root.object.get("tests").?.array.items) |case| {
            const o = case.object;
            const double = if (o.get("doubleEscaped")) |v| v.bool else false;
            var input = o.get("input").?.string;
            var want = try std.json.Stringify.valueAlloc(arena, o.get("output").?, .{});
            if (double) {
                input = (try unescape(arena, input)) orelse {
                    skipped += 1;
                    continue;
                };
                // The escapes inside the expected strings are `\\uXXXX` once they are JSON again.
                const single = try std.mem.replaceOwned(u8, arena, want, "\\\\u", "\\u");
                const v = std.json.parseFromSliceLeaky(std.json.Value, arena, single, .{}) catch {
                    skipped += 1;
                    continue;
                };
                want = try std.json.Stringify.valueAlloc(arena, v, .{});
            }
            input = try std.mem.replaceOwned(u8, arena, input, "\r\n", "\n");
            input = try std.mem.replaceOwned(u8, arena, input, "\r", "\n");
            const last = if (o.get("lastStartTag")) |v| v.string else "";
            var states: []const std.json.Value = &.{.{ .string = "Data state" }};
            if (o.get("initialStates")) |v| states = v.array.items;
            for (states) |s| {
                const state = initialState(s.string) orelse return error.UnknownState;
                const got = try tokensAsJson(arena, input, state, last);
                run += 1;
                if (!try sameJson(arena, want, got)) {
                    failed += 1;
                    if (failed <= 20) std.debug.print("{s}: {s} [{s}]\n input {s}\n want  {s}\n got   {s}\n", .{ f, o.get("description").?.string, s.string, input, want, got });
                }
            }
        }
    }
    std.debug.print("html5lib tokenizer: {d} run, {d} failed, {d} skipped (lone surrogates)\n", .{ run, failed, skipped });
    try testing.expectEqual(@as(usize, 0), failed);
    try testing.expect(run > 6500);
}

/// Equal as JSON, with object members in any order.
fn sameJson(arena: Allocator, a: []const u8, b: []const u8) !bool {
    if (std.mem.eql(u8, a, b)) return true;
    const x = try std.json.parseFromSliceLeaky(std.json.Value, arena, a, .{});
    const y = try std.json.parseFromSliceLeaky(std.json.Value, arena, b, .{});
    return sameValue(x, y);
}

fn sameValue(a: std.json.Value, b: std.json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    switch (a) {
        .array => |x| {
            if (x.items.len != b.array.items.len) return false;
            for (x.items, b.array.items) |p, q| if (!sameValue(p, q)) return false;
            return true;
        },
        .object => |x| {
            if (x.count() != b.object.count()) return false;
            var it = x.iterator();
            while (it.next()) |e| if (!sameValue(e.value_ptr.*, b.object.get(e.key_ptr.*) orelse return false)) return false;
            return true;
        },
        .string => |x| return std.mem.eql(u8, x, b.string),
        .bool => |x| return x == b.bool,
        .null => return true,
        else => return false,
    }
}

// ---- tree construction -------------------------------------------------------------------------

const tree_files = [_][]const u8{
    "adoption01",  "adoption02",   "blocks",                              "comments01",
    "doctype01",   "domjs-unsafe", "entities01",                          "entities02",
    "foreign-fragment", "html5test-com", "inbody01",                      "isindex",
    "main-element", "math",        "menuitem-element",                    "namespace-sensitivity",
    "noscript01",  "pending-spec-changes-plain-text-unsafe", "pending-spec-changes", "plain-text-unsafe",
    "processing-instructions", "quirks01", "ruby",                        "scriptdata01",
    "search-element", "svg",       "tables01",                            "template",
    "tests1",      "tests10",      "tests11",                             "tests12",
    "tests14",     "tests15",      "tests16",                             "tests17",
    "tests18",     "tests19",      "tests2",                              "tests20",
    "tests21",     "tests22",      "tests23",                             "tests24",
    "tests25",     "tests26",      "tests3",                              "tests4",
    "tests5",      "tests6",       "tests7",                              "tests8",
    "tests9",      "tests_innerHTML_1", "tricky01",                       "void-in-phrasing",
    "webkit01",    "webkit02",
};

const TreeCase = struct {
    data: []const u8 = "",
    document: []const u8 = "",
    context: ?[]const u8 = null,
    script_on: bool = false,
    script_off: bool = false,
};

/// Split a `.dat` file into its cases.
const Cases = struct {
    rest: []const u8,

    fn next(c: *Cases) ?TreeCase {
        if (!std.mem.startsWith(u8, c.rest, "#data\n")) return null;
        const stop = std.mem.indexOf(u8, c.rest, "\n\n#data\n") orelse c.rest.len;
        // A case may carry a `#description` ahead of its data.
        const end = @min(stop, std.mem.indexOf(u8, c.rest, "\n\n#description\n") orelse stop);
        const body = c.rest[0..end];
        c.rest = if (std.mem.indexOfPos(u8, c.rest, end, "\n#data\n")) |i| c.rest[i + 1 ..] else "";
        var out: TreeCase = .{};
        const data_end = std.mem.indexOf(u8, body, "\n#errors\n") orelse return out;
        out.data = if (data_end < 6) "" else body[6..data_end];
        const doc_at = std.mem.indexOf(u8, body, "\n#document\n") orelse return out;
        out.document = std.mem.trimEnd(u8, body[doc_at + 11 ..], "\n");
        const head = body[data_end..doc_at];
        out.script_on = std.mem.indexOf(u8, head, "\n#script-on") != null;
        out.script_off = std.mem.indexOf(u8, head, "\n#script-off") != null;
        if (std.mem.indexOf(u8, head, "\n#document-fragment\n")) |i| {
            const line = head[i + 20 ..];
            out.context = line[0 .. std.mem.indexOfScalar(u8, line, '\n') orelse line.len];
        }
        return out;
    }
};

fn dump(w: *std.Io.Writer, d: *const dom.Document, top: dom.NodeId, depth: usize) !void {
    var id = d.get(top).first;
    while (id != dom.none) : (id = d.get(id).next) {
        const n = d.get(id);
        try indent(w, depth);
        switch (n.kind) {
            .doctype => {
                try w.print("<!DOCTYPE {s}", .{n.data});
                if (n.extra.len > 0 or n.extra2.len > 0) try w.print(" \"{s}\" \"{s}\"", .{ n.extra, n.extra2 });
                try w.writeAll(">\n");
            },
            .comment => try w.print("<!-- {s} -->\n", .{n.data}),
            .pi => try w.print("<?{s} {s}?>\n", .{ n.data, n.extra }),
            .text => try w.print("\"{s}\"\n", .{n.data}),
            .element => {
                try w.print("<{s}{s}>\n", .{ switch (n.ns) {
                    .html => "",
                    .svg => "svg ",
                    .math => "math ",
                    .other => unreachable,
                }, n.data });
                const attrs = try testing.allocator.dupe(dom.Attr, n.attrs);
                defer testing.allocator.free(attrs);
                std.mem.sort(dom.Attr, attrs, {}, attrLess);
                for (attrs) |a| {
                    try indent(w, depth + 1);
                    try w.print("{s}{s}=\"{s}\"\n", .{ attrPrefix(a.ns), a.name, a.value });
                }
                if (n.content != dom.none) {
                    try indent(w, depth + 1);
                    try w.writeAll("content\n");
                    try dump(w, d, n.content, depth + 2);
                }
                try dump(w, d, id, depth + 1);
            },
            .document, .fragment, .free => unreachable,
        }
    }
}

fn attrLess(_: void, a: dom.Attr, b: dom.Attr) bool {
    // The suite sorts by the name as printed, prefix and space included.
    var x: [128]u8 = undefined;
    var y: [128]u8 = undefined;
    return std.mem.lessThan(u8, shownName(&x, a), shownName(&y, b));
}

fn attrPrefix(ns: dom.AttrNs) []const u8 {
    return switch (ns) {
        .none => "",
        .xlink => "xlink ",
        .xml => "xml ",
        .xmlns => "xmlns ",
        _ => unreachable,
    };
}

fn shownName(buf: []u8, a: dom.Attr) []const u8 {
    return std.fmt.bufPrint(buf, "{s}{s}", .{ attrPrefix(a.ns), a.name }) catch a.name;
}

fn indent(w: *std.Io.Writer, depth: usize) !void {
    try w.writeAll("| ");
    try w.splatByteAll(' ', depth * 2);
}

test "web-platform-tests tree construction tests" {
    var run: usize = 0;
    var failed: usize = 0;
    var skipped: usize = 0;
    for (tree_files) |f| {
        var file_arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer file_arena.deinit();
        const path = try std.fmt.allocPrint(file_arena.allocator(), "testdata/wpt-html/{s}.dat", .{f});
        var cases: Cases = .{ .rest = try readFile(file_arena.allocator(), path) };
        while (cases.next()) |c| {
            // `selectedcontent` mirrors the chosen option, which happens after tree building.
            if (std.mem.indexOf(u8, c.data, "<selectedcontent></button>") != null) {
                skipped += 1;
                continue;
            }
            // A case that names neither holds with scripting on and off.
            for ([_]bool{ false, true }) |scripting| {
                if (if (scripting) c.script_off else c.script_on) continue;
                var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var ctx: ?parser.Context = null;
                if (c.context) |x| ctx = if (std.mem.startsWith(u8, x, "svg "))
                    .{ .ns = .svg, .name = x[4..] }
                else if (std.mem.startsWith(u8, x, "math "))
                    .{ .ns = .math, .name = x[5..] }
                else
                    .{ .name = x };
                var input = try std.mem.replaceOwned(u8, arena, c.data, "\r\n", "\n");
                input = try std.mem.replaceOwned(u8, arena, input, "\r", "\n");
                const doc = try parser.parse(arena, testing.allocator, input, .{ .context = ctx, .scripting = scripting });
                var out: std.Io.Writer.Allocating = .init(arena);
                const top = if (ctx != null) doc.get(dom.Document.root).first else dom.Document.root;
                try dump(&out.writer, &doc, top, 0);
                run += 1;
                const got = std.mem.trimEnd(u8, out.written(), "\n");
                if (!std.mem.eql(u8, got, c.document)) {
                    failed += 1;
                    if (failed <= 12) std.debug.print("---- {s}, scripting {}\n{s}\nwant\n{s}\ngot\n{s}\n", .{ f, scripting, c.data, c.document, got });
                }
            }
        }
    }
    std.debug.print("WPT tree construction: {d} run, {d} failed, {d} skipped (selectedcontent mirroring)\n", .{ run, failed, skipped });
    try testing.expectEqual(@as(usize, 0), failed);
    try testing.expect(run > 3870);
}

test "nesting is capped, however deep the markup" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    inline for (.{ "<div>", "<b>", "<table><tr><td>", "<ul><li>", "<template>", "<svg><g>", "<select><option>", "<a><p>" }) |piece| {
        const n = 20_000;
        const input = try arena.alloc(u8, piece.len * n);
        for (0..n) |i| @memcpy(input[i * piece.len ..][0..piece.len], piece);
        const doc = try parser.parse(arena, testing.allocator, input, .{});
        var max: usize = 0;
        for (doc.nodes.items) |x| {
            var depth: usize = 0;
            var up = x.parent;
            while (up != dom.none and depth < 5000) : (depth += 1) up = doc.get(up).parent;
            max = @max(max, depth);
        }
        try testing.expect(max < 5000);
    }
}

test "the node limit ends parsing without an error" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const doc = try parser.parse(arena_state.allocator(), testing.allocator, "<p>a<p>b<p>c<p>d<p>e", .{ .max_nodes = 9 });
    try testing.expectEqual(@as(usize, 9), doc.nodes.items.len);
}
