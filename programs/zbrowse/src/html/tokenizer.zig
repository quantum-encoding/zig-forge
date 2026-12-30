//! The WHATWG HTML tokenizer (§13.2.5): a state machine over UTF-8 with line endings already
//! normalised to LF. Text comes out in runs, not single characters. Parse errors are not
//! reported; what a browser does about each of them is.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("dom.zig");
const entities = @import("entities.zig");
const Attr = dom.Attr;

pub const Doctype = struct {
    name: ?[]const u8 = null,
    public_id: ?[]const u8 = null,
    system_id: ?[]const u8 = null,
    force_quirks: bool = false,
};

pub const TagToken = struct {
    name: []const u8,
    tag: dom.Tag = .other,
    attrs: []Attr = &.{},
    self_closing: bool = false,
    /// Where the tag starts in the input.
    pos: u32 = dom.no_pos,
    /// An attribute given twice; the second was dropped.
    repeated: ?[]const u8 = null,

    pub fn attr(t: *const TagToken, name: []const u8) ?[]const u8 {
        for (t.attrs) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
        return null;
    }
};

pub const Token = union(enum) {
    doctype: Doctype,
    start_tag: TagToken,
    end_tag: TagToken,
    comment: []const u8,
    pi: struct { target: []const u8, data: []const u8 },
    /// Text, valid until the next call. May hold U+0000 from the data state.
    chars: []const u8,
    eof,
};

pub const State = enum {
    data,
    rcdata,
    rawtext,
    script_data,
    plaintext,
    tag_open,
    end_tag_open,
    tag_name,
    text_less_than,
    text_end_tag_open,
    text_end_tag_name,
    script_escape_start,
    script_escape_start_dash,
    script_escaped,
    script_escaped_dash,
    script_escaped_dash_dash,
    script_escaped_less_than,
    script_double_escape_start,
    script_double_escaped,
    script_double_escaped_dash,
    script_double_escaped_dash_dash,
    script_double_escaped_less_than,
    script_double_escape_end,
    before_attr_name,
    attr_name,
    after_attr_name,
    before_attr_value,
    attr_value_double,
    attr_value_single,
    attr_value_unquoted,
    after_attr_value_quoted,
    self_closing_start_tag,
    bogus_comment,
    markup_declaration_open,
    comment_start,
    comment_start_dash,
    comment,
    comment_less_than,
    comment_less_than_bang,
    comment_less_than_bang_dash,
    comment_less_than_bang_dash_dash,
    comment_end_dash,
    comment_end,
    comment_end_bang,
    doctype,
    before_doctype_name,
    doctype_name,
    after_doctype_name,
    after_doctype_public_keyword,
    before_doctype_public_id,
    doctype_public_id_double,
    doctype_public_id_single,
    after_doctype_public_id,
    between_doctype_ids,
    after_doctype_system_keyword,
    before_doctype_system_id,
    doctype_system_id_double,
    doctype_system_id_single,
    after_doctype_system_id,
    bogus_doctype,
    cdata_section,
    cdata_section_bracket,
    cdata_section_end,
    pi_open,
    pi_target,
    after_pi_target,
    pi_data,
    pi_questionable,
};

pub const limits = struct {
    /// Attributes kept on one tag; later ones are dropped.
    pub const max_attrs = 512;
    /// Text is handed over in runs of about this size at most.
    pub const text_run = 64 * 1024;
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\t' or c == 0x0C or c == '\r';
}

pub const Tokenizer = struct {
    arena: Allocator,
    /// Scratch buffers, reused from token to token.
    gpa: Allocator,
    input: []const u8,
    i: usize = 0,
    /// Where `input` starts in the source, which moves when a script writes into it.
    base: i64 = 0,
    state: State = .data,
    /// The state text returns to: data, rcdata, rawtext or script_data.
    text_state: State = .data,
    /// Set by the tree builder while the adjusted current node is not an HTML element.
    allow_cdata: bool = false,
    /// Name of the last start tag, which an end tag must match in rcdata, rawtext and script.
    last_start: []const u8 = "",

    text: std.ArrayList(u8) = .empty,
    /// How much of `text` the previous call returned.
    text_given: bool = false,
    pending: ?Token = null,

    /// The name, comment or value being built.
    buf: std.ArrayList(u8) = .empty,
    /// The spec's temporary buffer.
    tmp: std.ArrayList(u8) = .empty,
    attrs: std.ArrayList(Attr) = .empty,
    attr_name: []const u8 = "",
    attr_drop: bool = false,
    tag: TagToken = .{ .name = "" },
    is_end: bool = false,
    /// Position of the last `<` in text.
    lt: usize = 0,
    dt: Doctype = .{},
    pi_target: []const u8 = "",
    done: bool = false,
    /// `input` when it is our own.
    spliced: ?[]u8 = null,

    pub fn init(arena: Allocator, gpa: Allocator, input: []const u8) Tokenizer {
        return .{ .arena = arena, .gpa = gpa, .input = input };
    }

    pub fn deinit(t: *Tokenizer) void {
        t.text.deinit(t.gpa);
        t.buf.deinit(t.gpa);
        t.tmp.deinit(t.gpa);
        t.attrs.deinit(t.gpa);
        if (t.spliced) |b| t.gpa.free(b);
        t.* = undefined;
    }

    /// Switch to one of the text states (data, rcdata, rawtext, script_data, plaintext).
    pub fn setTextState(t: *Tokenizer, s: State) void {
        t.state = s;
        t.text_state = s;
    }

    /// Go on with `text`, then with what is left. Only between tokens; `text` has LF line ends.
    pub fn splice(t: *Tokenizer, text: []const u8) Allocator.Error!void {
        const rest = t.input[t.i..];
        const buf = try t.gpa.alloc(u8, text.len + rest.len);
        @memcpy(buf[0..text.len], text);
        @memcpy(buf[text.len..], rest);
        t.base += @as(i64, @intCast(t.i)) - @as(i64, @intCast(text.len));
        if (t.spliced) |b| t.gpa.free(b);
        t.spliced = buf;
        t.input = buf;
        t.i = 0;
    }

    pub fn next(t: *Tokenizer) Allocator.Error!Token {
        if (t.text_given) {
            t.text.clearRetainingCapacity();
            t.text_given = false;
        }
        while (t.pending == null and t.text.items.len < limits.text_run) try t.step();
        if (t.text.items.len > 0) {
            t.text_given = true;
            return .{ .chars = t.text.items };
        }
        const tok = t.pending.?;
        if (tok != .eof) t.pending = null;
        return tok;
    }

    // ---- input and output ------------------------------------------------------------------

    fn peek(t: *const Tokenizer) ?u8 {
        return if (t.i < t.input.len) t.input[t.i] else null;
    }

    fn take(t: *Tokenizer) ?u8 {
        if (t.i >= t.input.len) return null;
        t.i += 1;
        return t.input[t.i - 1];
    }

    fn startsWith(t: *const Tokenizer, s: []const u8) bool {
        return std.mem.startsWith(u8, t.input[t.i..], s);
    }

    fn startsWithIgnoreCase(t: *const Tokenizer, s: []const u8) bool {
        return std.ascii.startsWithIgnoreCase(t.input[t.i..], s);
    }

    fn emitText(t: *Tokenizer, s: []const u8) !void {
        try t.text.appendSlice(t.gpa, s);
    }

    fn emitByte(t: *Tokenizer, c: u8) !void {
        try t.text.append(t.gpa, c);
    }

    fn emitEof(t: *Tokenizer) void {
        t.pending = .eof;
    }

    fn bufByte(t: *Tokenizer, c: u8) !void {
        if (c == 0) try t.buf.appendSlice(t.gpa, "\u{FFFD}") else try t.buf.append(t.gpa, c);
    }

    fn keep(t: *Tokenizer, s: []const u8) ![]const u8 {
        return t.arena.dupe(u8, s);
    }

    /// Append input up to the first byte in `stops`, unchanged, to `list`.
    fn copyUntil(t: *Tokenizer, list: *std.ArrayList(u8), comptime stops: []const u8) !void {
        const rest = t.input[t.i..];
        const n = std.mem.indexOfAny(u8, rest, stops) orelse rest.len;
        try list.appendSlice(t.gpa, rest[0..n]);
        t.i += n;
    }

    fn startTag(t: *Tokenizer, is_end: bool) void {
        t.is_end = is_end;
        t.tag = .{ .name = "", .pos = @intCast(std.math.clamp(t.base + @as(i64, @intCast(t.lt)), 0, dom.no_pos - 1)) };
        t.buf.clearRetainingCapacity();
        t.attrs.clearRetainingCapacity();
        t.attr_name = "";
        t.attr_drop = true;
    }

    fn finishTagName(t: *Tokenizer) !void {
        t.tag.tag = dom.Tag.of(t.buf.items);
        t.tag.name = if (t.tag.tag != .other) @tagName(t.tag.tag) else try t.keep(t.buf.items);
        t.buf.clearRetainingCapacity();
    }

    fn startAttr(t: *Tokenizer) !void {
        try t.finishAttr();
        t.buf.clearRetainingCapacity();
        t.attr_drop = false;
    }

    fn finishAttrName(t: *Tokenizer) !void {
        t.attr_name = "";
        for (t.attrs.items) |a| if (std.mem.eql(u8, a.name, t.buf.items)) {
            t.attr_drop = true;
            t.tag.repeated = a.name;
        };
        if (t.attrs.items.len >= limits.max_attrs) t.attr_drop = true;
        if (!t.attr_drop) t.attr_name = try t.keep(t.buf.items);
        t.buf.clearRetainingCapacity();
    }

    /// Add the attribute being built, if there is one, to the tag.
    fn finishAttr(t: *Tokenizer) !void {
        if (!t.attr_drop) try t.attrs.append(t.gpa, .{ .name = t.attr_name, .value = try t.keep(t.buf.items) });
        t.attr_drop = true;
    }

    fn emitTag(t: *Tokenizer) !void {
        try t.finishAttr();
        t.tag.attrs = try t.arena.dupe(Attr, t.attrs.items);
        if (t.is_end) {
            t.pending = .{ .end_tag = t.tag };
        } else {
            t.last_start = t.tag.name;
            t.pending = .{ .start_tag = t.tag };
        }
        t.state = .data;
        t.text_state = .data;
    }

    fn emitComment(t: *Tokenizer) !void {
        t.pending = .{ .comment = try t.keep(t.buf.items) };
        t.state = .data;
    }

    fn emitDoctype(t: *Tokenizer) void {
        t.pending = .{ .doctype = t.dt };
        t.state = .data;
    }

    fn emitPi(t: *Tokenizer) !void {
        t.pending = .{ .pi = .{ .target = t.pi_target, .data = try t.keep(t.buf.items) } };
        t.state = .data;
    }

    fn quirksDoctype(t: *Tokenizer, s: State) void {
        t.dt.force_quirks = true;
        t.state = s;
    }

    // ---- character references --------------------------------------------------------------

    /// Consume a character reference, the `&` already taken, and append what it stands for.
    fn charRef(t: *Tokenizer, out: *std.ArrayList(u8), in_attr: bool) !void {
        const start = t.i;
        const c = t.peek() orelse return out.append(t.gpa, '&');
        if (c == '#') {
            t.i += 1;
            var hex = false;
            if (t.peek()) |x| if (x == 'x' or x == 'X') {
                hex = true;
                t.i += 1;
            };
            var code: u32 = 0;
            const digits = t.i;
            while (t.peek()) |d| : (t.i += 1) {
                const v = std.fmt.charToDigit(d, if (hex) 16 else 10) catch break;
                code = @min(code * @as(u32, if (hex) 16 else 10) + v, 0x110000);
            }
            if (t.i == digits) {
                t.i = start;
                return out.append(t.gpa, '&');
            }
            if (t.peek() == ';') t.i += 1;
            return appendCp(out, t.gpa, entities.numeric(code));
        }
        if (std.ascii.isAlphanumeric(c)) {
            if (entities.longestMatch(t.input[t.i..])) |e| {
                const end = t.i + e.name.len;
                const semi = e.name[e.name.len - 1] == ';';
                if (in_attr and !semi and end < t.input.len and
                    (t.input[end] == '=' or std.ascii.isAlphanumeric(t.input[end])))
                {
                    // Left as written: `?a=1&copy=2` is a query string, not a copyright sign.
                    try out.append(t.gpa, '&');
                    try out.appendSlice(t.gpa, e.name);
                    t.i = end;
                    return;
                }
                t.i = end;
                try appendCp(out, t.gpa, e.a);
                if (e.b != 0) try appendCp(out, t.gpa, e.b);
                return;
            }
        }
        return out.append(t.gpa, '&');
    }

    fn appendCp(out: *std.ArrayList(u8), gpa: Allocator, cp: u21) !void {
        var b: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &b) catch return; // never: tables and `numeric` hold scalar values only
        try out.appendSlice(gpa, b[0..n]);
    }

    // ---- the state machine -----------------------------------------------------------------

    fn step(t: *Tokenizer) Allocator.Error!void {
        switch (t.state) {
            .data => {
                try t.copyUntil(&t.text, "<&");
                switch (t.take() orelse return t.emitEof()) {
                    '&' => try t.charRef(&t.text, false),
                    else => {
                        t.lt = t.i - 1;
                        t.state = .tag_open;
                    },
                }
            },
            .rcdata => {
                try t.copyUntil(&t.text, "<&\x00");
                switch (t.take() orelse return t.emitEof()) {
                    '&' => try t.charRef(&t.text, false),
                    '<' => {
                        t.lt = t.i - 1;
                        t.state = .text_less_than;
                    },
                    else => try t.emitText("\u{FFFD}"),
                }
            },
            .rawtext, .script_data => {
                try t.copyUntil(&t.text, "<\x00");
                switch (t.take() orelse return t.emitEof()) {
                    '<' => {
                        t.lt = t.i - 1;
                        t.state = .text_less_than;
                    },
                    else => try t.emitText("\u{FFFD}"),
                }
            },
            .plaintext => {
                try t.copyUntil(&t.text, "\x00");
                _ = t.take() orelse return t.emitEof();
                try t.emitText("\u{FFFD}");
            },

            .tag_open => {
                const c = t.peek() orelse {
                    try t.emitByte('<');
                    return t.emitEof();
                };
                if (c == '!') {
                    t.i += 1;
                    t.state = .markup_declaration_open;
                } else if (c == '/') {
                    t.i += 1;
                    t.state = .end_tag_open;
                } else if (std.ascii.isAlphabetic(c)) {
                    t.startTag(false);
                    t.state = .tag_name;
                } else if (c == '?') {
                    t.i += 1;
                    t.tmp.clearRetainingCapacity();
                    t.state = .pi_open;
                } else {
                    try t.emitByte('<');
                    t.state = .data;
                }
            },
            .end_tag_open => {
                const c = t.peek() orelse {
                    try t.emitText("</");
                    return t.emitEof();
                };
                if (std.ascii.isAlphabetic(c)) {
                    t.startTag(true);
                    t.state = .tag_name;
                } else if (c == '>') {
                    t.i += 1;
                    t.state = .data;
                } else {
                    t.buf.clearRetainingCapacity();
                    t.state = .bogus_comment;
                }
            },
            .tag_name => {
                const c = t.take() orelse return t.emitEof();
                switch (c) {
                    '\t', '\n', 0x0C, ' ' => {
                        try t.finishTagName();
                        t.state = .before_attr_name;
                    },
                    '/' => {
                        try t.finishTagName();
                        t.state = .self_closing_start_tag;
                    },
                    '>' => {
                        try t.finishTagName();
                        try t.emitTag();
                    },
                    else => try t.bufByte(std.ascii.toLower(c)),
                }
            },

            // rcdata, rawtext and script_data share these three states; `text_state` says which.
            .text_less_than => {
                const c = t.peek();
                if (c == '/') {
                    t.i += 1;
                    t.tmp.clearRetainingCapacity();
                    t.state = .text_end_tag_open;
                } else if (c == '!' and t.text_state == .script_data) {
                    t.i += 1;
                    try t.emitText("<!");
                    t.state = .script_escape_start;
                } else {
                    try t.emitByte('<');
                    t.state = t.text_state;
                }
            },
            .text_end_tag_open => {
                if (t.peek()) |c| if (std.ascii.isAlphabetic(c)) {
                    t.startTag(true);
                    t.state = .text_end_tag_name;
                    return;
                };
                try t.emitText("</");
                t.state = t.text_state;
            },
            .text_end_tag_name => {
                const c = t.peek();
                if (c) |x| {
                    if (std.ascii.isAlphabetic(x)) {
                        t.i += 1;
                        try t.buf.append(t.gpa, std.ascii.toLower(x));
                        try t.tmp.append(t.gpa, x);
                        return;
                    }
                    if ((isSpace(x) or x == '/' or x == '>') and std.mem.eql(u8, t.buf.items, t.last_start)) {
                        t.i += 1;
                        try t.finishTagName();
                        switch (x) {
                            '/' => t.state = .self_closing_start_tag,
                            '>' => try t.emitTag(),
                            else => t.state = .before_attr_name,
                        }
                        return;
                    }
                }
                try t.emitText("</");
                try t.emitText(t.tmp.items);
                t.state = t.text_state;
            },

            .script_escape_start => t.state = if (try t.dash()) .script_escape_start_dash else .script_data,
            .script_escape_start_dash => t.state = if (try t.dash()) .script_escaped_dash_dash else .script_data,
            .script_escaped, .script_escaped_dash, .script_escaped_dash_dash => {
                t.text_state = .script_escaped;
                const c = t.take() orelse return t.emitEof();
                switch (c) {
                    '-' => {
                        try t.emitByte('-');
                        t.state = if (t.state == .script_escaped) .script_escaped_dash else .script_escaped_dash_dash;
                    },
                    '<' => t.state = .script_escaped_less_than,
                    '>' => {
                        try t.emitByte('>');
                        t.setAfterDashes(.script_escaped);
                    },
                    0 => {
                        try t.emitText("\u{FFFD}");
                        t.state = .script_escaped;
                    },
                    else => {
                        try t.emitByte(c);
                        t.state = .script_escaped;
                    },
                }
            },
            .script_escaped_less_than => {
                const c = t.peek() orelse 0;
                if (c == '/') {
                    t.i += 1;
                    t.tmp.clearRetainingCapacity();
                    t.state = .text_end_tag_open;
                } else if (std.ascii.isAlphabetic(c)) {
                    t.tmp.clearRetainingCapacity();
                    try t.emitByte('<');
                    t.state = .script_double_escape_start;
                } else {
                    try t.emitByte('<');
                    t.state = .script_escaped;
                }
            },
            .script_double_escape_start, .script_double_escape_end => {
                const starting = t.state == .script_double_escape_start;
                const c = t.peek() orelse 0;
                if (isSpace(c) or c == '/' or c == '>') {
                    t.i += 1;
                    try t.emitByte(c);
                    const is_script = std.mem.eql(u8, t.tmp.items, "script");
                    t.state = if (is_script == starting) .script_double_escaped else .script_escaped;
                } else if (std.ascii.isAlphabetic(c)) {
                    t.i += 1;
                    try t.tmp.append(t.gpa, std.ascii.toLower(c));
                    try t.emitByte(c);
                } else {
                    t.state = if (starting) .script_escaped else .script_double_escaped;
                }
            },
            .script_double_escaped, .script_double_escaped_dash, .script_double_escaped_dash_dash => {
                const c = t.take() orelse return t.emitEof();
                switch (c) {
                    '-' => {
                        try t.emitByte('-');
                        t.state = if (t.state == .script_double_escaped) .script_double_escaped_dash else .script_double_escaped_dash_dash;
                    },
                    '<' => {
                        try t.emitByte('<');
                        t.state = .script_double_escaped_less_than;
                    },
                    '>' => {
                        try t.emitByte('>');
                        t.setAfterDashes(.script_double_escaped);
                    },
                    0 => {
                        try t.emitText("\u{FFFD}");
                        t.state = .script_double_escaped;
                    },
                    else => {
                        try t.emitByte(c);
                        t.state = .script_double_escaped;
                    },
                }
            },
            .script_double_escaped_less_than => {
                if (t.peek() == '/') {
                    t.i += 1;
                    t.tmp.clearRetainingCapacity();
                    try t.emitByte('/');
                    t.state = .script_double_escape_end;
                } else t.state = .script_double_escaped;
            },

            .before_attr_name => {
                const c = t.peek() orelse {
                    t.state = .after_attr_name;
                    return;
                };
                switch (c) {
                    '\t', '\n', 0x0C, ' ' => t.i += 1,
                    '/', '>' => t.state = .after_attr_name,
                    '=' => {
                        t.i += 1;
                        try t.startAttr();
                        try t.buf.append(t.gpa, '=');
                        t.state = .attr_name;
                    },
                    else => {
                        try t.startAttr();
                        t.state = .attr_name;
                    },
                }
            },
            .attr_name => {
                const c = t.peek() orelse {
                    try t.finishAttrName();
                    t.state = .after_attr_name;
                    return;
                };
                switch (c) {
                    '\t', '\n', 0x0C, ' ', '/', '>' => {
                        try t.finishAttrName();
                        t.state = .after_attr_name;
                    },
                    '=' => {
                        t.i += 1;
                        try t.finishAttrName();
                        t.state = .before_attr_value;
                    },
                    else => {
                        t.i += 1;
                        try t.bufByte(std.ascii.toLower(c));
                    },
                }
            },
            .after_attr_name => {
                const c = t.peek() orelse return t.emitEof();
                switch (c) {
                    '\t', '\n', 0x0C, ' ' => t.i += 1,
                    '/' => {
                        t.i += 1;
                        t.state = .self_closing_start_tag;
                    },
                    '=' => {
                        t.i += 1;
                        t.state = .before_attr_value;
                    },
                    '>' => {
                        t.i += 1;
                        try t.emitTag();
                    },
                    else => {
                        try t.startAttr();
                        t.state = .attr_name;
                    },
                }
            },
            .before_attr_value => switch (t.peek() orelse 0) {
                '\t', '\n', 0x0C, ' ' => t.i += 1,
                '"' => {
                    t.i += 1;
                    t.state = .attr_value_double;
                },
                '\'' => {
                    t.i += 1;
                    t.state = .attr_value_single;
                },
                '>' => {
                    t.i += 1;
                    try t.emitTag();
                },
                else => t.state = .attr_value_unquoted,
            },
            .attr_value_double, .attr_value_single => {
                const quote: u8 = if (t.state == .attr_value_double) '"' else '\'';
                if (quote == '"') try t.copyUntil(&t.buf, "\"&\x00") else try t.copyUntil(&t.buf, "'&\x00");
                const c = t.take() orelse return t.emitEof();
                switch (c) {
                    '&' => try t.charRef(&t.buf, true),
                    0 => try t.bufByte(0),
                    else => t.state = .after_attr_value_quoted,
                }
            },
            .attr_value_unquoted => {
                const c = t.take() orelse return t.emitEof();
                switch (c) {
                    '\t', '\n', 0x0C, ' ' => t.state = .before_attr_name,
                    '&' => try t.charRef(&t.buf, true),
                    '>' => try t.emitTag(),
                    else => try t.bufByte(c),
                }
            },
            .after_attr_value_quoted => {
                const c = t.peek() orelse return t.emitEof();
                switch (c) {
                    '\t', '\n', 0x0C, ' ' => {
                        t.i += 1;
                        t.state = .before_attr_name;
                    },
                    '/' => {
                        t.i += 1;
                        t.state = .self_closing_start_tag;
                    },
                    '>' => {
                        t.i += 1;
                        try t.emitTag();
                    },
                    else => t.state = .before_attr_name,
                }
            },
            .self_closing_start_tag => {
                const c = t.peek() orelse return t.emitEof();
                if (c == '>') {
                    t.i += 1;
                    t.tag.self_closing = true;
                    try t.emitTag();
                } else t.state = .before_attr_name;
            },

            .bogus_comment => {
                try t.copyUntil(&t.buf, ">\x00");
                switch (t.take() orelse {
                    try t.emitComment();
                    return;
                }) {
                    '>' => try t.emitComment(),
                    else => try t.bufByte(0),
                }
            },
            .markup_declaration_open => {
                t.buf.clearRetainingCapacity();
                if (t.startsWith("--")) {
                    t.i += 2;
                    t.state = .comment_start;
                } else if (t.startsWithIgnoreCase("doctype")) {
                    t.i += 7;
                    t.state = .doctype;
                } else if (t.startsWith("[CDATA[")) {
                    t.i += 7;
                    if (t.allow_cdata) {
                        t.state = .cdata_section;
                    } else {
                        try t.buf.appendSlice(t.gpa, "[CDATA[");
                        t.state = .bogus_comment;
                    }
                } else t.state = .bogus_comment;
            },

            .comment_start => switch (t.peek() orelse 0) {
                '-' => {
                    t.i += 1;
                    t.state = .comment_start_dash;
                },
                '>' => {
                    t.i += 1;
                    try t.emitComment();
                },
                else => t.state = .comment,
            },
            .comment_start_dash => {
                const c = t.peek() orelse return t.emitComment();
                switch (c) {
                    '-' => {
                        t.i += 1;
                        t.state = .comment_end;
                    },
                    '>' => {
                        t.i += 1;
                        try t.emitComment();
                    },
                    else => {
                        try t.buf.append(t.gpa, '-');
                        t.state = .comment;
                    },
                }
            },
            .comment => {
                try t.copyUntil(&t.buf, "<-\x00");
                switch (t.take() orelse return t.emitComment()) {
                    '<' => {
                        try t.buf.append(t.gpa, '<');
                        t.state = .comment_less_than;
                    },
                    '-' => t.state = .comment_end_dash,
                    else => try t.bufByte(0),
                }
            },
            .comment_less_than => switch (t.peek() orelse 0) {
                '!' => {
                    t.i += 1;
                    try t.buf.append(t.gpa, '!');
                    t.state = .comment_less_than_bang;
                },
                '<' => {
                    t.i += 1;
                    try t.buf.append(t.gpa, '<');
                },
                else => t.state = .comment,
            },
            .comment_less_than_bang => t.state = if (t.skip('-')) .comment_less_than_bang_dash else .comment,
            .comment_less_than_bang_dash => t.state = if (t.skip('-')) .comment_less_than_bang_dash_dash else .comment_end_dash,
            .comment_less_than_bang_dash_dash => t.state = .comment_end,
            .comment_end_dash => {
                const c = t.peek() orelse return t.emitComment();
                if (c == '-') {
                    t.i += 1;
                    t.state = .comment_end;
                } else {
                    try t.buf.append(t.gpa, '-');
                    t.state = .comment;
                }
            },
            .comment_end => {
                const c = t.peek() orelse return t.emitComment();
                switch (c) {
                    '>' => {
                        t.i += 1;
                        try t.emitComment();
                    },
                    '!' => {
                        t.i += 1;
                        t.state = .comment_end_bang;
                    },
                    '-' => {
                        t.i += 1;
                        try t.buf.append(t.gpa, '-');
                    },
                    else => {
                        try t.buf.appendSlice(t.gpa, "--");
                        t.state = .comment;
                    },
                }
            },
            .comment_end_bang => {
                const c = t.peek() orelse return t.emitComment();
                switch (c) {
                    '-' => {
                        t.i += 1;
                        try t.buf.appendSlice(t.gpa, "--!");
                        t.state = .comment_end_dash;
                    },
                    '>' => {
                        t.i += 1;
                        try t.emitComment();
                    },
                    else => {
                        try t.buf.appendSlice(t.gpa, "--!");
                        t.state = .comment;
                    },
                }
            },

            .doctype => {
                t.dt = .{};
                const c = t.peek() orelse return t.doctypeEof();
                if (isSpace(c)) t.i += 1;
                t.state = .before_doctype_name;
            },
            .before_doctype_name => {
                const c = t.peek() orelse return t.doctypeEof();
                if (isSpace(c)) {
                    t.i += 1;
                } else if (c == '>') {
                    t.i += 1;
                    t.dt.force_quirks = true;
                    t.emitDoctype();
                } else {
                    t.buf.clearRetainingCapacity();
                    t.state = .doctype_name;
                }
            },
            .doctype_name => {
                const c = t.take();
                if (c == null or isSpace(c.?) or c.? == '>') {
                    t.dt.name = try t.keep(t.buf.items);
                    if (c == null) return t.doctypeEof();
                    if (c.? == '>') t.emitDoctype() else t.state = .after_doctype_name;
                } else try t.bufByte(std.ascii.toLower(c.?));
            },
            .after_doctype_name => {
                const c = t.peek() orelse return t.doctypeEof();
                if (isSpace(c)) {
                    t.i += 1;
                } else if (c == '>') {
                    t.i += 1;
                    t.emitDoctype();
                } else if (t.startsWithIgnoreCase("public")) {
                    t.i += 6;
                    t.state = .after_doctype_public_keyword;
                } else if (t.startsWithIgnoreCase("system")) {
                    t.i += 6;
                    t.state = .after_doctype_system_keyword;
                } else t.quirksDoctype(.bogus_doctype);
            },
            .after_doctype_public_keyword, .before_doctype_public_id => try t.doctypeQuote(.before_doctype_public_id, .doctype_public_id_double, .doctype_public_id_single),
            .after_doctype_system_keyword, .before_doctype_system_id => try t.doctypeQuote(.before_doctype_system_id, .doctype_system_id_double, .doctype_system_id_single),
            .doctype_public_id_double, .doctype_public_id_single, .doctype_system_id_double, .doctype_system_id_single => {
                const quote: u8 = if (t.state == .doctype_public_id_double or t.state == .doctype_system_id_double) '"' else '\'';
                const public = t.state == .doctype_public_id_double or t.state == .doctype_public_id_single;
                const c = t.take();
                if (c != null and c.? != quote and c.? != '>') return t.bufByte(c.?);
                const id = try t.keep(t.buf.items);
                if (public) t.dt.public_id = id else t.dt.system_id = id;
                if (c == null) return t.doctypeEof();
                if (c.? == '>') {
                    t.dt.force_quirks = true;
                    t.emitDoctype();
                } else t.state = if (public) .after_doctype_public_id else .after_doctype_system_id;
            },
            .after_doctype_public_id, .between_doctype_ids => {
                const c = t.peek() orelse return t.doctypeEof();
                if (isSpace(c)) {
                    t.i += 1;
                    t.state = .between_doctype_ids;
                } else if (c == '>') {
                    t.i += 1;
                    t.emitDoctype();
                } else if (c == '"' or c == '\'') {
                    t.i += 1;
                    t.buf.clearRetainingCapacity();
                    t.state = if (c == '"') .doctype_system_id_double else .doctype_system_id_single;
                } else t.quirksDoctype(.bogus_doctype);
            },
            .after_doctype_system_id => {
                const c = t.peek() orelse return t.doctypeEof();
                if (isSpace(c)) {
                    t.i += 1;
                } else if (c == '>') {
                    t.i += 1;
                    t.emitDoctype();
                } else t.state = .bogus_doctype;
            },
            .bogus_doctype => {
                const rest = t.input[t.i..];
                const n = std.mem.indexOfScalar(u8, rest, '>');
                t.i += if (n) |k| k + 1 else rest.len;
                t.emitDoctype();
            },

            .cdata_section => {
                try t.copyUntil(&t.text, "]");
                _ = t.take() orelse return t.emitEof();
                t.state = .cdata_section_bracket;
            },
            .cdata_section_bracket => if (t.skip(']')) {
                t.state = .cdata_section_end;
            } else {
                try t.emitByte(']');
                t.state = .cdata_section;
            },
            .cdata_section_end => switch (t.peek() orelse 0) {
                ']' => {
                    t.i += 1;
                    try t.emitByte(']');
                },
                '>' => {
                    t.i += 1;
                    t.state = .data;
                },
                else => {
                    try t.emitText("]]");
                    t.state = .cdata_section;
                },
            },

            .pi_open => {
                const c = t.peek() orelse return t.emitEof();
                if (std.ascii.isAlphabetic(c) or c == '_') t.state = .pi_target else try t.piToComment();
            },
            .pi_target => {
                const c = t.peek() orelse return t.emitEof();
                if (isSpace(c) or c == '?' or c == '>') {
                    if (std.ascii.eqlIgnoreCase(t.tmp.items, "xml") or std.ascii.eqlIgnoreCase(t.tmp.items, "xml-stylesheet"))
                        return t.piToComment();
                    t.pi_target = try t.keep(t.tmp.items);
                    t.buf.clearRetainingCapacity();
                    t.state = .after_pi_target;
                } else if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') {
                    t.i += 1;
                    try t.tmp.append(t.gpa, c);
                } else try t.piToComment();
            },
            .after_pi_target => {
                if (t.peek()) |c| if (isSpace(c)) {
                    t.i += 1;
                    return;
                };
                t.state = .pi_data;
            },
            .pi_data => switch (t.take() orelse return t.emitEof()) {
                '?' => t.state = .pi_questionable,
                '>' => try t.emitPi(),
                else => |c| try t.buf.append(t.gpa, c),
            },
            .pi_questionable => {
                const c = t.peek() orelse return t.emitEof();
                if (c == '>') {
                    t.i += 1;
                    try t.emitPi();
                } else {
                    try t.buf.append(t.gpa, '?');
                    t.state = .pi_data;
                }
            },
        }
    }

    /// Emit a `-` when it is next.
    fn dash(t: *Tokenizer) !bool {
        if (!t.skip('-')) return false;
        try t.emitByte('-');
        return true;
    }

    fn skip(t: *Tokenizer, c: u8) bool {
        if (t.peek() != c) return false;
        t.i += 1;
        return true;
    }

    /// After `>` in escaped script text: `-->` ends the escape, any other `>` does not.
    fn setAfterDashes(t: *Tokenizer, stay: State) void {
        const ended = t.state == .script_escaped_dash_dash or t.state == .script_double_escaped_dash_dash;
        if (ended) t.setTextState(.script_data) else t.state = stay;
    }

    fn doctypeEof(t: *Tokenizer) void {
        t.dt.force_quirks = true;
        t.emitDoctype();
    }

    fn doctypeQuote(t: *Tokenizer, before: State, double: State, single: State) !void {
        const c = t.peek() orelse return t.doctypeEof();
        if (isSpace(c)) {
            t.i += 1;
            t.state = before;
        } else if (c == '"' or c == '\'') {
            t.i += 1;
            t.buf.clearRetainingCapacity();
            t.state = if (c == '"') double else single;
        } else if (c == '>') {
            t.i += 1;
            t.dt.force_quirks = true;
            t.emitDoctype();
        } else t.quirksDoctype(.bogus_doctype);
    }

    /// `<?` and the target so far become the start of a comment.
    fn piToComment(t: *Tokenizer) !void {
        t.buf.clearRetainingCapacity();
        try t.buf.append(t.gpa, '?');
        try t.buf.appendSlice(t.gpa, t.tmp.items);
        t.state = .bogus_comment;
    }
};
