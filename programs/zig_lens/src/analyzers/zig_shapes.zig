// Token-level detectors for Zig source, used by the rule kinds `json_format`,
// `shell_argv` and `secret_compare`.
//
// A line filter cannot see a format string that spans lines, an argv with one
// element per line, or which argument a `{s}` belongs to. These detectors run
// on std.zig.Tokenizer output, so comments never match and a multi-line string
// is one literal.

const std = @import("std");
const Token = std.zig.Token;

pub const Shape = enum {
    /// A `{s}` (or any placeholder that can print a quote) inside a quoted
    /// string of a JSON-shaped format literal.
    json_string_placeholder,
    /// A literal written with `writeAll` / `append*` that ends inside an open
    /// JSON string, followed by a write of an unescaped value.
    json_open_string,
    /// A shell binary literal directly followed by its `-c` flag.
    shell_dash_c,
    /// `mem.eql` / `memcmp` with an operand whose name identifies a secret.
    secret_operand_compare,
    /// `mem.eql` / `memcmp` of two run-time values. Not a finding by itself:
    /// the enclosing-function rules ask for it.
    value_compare,
};

pub const Hit = struct {
    shape: Shape,
    /// Byte offset of the token the finding points at.
    offset: usize,
};

/// Half-open byte range.
pub const Range = struct { start: usize, end: usize };

pub const Scan = struct {
    hits: []const Hit,
    /// Bodies of `test` blocks.
    tests: []const Range,

    pub fn inTest(self: *const Scan, offset: usize) bool {
        for (self.tests) |r| if (offset >= r.start and offset < r.end) return true;
        return false;
    }

    pub fn has(self: *const Scan, shape: Shape, from: usize, to: usize) bool {
        for (self.hits) |h| if (h.shape == shape and h.offset >= from and h.offset < to) return true;
        return false;
    }
};

const Tok = struct { tag: Token.Tag, start: usize, end: usize };

/// Everything in the result is allocated on `arena`.
pub fn scan(arena: std.mem.Allocator, source: []const u8, isSecret: *const fn ([]const u8) bool) !Scan {
    const text = try arena.dupeSentinel(u8, source, 0);
    var toks: std.ArrayListUnmanaged(Tok) = .empty;
    var tokenizer = std.zig.Tokenizer.init(text);
    while (true) {
        const t = tokenizer.next();
        if (t.tag == .doc_comment or t.tag == .container_doc_comment) continue;
        try toks.append(arena, .{ .tag = t.tag, .start = t.loc.start, .end = t.loc.end });
        if (t.tag == .eof) break;
    }

    var s = Scanner{ .arena = arena, .source = text, .toks = toks.items, .isSecret = isSecret };
    try s.findTests();
    var i: usize = 0;
    while (i < s.toks.len) {
        switch (s.toks[i].tag) {
            .string_literal, .multiline_string_literal_line => {
                try s.shellArgv(i);
                i = try s.formatLiteral(i);
            },
            .identifier => {
                try s.secretCompare(i);
                i += 1;
            },
            else => i += 1,
        }
    }
    return .{ .hits = s.hits.items, .tests = s.tests.items };
}

const Scanner = struct {
    arena: std.mem.Allocator,
    source: []const u8,
    toks: []const Tok,
    isSecret: *const fn ([]const u8) bool,
    hits: std.ArrayListUnmanaged(Hit) = .empty,
    tests: std.ArrayListUnmanaged(Range) = .empty,

    fn slice(s: *const Scanner, i: usize) []const u8 {
        return s.source[s.toks[i].start..s.toks[i].end];
    }

    /// The tokenizer ends every file with `.eof`; reading past it yields it again.
    fn tag(s: *const Scanner, i: usize) Token.Tag {
        return if (i < s.toks.len) s.toks[i].tag else .eof;
    }

    fn findTests(s: *Scanner) !void {
        var i: usize = 0;
        while (i < s.toks.len) : (i += 1) {
            if (s.toks[i].tag != .keyword_test) continue;
            var open = i + 1;
            if (s.tag(open) == .string_literal or s.tag(open) == .identifier) open += 1;
            if (s.tag(open) != .l_brace) continue;
            const close = s.matching(open);
            try s.tests.append(s.arena, .{ .start = s.toks[i].start, .end = s.toks[close].end });
            i = close;
        }
    }

    /// Index of the bracket closing the one at `open`, or the last token.
    fn matching(s: *const Scanner, open: usize) usize {
        var depth: usize = 0;
        var i = open;
        while (i < s.toks.len) : (i += 1) {
            switch (s.toks[i].tag) {
                .l_paren, .l_brace, .l_bracket => depth += 1,
                .r_paren, .r_brace, .r_bracket => {
                    depth -= 1;
                    if (depth == 0) return i;
                },
                else => {},
            }
        }
        return s.toks.len - 1;
    }

    // ── Shell argv ───────────────────────────────────────────────

    fn shellArgv(s: *Scanner, i: usize) !void {
        if (s.tag(i) != .string_literal) return;
        if (s.tag(i + 1) != .comma or s.tag(i + 2) != .string_literal) return;
        if (!isShell(unquote(s.slice(i)))) return;
        const flag = unquote(s.slice(i + 2));
        // `-c`, and clusters such as `-lc` and `-euc`.
        if (flag.len < 2 or flag.len > 6 or flag[0] != '-' or flag[1] == '-') return;
        if (flag[flag.len - 1] != 'c') return;
        try s.hits.append(s.arena, .{ .shape = .shell_dash_c, .offset = s.toks[i].start });
    }

    // ── Secret comparison ────────────────────────────────────────

    fn secretCompare(s: *Scanner, i: usize) !void {
        const name = s.slice(i);
        const is_eql = std.mem.eql(u8, name, "eql") and i >= 2 and
            s.tag(i - 1) == .period and s.tag(i - 2) == .identifier and
            std.mem.eql(u8, s.slice(i - 2), "mem");
        const is_memcmp = std.mem.eql(u8, name, "memcmp");
        if (!is_eql and !is_memcmp) return;
        if (s.tag(i + 1) != .l_paren) return;
        const close = s.matching(i + 1);

        var args: [3]Range = undefined;
        var n: usize = 0;
        var start = i + 2;
        var depth: usize = 0;
        var k = start;
        while (k <= close) : (k += 1) {
            switch (s.toks[k].tag) {
                .l_paren, .l_brace, .l_bracket => depth += 1,
                .r_paren, .r_brace, .r_bracket => if (k != close) {
                    depth -= 1;
                },
                else => {},
            }
            if (k == close or (depth == 0 and s.toks[k].tag == .comma)) {
                if (n < args.len and k > start) {
                    args[n] = .{ .start = start, .end = k };
                    n += 1;
                }
                start = k + 1;
            }
        }
        if (n < 3) return;
        const pair: [2]Range = if (is_eql) .{ args[1], args[2] } else .{ args[0], args[1] };
        var secret = false;
        for (pair) |p| {
            // `bytes[0..4]` against a constant is a file-format magic check.
            if (s.isMagicSlice(p)) return;
            if (s.operandName(p)) |id| secret = secret or s.isSecret(id);
        }
        var literal = false;
        for (pair) |p| {
            if (p.end - p.start != 1 or s.toks[p.start].tag != .string_literal) continue;
            if (s.slice(p.start).len <= 2) return; // `eql(u8, password, "")` asks whether it is set
            literal = true;
        }
        if (secret) {
            try s.hits.append(s.arena, .{ .shape = .secret_operand_compare, .offset = s.toks[i].start });
        } else if (!literal) {
            try s.hits.append(s.arena, .{ .shape = .value_compare, .offset = s.toks[i].start });
        }
    }

    /// `x[0..N]` with a literal N of at most 8.
    fn isMagicSlice(s: *const Scanner, r: Range) bool {
        if (r.end - r.start < 6) return false;
        const e = r.end;
        if (s.tag(e - 1) != .r_bracket or s.tag(e - 2) != .number_literal or
            s.tag(e - 3) != .ellipsis2 or s.tag(e - 4) != .number_literal or
            s.tag(e - 5) != .l_bracket) return false;
        const n = std.fmt.parseInt(usize, s.slice(e - 2), 0) catch return false;
        return std.mem.eql(u8, s.slice(e - 4), "0") and n <= 8;
    }

    /// The name of the value an operand reads: the last identifier outside
    /// brackets, skipping a trailing `.items` / `.ptr` / `.slice()`.
    fn operandName(s: *const Scanner, r: Range) ?[]const u8 {
        var found: ?[]const u8 = null;
        var i = r.start;
        while (i < r.end) : (i += 1) {
            switch (s.toks[i].tag) {
                .l_paren, .l_bracket, .l_brace => i = @min(s.matching(i), r.end),
                .identifier => {
                    const id = s.slice(i);
                    const accessor = for ([_][]const u8{ "items", "ptr", "slice", "constSlice", "bytes", "data", "len" }) |a| {
                        if (std.mem.eql(u8, a, id)) break true;
                    } else false;
                    if (!accessor or found == null) found = id;
                },
                else => {},
            }
        }
        return found;
    }

    // ── JSON in a format string ──────────────────────────────────

    /// Examine the literal starting at token `first`; returns the index after it.
    fn formatLiteral(s: *Scanner, first: usize) !usize {
        var decoded: std.ArrayListUnmanaged(u8) = .empty;
        var i = first;
        // A run of `\\` lines is one literal; `a ++ "b"` is one literal too.
        while (true) {
            if (s.tag(i) == .string_literal) {
                const part = std.zig.string_literal.parseAlloc(s.arena, s.slice(i)) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    else => return i + 1,
                };
                try decoded.appendSlice(s.arena, part);
                i += 1;
            } else if (s.tag(i) == .multiline_string_literal_line) {
                var line_no: usize = 0;
                while (s.tag(i) == .multiline_string_literal_line) : (i += 1) {
                    if (line_no > 0) try decoded.append(s.arena, '\n');
                    line_no += 1;
                    try decoded.appendSlice(s.arena, std.mem.trimEnd(u8, s.slice(i)[2..], "\r\n"));
                }
            } else break;
            if (s.tag(i) == .plus_plus and
                (s.tag(i + 1) == .string_literal or s.tag(i + 1) == .multiline_string_literal_line))
            {
                i += 1;
                continue;
            }
            break;
        }
        try s.openString(first, i, decoded.items);
        if (std.mem.indexOfScalar(u8, decoded.items, '{') == null) return i;
        if (!s.isFormat(first, i, decoded.items)) return i;

        const parse = parseText(decoded.items, true);
        if (parse.keys == 0 or !parse.is_format) return i;
        if (parse.lone_key and s.calleeStartsWith(first, &.{ "allocPrint", "bufPrint" })) return i;
        for (parse.unsafe[0..parse.n_unsafe]) |p| {
            if (s.argumentIsSafe(i, p)) continue;
            try s.hits.append(s.arena, .{ .shape = .json_string_placeholder, .offset = s.toks[first].start });
            break;
        }
        return i;
    }

    /// Name of the call whose argument list token `first` stands in directly.
    fn callee(s: *const Scanner, first: usize) ?[]const u8 {
        var depth: usize = 0;
        var j = first;
        while (j > 0) {
            j -= 1;
            switch (s.toks[j].tag) {
                .r_paren, .r_brace, .r_bracket => depth += 1,
                .l_paren, .l_brace, .l_bracket => {
                    if (depth > 0) {
                        depth -= 1;
                        continue;
                    }
                    if (s.toks[j].tag != .l_paren or j == 0 or s.tag(j - 1) != .identifier) return null;
                    return s.slice(j - 1);
                },
                .semicolon => return null,
                else => {},
            }
        }
        return null;
    }

    fn calleeStartsWith(s: *const Scanner, first: usize, prefixes: []const []const u8) bool {
        const name = s.callee(first) orelse return false;
        for (prefixes) |p| if (std.mem.startsWith(u8, name, p)) return true;
        return false;
    }

    /// `w.writeAll("\"name\":\"")` followed by a write of a bare value.
    fn openString(s: *Scanner, first: usize, after: usize, text: []const u8) !void {
        if (!s.calleeStartsWith(first, &.{ "writeAll", "write", "append", "print" })) return;
        // Only `print` reads braces as placeholders.
        const parse = parseText(text, s.calleeStartsWith(first, &.{"print"}));
        if (!parse.ends_open or parse.keys == 0) return;
        // The statement after this one.
        var i = after;
        while (s.tag(i) != .semicolon) : (i += 1) if (s.tag(i) == .eof) return;
        i += 1;
        const start = i;
        while (s.tag(i) != .semicolon and s.tag(i) != .eof) : (i += 1) {
            // A loop or branch: what is written is not visible from here.
            if (s.tag(i) == .l_brace and s.tag(i - 1) != .period) return;
        }
        var writes = false;
        for (start..i) |k| {
            if (s.tag(k) != .identifier) continue;
            const id = s.slice(k);
            for ([_][]const u8{ "escape", "json", "base64", "encoder" }) |w| {
                if (std.ascii.findIgnoreCase(id, w) != null) return;
            }
            for ([_][]const u8{ "writeAll", "write", "appendSlice" }) |w| {
                if (std.mem.eql(u8, id, w) and s.tag(k + 1) == .l_paren) {
                    const close = s.matching(k + 1);
                    var arg = k + 2;
                    // Skip the allocator / buffer argument.
                    for (k + 2..close) |c| if (s.tag(c) == .comma and c + 1 < close) {
                        arg = c + 1;
                    };
                    writes = !s.expressionIsSafe(arg, close);
                }
            }
        }
        if (writes) try s.hits.append(s.arena, .{ .shape = .json_open_string, .offset = s.toks[first].start });
    }

    /// A literal is a format string when it is followed by an argument tuple,
    /// passed to something called `*print*`, or a named constant with `{{`.
    fn isFormat(s: *const Scanner, first: usize, after: usize, text: []const u8) bool {
        var k = after;
        if (s.tag(k) == .comma) {
            k += 1;
            if (s.tag(k) == .period and s.tag(k + 1) == .l_brace) return true;
        }
        if (first == 0) return false;
        switch (s.tag(first - 1)) {
            .equal => return std.mem.indexOf(u8, text, "{{") != null,
            .l_paren, .comma => {},
            else => return false,
        }
        const name = s.callee(first) orelse return false;
        return std.ascii.findIgnoreCase(name, "print") != null;
    }

    /// True when the argument a placeholder prints cannot contain a quote or
    /// backslash as far as the call site shows.
    fn argumentIsSafe(s: *const Scanner, after_literal: usize, p: Placeholder) bool {
        var open = after_literal;
        if (s.tag(open) != .comma) return false;
        open += 1;
        if (s.tag(open) != .period or s.tag(open + 1) != .l_brace) return false;
        open += 1;
        const close = s.matching(open);
        var index: usize = 0;
        var start = open + 1;
        var k = start;
        while (k <= close) : (k += 1) {
            switch (s.toks[k].tag) {
                .l_paren, .l_brace, .l_bracket => {
                    k = s.matching(k);
                    continue;
                },
                .comma, .r_brace => {},
                else => continue,
            }
            const hit = if (p.name) |name|
                s.tag(start) == .period and s.tag(start + 1) == .identifier and
                    std.mem.eql(u8, s.slice(start + 1), name)
            else
                index == p.index;
            if (hit) return s.expressionIsSafe(start, k);
            index += 1;
            start = k + 1;
        }
        return false;
    }

    /// Every declaration of `name` in this file is `const name = "plain text";`.
    fn isLiteralConstant(s: *const Scanner, name: []const u8) bool {
        var found = false;
        for (s.toks, 0..) |t, i| {
            if (t.tag != .identifier or i == 0 or !std.mem.eql(u8, s.slice(i), name)) continue;
            switch (s.tag(i - 1)) {
                .keyword_const, .keyword_var => {},
                // A parameter or capture of the same name.
                .pipe, .l_paren, .comma => if (s.tag(i + 1) == .colon or s.tag(i - 1) == .pipe) return false else continue,
                else => continue,
            }
            if (s.tag(i - 1) == .keyword_var) return false;
            var k = i + 1;
            while (s.tag(k) != .equal) : (k += 1) if (s.tag(k) == .semicolon or s.tag(k) == .eof) return false;
            if (s.tag(k + 1) != .string_literal or s.tag(k + 2) != .semicolon) return false;
            if (!plainLiteral(s.slice(k + 1))) return false;
            found = true;
        }
        return found;
    }

    fn expressionIsSafe(s: *const Scanner, start: usize, end: usize) bool {
        // Names that say the value is escaped, hex, or a Zig identifier.
        for (start..end) |i| {
            const id = s.slice(i);
            switch (s.toks[i].tag) {
                .builtin => if (std.mem.eql(u8, id, "@tagName") or std.mem.eql(u8, id, "@errorName") or
                    std.mem.eql(u8, id, "@typeName")) return true,
                .identifier => {
                    for ([_][]const u8{ "escape", "bytesToHex", "fmtSliceHex", "toHex", "hexLower" }) |w| {
                        if (std.ascii.findIgnoreCase(id, w) != null) return true;
                    }
                },
                else => {},
            }
        }
        if (end - start == 1 and s.tag(start) == .identifier) return s.isLiteralConstant(s.slice(start));
        // `if (cond) "a" else "b"`: only literals can come out.
        var i = start;
        if (s.tag(i) == .keyword_if and s.tag(i + 1) == .l_paren) i = s.matching(i + 1) + 1;
        var literals: usize = 0;
        while (i < end) : (i += 1) {
            switch (s.toks[i].tag) {
                .string_literal => {
                    if (!plainLiteral(s.slice(i))) return false;
                    literals += 1;
                },
                .keyword_else => {},
                .keyword_if => i = s.matching(i + 1),
                else => return false,
            }
        }
        return literals > 0;
    }
};

fn plainLiteral(literal: []const u8) bool {
    return std.mem.indexOfScalar(u8, literal, '\\') == null;
}

fn unquote(literal: []const u8) []const u8 {
    return if (literal.len >= 2) literal[1 .. literal.len - 1] else literal;
}

fn isShell(path: []const u8) bool {
    const base = if (std.mem.lastIndexOfScalar(u8, path, '/')) |at| path[at + 1 ..] else path;
    for ([_][]const u8{ "sh", "bash", "zsh", "dash", "ksh", "ash", "fish" }) |s| {
        if (std.mem.eql(u8, base, s)) return true;
    }
    return false;
}

const Placeholder = struct { index: usize, name: ?[]const u8 };

const max_unsafe = 32;

const FormatParse = struct {
    /// JSON object keys seen: a quoted string in key position with a value.
    keys: usize = 0,
    unsafe: [max_unsafe]Placeholder = undefined,
    n_unsafe: usize = 0,
    /// Every `{…}` reads as a placeholder.
    is_format: bool = true,
    /// Nothing but one key and its colon: a search needle when it is built
    /// into a buffer.
    lone_key: bool = false,
    /// The text ends inside a quoted string that is a value.
    ends_open: bool = false,
};

/// A fragment may begin inside a string (`{s}","b":"{s}"`), so both starting
/// states are tried and the one that reads as more JSON wins.
fn parseText(text: []const u8, is_format_string: bool) FormatParse {
    const outside = parseFrom(text, false, is_format_string);
    const inside = parseFrom(text, true, is_format_string);
    var out = if (inside.keys > outside.keys) inside else outside;
    const t = std.mem.trimEnd(u8, std.mem.trim(u8, text, " \t\r\n"), "\"");
    out.lone_key = out.keys == 1 and t.len > 2 and t[0] == '"' and t[t.len - 1] == ':' and
        std.mem.indexOfScalar(u8, t[1 .. t.len - 2], '"') == null;
    return out;
}

fn parseFrom(text: []const u8, starts_inside: bool, placeholders: bool) FormatParse {
    var out = FormatParse{};
    var in_string = starts_inside;
    // Whether the open string sits where an object key can.
    var key_position = false;
    // Last character outside strings that is not white space; 0 at the start.
    var before: u8 = 0;
    var next_index: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (placeholders and (c == '{' or c == '}')) {
            if (i + 1 < text.len and text[i + 1] == c) {
                if (!in_string) before = c;
                i += 2;
                continue;
            }
            if (c == '}') {
                i += 1;
                continue;
            }
            const end = std.mem.indexOfScalarPos(u8, text, i, '}') orelse return out;
            if (end - i > 40 or std.mem.indexOfAny(u8, text[i..end], "\n\"") != null) out.is_format = false;
            const p = parsePlaceholder(text[i + 1 .. end], &next_index);
            if (in_string and p.can_break_out and out.n_unsafe < max_unsafe) {
                out.unsafe[out.n_unsafe] = p.at;
                out.n_unsafe += 1;
            }
            if (!in_string) before = 'v';
            i = end + 1;
            continue;
        }
        if (in_string) {
            if (c == '\\') {
                i += 2;
                continue;
            }
            if (c == '"') {
                in_string = false;
                if (key_position and startsValue(text[i + 1 ..])) out.keys += 1;
                before = '"';
            }
        } else if (c == '"') {
            in_string = true;
            key_position = before == '{' or before == ',' or before == 0;
        } else if (!std.ascii.isWhitespace(c)) {
            before = c;
        }
        i += 1;
    }
    out.ends_open = in_string and !key_position;
    return out;
}

/// `: <value>` where the value can start a JSON value, or the literal ends there.
fn startsValue(rest: []const u8) bool {
    var r = std.mem.trimStart(u8, rest, " \t\r\n");
    if (r.len == 0 or r[0] != ':') return false;
    r = std.mem.trimStart(u8, r[1..], " \t\r\n");
    if (r.len == 0) return true;
    return switch (r[0]) {
        '"', '{', '[', '-', '0'...'9' => true,
        else => std.mem.startsWith(u8, r, "true") or std.mem.startsWith(u8, r, "false") or
            std.mem.startsWith(u8, r, "null"),
    };
}

fn parsePlaceholder(body: []const u8, next_index: *usize) struct { at: Placeholder, can_break_out: bool } {
    var spec = body;
    var at = Placeholder{ .index = 0, .name = null };
    var positional = true;
    if (spec.len > 0 and spec[0] == '[') {
        if (std.mem.indexOfScalar(u8, spec, ']')) |close| {
            at.name = spec[1..close];
            spec = spec[close + 1 ..];
            positional = false;
        }
    } else if (spec.len > 0 and std.ascii.isDigit(spec[0])) {
        var n: usize = 0;
        while (n < spec.len and std.ascii.isDigit(spec[n])) n += 1;
        at.index = std.fmt.parseInt(usize, spec[0..n], 10) catch 0;
        spec = spec[n..];
        positional = false;
    }
    if (positional) {
        at.index = next_index.*;
        next_index.* += 1;
    }
    if (std.mem.indexOfScalar(u8, spec, ':')) |colon| spec = spec[0..colon];
    spec = std.mem.trimStart(u8, spec, "?!");
    // Numbers, hex, base64, pointers and enum tags cannot print a quote.
    for ([_][]const u8{ "d", "x", "X", "b", "o", "e", "E", "g", "D", "B", "Bi", "t", "*", "b64" }) |safe| {
        if (std.mem.eql(u8, spec, safe)) return .{ .at = at, .can_break_out = false };
    }
    return .{ .at = at, .can_break_out = true };
}
