//! Syntax colouring for Zig, shell, C, JSON, TOML and Markdown, and what a file's indentation
//! is made of.
//!
//! A line is read at a time. What a line leaves open (a block comment, a here-document, a code
//! fence) is a `State` of eight bytes handed to the next, so colouring can start at any line
//! whose state is known. These are lexers, not parsers: they colour words and quotes, and a
//! program that does not compile still gets sensible colours.

const std = @import("std");
const text_mod = @import("text.zig");

const Allocator = std.mem.Allocator;
const Text = text_mod.Text;

pub const Language = enum {
    plain,
    zig,
    shell,
    c,
    json,
    toml,
    markdown,

    pub fn name(l: Language) []const u8 {
        return switch (l) {
            .plain => "",
            .zig => "Zig",
            .shell => "Shell",
            .c => "C",
            .json => "JSON",
            .toml => "TOML",
            .markdown => "Markdown",
        };
    }

    /// Lines of these never leave anything open.
    fn stateless(l: Language) bool {
        return l == .plain or l == .zig or l == .json;
    }
};

pub const Class = enum(u8) { text, keyword, type, constant, string, escape, number, comment, special, heading };

pub const State = packed struct(u64) {
    mode: Mode = .normal,
    /// Shell: `<<-`; Markdown: the fence is made of `~`.
    flag: bool = false,
    /// Shell: the here-document's word was quoted.
    quoted: bool = false,
    _: u6 = 0,
    /// Markdown: length of the opening fence.
    count: u16 = 0,
    /// Shell: hash of the here-document's word.
    hash: u32 = 0,

    pub const Mode = enum(u8) { normal, block_comment, line_comment, string, directive, single, double, heredoc, basic, literal, fence };
};

/// Longest part of a line that is coloured.
pub const max_line = 1 << 16;

pub fn detect(path: []const u8, first_line: []const u8) Language {
    const base = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |s| s + 1 else 0..];
    const names = [_]struct { []const u8, Language }{
        .{ ".bashrc", .shell },       .{ ".profile", .shell }, .{ ".bash_profile", .shell }, .{ ".zshrc", .shell },
        .{ ".zshenv", .shell },       .{ "PKGBUILD", .shell }, .{ "Cargo.lock", .toml },     .{ "README", .markdown },
        .{ ".clang-format", .plain },
    };
    for (names) |n| if (std.mem.eql(u8, base, n[0])) return n[1];
    if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| {
        const exts = [_]struct { []const u8, Language }{
            .{ "zig", .zig },   .{ "zon", .zig },     .{ "sh", .shell },          .{ "bash", .shell },
            .{ "zsh", .shell }, .{ "ksh", .shell },   .{ "c", .c },               .{ "h", .c },
            .{ "json", .json }, .{ "jsonl", .json },  .{ "jsonc", .json },        .{ "webmanifest", .json },
            .{ "toml", .toml }, .{ "md", .markdown }, .{ "markdown", .markdown },
        };
        for (exts) |x| if (std.ascii.eqlIgnoreCase(base[dot + 1 ..], x[0])) return x[1];
    }
    if (std.mem.startsWith(u8, first_line, "#!")) {
        var parts = std.mem.tokenizeAny(u8, first_line[2..], " \t/");
        while (parts.next()) |w| {
            for ([_][]const u8{ "sh", "bash", "zsh", "dash", "ksh", "ash" }) |s| {
                if (std.mem.eql(u8, w, s)) return .shell;
            }
        }
    }
    return .plain;
}

const Words = std.StaticStringMap(Class);

fn words(comptime groups: []const struct { Class, []const u8 }) Words {
    @setEvalBranchQuota(200_000);
    comptime var list: []const struct { []const u8, Class } = &.{};
    inline for (groups) |g| {
        comptime var it = std.mem.tokenizeScalar(u8, g[1], ' ');
        inline while (comptime it.next()) |w| list = list ++ .{.{ w, g[0] }};
    }
    return Words.initComptime(list);
}

const zig_words = words(&.{
    .{ .keyword, "addrspace align allowzero and anyframe anytype asm break callconv catch comptime const continue defer else enum errdefer error export extern fn for if inline linksection noalias noinline nosuspend opaque or orelse packed pub resume return struct suspend switch test threadlocal try union unreachable var volatile while" },
    .{ .constant, "true false null undefined" },
    .{ .type, "bool void type noreturn anyerror anyopaque comptime_int comptime_float isize usize c_char c_short c_ushort c_int c_uint c_long c_ulong c_longlong c_ulonglong c_longdouble f16 f32 f64 f80 f128" },
});
const c_words = words(&.{
    .{ .keyword, "alignas alignof auto break case const constexpr continue default do else enum extern for goto if inline register restrict return sizeof static static_assert struct switch thread_local typedef typeof typeof_unqual union volatile while _Alignas _Alignof _Atomic _Generic _Noreturn _Static_assert _Thread_local __attribute__ asm" },
    .{ .constant, "true false nullptr NULL" },
    .{ .type, "bool char double float int long short signed unsigned void _Bool _Complex size_t ssize_t ptrdiff_t intptr_t uintptr_t int8_t int16_t int32_t int64_t uint8_t uint16_t uint32_t uint64_t wchar_t FILE" },
});
const shell_words = words(&.{
    .{ .keyword, "if then elif else fi for while until do done case esac in select function return break continue exit local export readonly declare typeset unset shift trap eval exec set source time" },
});

/// Colours one line. `classes` has room for every byte of `s`.
const Painter = struct {
    s: []const u8,
    classes: []Class,
    i: usize = 0,

    fn at(p: *const Painter, off: usize) u8 {
        return if (p.i + off < p.s.len) p.s[p.i + off] else 0;
    }

    fn has(p: *const Painter, prefix: []const u8) bool {
        return std.mem.startsWith(u8, p.s[p.i..], prefix);
    }

    fn paint(p: *Painter, n: usize, c: Class) void {
        const e = @min(p.i + n, p.s.len);
        @memset(p.classes[p.i..e], c);
        p.i = e;
    }

    fn rest(p: *Painter, c: Class) void {
        p.paint(p.s.len, c);
    }

    fn done(p: *const Painter) bool {
        return p.i >= p.s.len;
    }

    fn isIdent(b: u8) bool {
        return std.ascii.isAlphanumeric(b) or b == '_' or b >= 0x80;
    }

    fn identLen(p: *const Painter) usize {
        var n: usize = 0;
        while (isIdent(p.at(n)) and p.i + n < p.s.len) n += 1;
        return n;
    }

    /// A quoted string up to `quote`, with backslash escapes; false when the line ends first.
    fn quoted(p: *Painter, quote: u8, class: Class) bool {
        while (!p.done()) {
            const b = p.at(0);
            if (b == '\\') {
                p.paint(2, .escape);
            } else {
                p.paint(1, class);
                if (b == quote) return true;
            }
        }
        return false;
    }

    /// Up to and including `end`; false when it is not on this line.
    fn until(p: *Painter, end: []const u8, class: Class) bool {
        if (std.mem.indexOfPos(u8, p.s, p.i, end)) |e| {
            p.paint(e + end.len - p.i, class);
            return true;
        }
        p.rest(class);
        return false;
    }

    /// Digits, letters, `_`, and `.` or a sign where they belong to a number.
    fn number(p: *Painter) void {
        const hex = p.at(0) == '0' and (p.at(1) | 0x20) == 'x';
        var n: usize = 1;
        while (p.i + n < p.s.len) : (n += 1) {
            const b = p.at(n);
            if (std.ascii.isAlphanumeric(b) or b == '_') continue;
            if (b == '.' and std.ascii.isAlphanumeric(p.at(n + 1))) continue;
            const e = p.at(n - 1) | 0x20;
            if ((b == '+' or b == '-') and (if (hex) e == 'p' else e == 'e') and std.ascii.isDigit(p.at(n + 1))) continue;
            break;
        }
        p.paint(n, .number);
    }

    fn blank(p: *Painter) void {
        while (p.at(0) == ' ' or p.at(0) == '\t') p.paint(1, .text);
    }
};

/// Colour one line, without its line ending, that begins in `state`; returns the state the next
/// begins in.
pub fn line(lang: Language, state: State, s: []const u8, classes: []Class) State {
    var p: Painter = .{ .s = s, .classes = classes[0..s.len] };
    @memset(p.classes, .text);
    return switch (lang) {
        .plain => .{},
        .zig => zigLine(&p),
        .c => cLine(&p, state),
        .shell => shellLine(&p, state),
        .json => jsonLine(&p),
        .toml => tomlLine(&p, state),
        .markdown => markdownLine(&p, state),
    };
}

fn zigLine(p: *Painter) State {
    while (!p.done()) {
        const b = p.at(0);
        if (p.has("//")) {
            p.rest(.comment);
        } else if (p.has("\\\\")) {
            p.rest(.string);
        } else if (b == '"') {
            p.paint(1, .string);
            _ = p.quoted('"', .string);
        } else if (b == '\'') {
            p.paint(1, .string);
            _ = p.quoted('\'', .string);
        } else if (b == '@') {
            if (p.at(1) == '"') {
                // An identifier in quotes.
                p.paint(2, .text);
                _ = p.quoted('"', .text);
            } else {
                p.paint(1, .special);
                p.paint(p.identLen(), .special);
            }
        } else if (std.ascii.isDigit(b)) {
            p.number();
        } else if (Painter.isIdent(b)) {
            const n = p.identLen();
            const w = p.s[p.i..][0..n];
            p.paint(n, zig_words.get(w) orelse if (isIntType(w)) .type else .text);
        } else p.paint(1, .text);
    }
    return .{};
}

fn isIntType(w: []const u8) bool {
    if (w.len < 2 or (w[0] != 'u' and w[0] != 'i')) return false;
    for (w[1..]) |b| if (!std.ascii.isDigit(b)) return false;
    return true;
}

fn continued(s: []const u8) bool {
    return s.len > 0 and s[s.len - 1] == '\\';
}

fn cLine(p: *Painter, state: State) State {
    var directive = state.mode == .directive;
    switch (state.mode) {
        .block_comment => if (!p.until("*/", .comment)) return state,
        .line_comment => {
            p.rest(.comment);
            return if (continued(p.s)) state else .{};
        },
        .string => if (!p.quoted('"', .string)) return if (continued(p.s)) state else .{},
        else => {},
    }
    if (p.i == 0 and !directive) {
        p.blank();
        if (p.at(0) == '#') {
            directive = true;
            p.paint(1, .special);
            p.blank();
            const n = p.identLen();
            const include = std.mem.startsWith(u8, p.s[p.i..], "include") or std.mem.startsWith(u8, p.s[p.i..], "embed");
            p.paint(n, .special);
            p.blank();
            if (include and p.at(0) == '<') _ = p.until(">", .string);
        }
    }
    while (!p.done()) {
        const b = p.at(0);
        if (p.has("//")) {
            p.rest(.comment);
            return if (continued(p.s)) .{ .mode = .line_comment } else .{};
        } else if (p.has("/*")) {
            p.paint(2, .comment);
            if (!p.until("*/", .comment)) return .{ .mode = .block_comment };
        } else if (b == '"') {
            p.paint(1, .string);
            if (!p.quoted('"', .string)) return if (continued(p.s)) .{ .mode = .string } else .{};
        } else if (b == '\'') {
            p.paint(1, .string);
            _ = p.quoted('\'', .string);
        } else if (std.ascii.isDigit(b) or (b == '.' and std.ascii.isDigit(p.at(1)))) {
            p.number();
        } else if (Painter.isIdent(b)) {
            const n = p.identLen();
            p.paint(n, c_words.get(p.s[p.i..][0..n]) orelse .text);
        } else p.paint(1, .text);
    }
    return if (directive and continued(p.s)) .{ .mode = .directive } else .{};
}

fn hashWord(w: []const u8) u32 {
    return @truncate(std.hash.Wyhash.hash(0, w));
}

/// `$name`, `${...}`, `$1`; at a `$`.
fn shellVariable(p: *Painter) void {
    if (p.at(1) == '{') {
        const e = std.mem.indexOfScalarPos(u8, p.s, p.i, '}') orelse p.s.len - 1;
        return p.paint(e + 1 - p.i, .special);
    }
    p.paint(1, .special);
    const n = p.identLen();
    if (n > 0) {
        p.paint(if (std.ascii.isDigit(p.at(0))) 1 else n, .special);
    } else if (std.mem.indexOfScalar(u8, "@*#?$!-", p.at(0)) != null and !p.done()) p.paint(1, .special);
}

/// Inside double quotes; false when the line ends first.
fn shellDouble(p: *Painter) bool {
    while (!p.done()) switch (p.at(0)) {
        '"' => {
            p.paint(1, .string);
            return true;
        },
        '\\' => p.paint(2, .escape),
        '$' => if (Painter.isIdent(p.at(1)) or p.at(1) == '{') shellVariable(p) else p.paint(1, .string),
        else => p.paint(1, .string),
    };
    return false;
}

fn shellLine(p: *Painter, state: State) State {
    switch (state.mode) {
        .heredoc => {
            const s = if (state.flag) std.mem.trimStart(u8, p.s, "\t") else p.s;
            if (s.len > 0 and hashWord(s) == state.hash) {
                p.rest(.special);
                return .{};
            }
            while (!p.done()) {
                if (!state.quoted and p.at(0) == '$' and (Painter.isIdent(p.at(1)) or p.at(1) == '{')) shellVariable(p) else p.paint(1, .string);
            }
            return state;
        },
        .single => if (!p.until("'", .string)) return state,
        .double => if (!shellDouble(p)) return state,
        else => {},
    }
    var after: State = .{};
    var arithmetic: usize = 0;
    while (!p.done()) {
        const b = p.at(0);
        const word_start = p.i == 0 or std.mem.indexOfScalar(u8, " \t;&|()", p.s[p.i - 1]) != null;
        if (b == '#' and word_start) {
            p.rest(.comment);
        } else if (b == '\'') {
            p.paint(1, .string);
            if (!p.until("'", .string)) return .{ .mode = .single };
        } else if (b == '"') {
            p.paint(1, .string);
            if (!shellDouble(p)) return .{ .mode = .double };
        } else if (b == '\\') {
            p.paint(2, .escape);
        } else if (p.has("$'")) {
            p.paint(2, .string);
            _ = p.quoted('\'', .string);
        } else if (p.has("((")) {
            arithmetic += 1;
            p.paint(2, .text);
        } else if (p.has("))") and arithmetic > 0) {
            arithmetic -= 1;
            p.paint(2, .text);
        } else if (b == '$' and !p.has("$(")) {
            shellVariable(p);
        } else if (p.has("<<<")) {
            p.paint(3, .text);
        } else if (p.has("<<") and arithmetic == 0) {
            p.paint(2, .text);
            var next: State = .{ .mode = .heredoc };
            if (p.at(0) == '-') {
                next.flag = true;
                p.paint(1, .text);
            }
            p.blank();
            const quote = p.at(0);
            var word: []const u8 = "";
            if (quote == '\'' or quote == '"') {
                const e = std.mem.indexOfScalarPos(u8, p.s, p.i + 1, quote) orelse p.s.len;
                word = p.s[@min(p.i + 1, e)..e];
                next.quoted = true;
                p.paint(e + 1 - p.i, .special);
            } else {
                if (quote == '\\') {
                    next.quoted = true;
                    p.paint(1, .special);
                }
                var n: usize = 0;
                while (p.i + n < p.s.len and std.mem.indexOfScalar(u8, " \t;&|()<>", p.at(n)) == null) n += 1;
                word = p.s[p.i..][0..n];
                p.paint(n, .special);
            }
            next.hash = hashWord(word);
            // Of several here-documents on a line the first is followed.
            if (word.len > 0 and after.mode == .normal) after = next;
        } else if (Painter.isIdent(b)) {
            var n: usize = 0;
            while (p.i + n < p.s.len and (Painter.isIdent(p.at(n)) or p.at(n) == '-')) n += 1;
            const class = if (!word_start) Class.text else if (std.ascii.isDigit(b) and std.mem.indexOfNone(u8, p.s[p.i..][0..n], "0123456789") == null)
                Class.number
            else
                shell_words.get(p.s[p.i..][0..n]) orelse .text;
            p.paint(n, class);
        } else p.paint(1, .text);
    }
    return after;
}

fn jsonLine(p: *Painter) State {
    while (!p.done()) {
        const b = p.at(0);
        if (b == '"') {
            const start = p.i;
            p.paint(1, .string);
            _ = p.quoted('"', .string);
            var n: usize = 0;
            while (p.at(n) == ' ' or p.at(n) == '\t') n += 1;
            if (p.at(n) == ':') {
                for (p.classes[start..p.i]) |*c| if (c.* == .string) {
                    c.* = .keyword;
                };
            }
        } else if (std.ascii.isDigit(b) or (b == '-' and std.ascii.isDigit(p.at(1)))) {
            p.number();
        } else if (p.has("//")) {
            // Not JSON, but common in files called so.
            p.rest(.comment);
        } else if (Painter.isIdent(b)) {
            const n = p.identLen();
            const w = p.s[p.i..][0..n];
            const known = std.mem.eql(u8, w, "true") or std.mem.eql(u8, w, "false") or std.mem.eql(u8, w, "null");
            p.paint(n, if (known) .constant else .text);
        } else p.paint(1, .text);
    }
    return .{};
}

/// The rest of a `"""` string; false when it goes on.
fn tomlBasic(p: *Painter) bool {
    while (!p.done()) {
        if (p.at(0) == '\\') {
            p.paint(2, .escape);
        } else if (p.has("\"\"\"")) {
            p.paint(3, .string);
            // Up to two quotes may stand before the closing three.
            while (p.at(0) == '"') p.paint(1, .string);
            return true;
        } else p.paint(1, .string);
    }
    return false;
}

fn tomlLiteral(p: *Painter) bool {
    if (!p.until("'''", .string)) return false;
    while (p.at(0) == '\'') p.paint(1, .string);
    return true;
}

fn tomlLine(p: *Painter, state: State) State {
    var value = false;
    switch (state.mode) {
        .basic => if (!tomlBasic(p)) return state else {
            value = true;
        },
        .literal => if (!tomlLiteral(p)) return state else {
            value = true;
        },
        else => {
            p.blank();
            // A table header; an array's own line inside a value looks the same only when it
            // begins with a bracket and a bare word.
            if (p.at(0) == '[' and tomlHeader(p.s[p.i..])) {
                while (!p.done() and p.at(0) != '#') p.paint(1, .heading);
            } else value = std.mem.indexOfScalar(u8, p.s, '=') == null;
        },
    }
    while (!p.done()) {
        const b = p.at(0);
        const in_value: Class = if (value) .string else .keyword;
        if (b == '#') {
            p.rest(.comment);
        } else if (p.has("\"\"\"") and value) {
            p.paint(3, .string);
            if (!tomlBasic(p)) return .{ .mode = .basic };
        } else if (p.has("'''") and value) {
            p.paint(3, .string);
            if (!tomlLiteral(p)) return .{ .mode = .literal };
        } else if (b == '"') {
            p.paint(1, in_value);
            _ = p.quoted('"', in_value);
        } else if (b == '\'') {
            p.paint(1, in_value);
            _ = p.until("'", in_value);
        } else if (b == '=') {
            value = true;
            p.paint(1, .text);
        } else if (b == ',' or b == '{') {
            p.paint(1, .text);
            // In an inline table a key comes next.
            const next_eq = std.mem.indexOfScalarPos(u8, p.s, p.i, '=');
            const next_stop = std.mem.indexOfAnyPos(u8, p.s, p.i, ",}]\"'");
            if (next_eq) |e| {
                if (next_stop == null or e < next_stop.?) value = false;
            }
        } else if (!value and (Painter.isIdent(b) or b == '-')) {
            var n: usize = 0;
            while (p.i + n < p.s.len and (Painter.isIdent(p.at(n)) or p.at(n) == '-')) n += 1;
            p.paint(n, .keyword);
        } else if (std.ascii.isDigit(b) or ((b == '-' or b == '+') and std.ascii.isDigit(p.at(1)))) {
            // Dates and times too.
            var n: usize = 1;
            while (p.i + n < p.s.len and (std.ascii.isAlphanumeric(p.at(n)) or std.mem.indexOfScalar(u8, "_.:+-", p.at(n)) != null)) n += 1;
            p.paint(n, .number);
        } else if (Painter.isIdent(b)) {
            const n = p.identLen();
            const w = p.s[p.i..][0..n];
            const known = for ([_][]const u8{ "true", "false", "inf", "nan" }) |k| {
                if (std.mem.eql(u8, w, k)) break true;
            } else false;
            p.paint(n, if (known) .constant else .text);
        } else p.paint(1, .text);
    }
    return .{};
}

fn tomlHeader(s: []const u8) bool {
    const inner = std.mem.trimStart(u8, s, "[ \t");
    if (inner.len == 0) return false;
    const close = std.mem.indexOfScalar(u8, inner, ']') orelse return false;
    if (std.mem.indexOfScalar(u8, inner[0..close], ',') != null) return false;
    const after = std.mem.trimStart(u8, inner[close..], "] \t");
    return (after.len == 0 or after[0] == '#');
}

fn markdownLine(p: *Painter, state: State) State {
    var indent: usize = 0;
    while (p.at(indent) == ' ') indent += 1;
    const c = p.at(indent);
    var run: usize = 0;
    if (c == '`' or c == '~') {
        while (p.at(indent + run) == c) run += 1;
    }
    if (state.mode == .fence) {
        const closes = indent < 4 and run >= state.count and (c == '~') == state.flag and
            std.mem.trim(u8, p.s[@min(indent + run, p.s.len)..], " \t").len == 0;
        p.rest(if (closes) .special else .string);
        return if (closes) .{} else state;
    }
    if (indent < 4 and run >= 3 and (c == '~' or std.mem.indexOfScalarPos(u8, p.s, indent + run, '`') == null)) {
        p.rest(.special);
        return .{ .mode = .fence, .flag = c == '~', .count = @intCast(@min(run, std.math.maxInt(u16))) };
    }
    if (indent < 4 and c == '#') {
        var n: usize = 1;
        while (p.at(indent + n) == '#') n += 1;
        const next = p.at(indent + n);
        if (n <= 6 and (next == ' ' or next == '\t' or indent + n == p.s.len)) {
            p.rest(.heading);
            return .{};
        }
    }
    p.paint(indent, .text);
    // Quotes and list markers.
    while (p.at(0) == '>') {
        p.paint(1, .special);
        p.blank();
    }
    var digits: usize = 0;
    while (std.ascii.isDigit(p.at(digits))) digits += 1;
    if ((p.at(0) == '-' or p.at(0) == '*' or p.at(0) == '+') and p.at(1) == ' ') {
        p.paint(1, .special);
    } else if (digits > 0 and digits <= 9 and (p.at(digits) == '.' or p.at(digits) == ')') and p.at(digits + 1) == ' ') {
        p.paint(digits + 1, .special);
    }
    while (!p.done()) {
        const b = p.at(0);
        if (b == '\\') {
            p.paint(2, .escape);
        } else if (b == '`') {
            var n: usize = 1;
            while (p.at(n) == '`') n += 1;
            // Closed by a run just as long, or not code at all.
            var e = p.i + n;
            const close: ?usize = while (std.mem.indexOfScalarPos(u8, p.s, e, '`')) |k| {
                var m: usize = 1;
                while (k + m < p.s.len and p.s[k + m] == '`') m += 1;
                if (m == n) break k + m;
                e = k + m;
            } else null;
            if (close) |k| p.paint(k - p.i, .string) else p.paint(n, .text);
        } else if (p.has("<!--")) {
            // On one line only.
            _ = p.until("-->", .comment);
        } else if (p.has("](")) {
            p.paint(1, .text);
            _ = p.until(")", .constant);
        } else if (p.has("https://") or p.has("http://")) {
            var n: usize = 0;
            while (p.i + n < p.s.len and std.mem.indexOfScalar(u8, " \t<>)\"", p.at(n)) == null) n += 1;
            p.paint(n, .constant);
        } else if (b == '*' or b == '_') {
            var n: usize = 1;
            while (p.at(n) == b) n += 1;
            // Opens emphasis when a word follows and the same run closes it.
            const opens = p.i + n < p.s.len and p.at(n) != ' ' and (p.i == 0 or !Painter.isIdent(p.s[p.i - 1]));
            const close = if (opens and n <= 3) std.mem.indexOfPos(u8, p.s, p.i + n + 1, p.s[p.i..][0..n]) else null;
            if (close) |k| p.paint(k + n - p.i, .type) else p.paint(n, .text);
        } else p.paint(1, .text);
    }
    return .{};
}

/// Remembers the state at every `step`th line, so that any part of a file can be coloured
/// without reading it from the start each time.
pub const Highlighter = struct {
    lang: Language = .plain,
    /// `marks[i]` is the state line `i * step` begins in.
    marks: std.ArrayListUnmanaged(State) = .empty,

    const step = 256;
    /// Lines read at once to reach the part shown; more is done in the background.
    const reach = 4096;
    /// Files are read this far in the background, no farther.
    const max_background = 64 << 20;

    pub fn deinit(h: *Highlighter, gpa: Allocator) void {
        h.marks.deinit(gpa);
        h.* = undefined;
    }

    pub fn setLanguage(h: *Highlighter, lang: Language) void {
        h.lang = lang;
        h.marks.clearRetainingCapacity();
    }

    /// The text changed on line `l`: states of later lines are not known any more.
    pub fn changed(h: *Highlighter, l: u64) void {
        const keep = l / step + 1;
        if (h.marks.items.len > keep) h.marks.shrinkRetainingCapacity(@intCast(keep));
    }

    /// Whether `advance` has something to do before line `top` has its true colours.
    pub fn behind(h: *const Highlighter, t: *const Text, top: u64) bool {
        if (h.lang.stateless() or h.marks.items.len > top / step) return false;
        // Near enough for `stateAt` to go there itself.
        if (top - (h.marks.items.len -| 1) * step <= reach) return false;
        return (t.lineStart(top) orelse t.len()) <= max_background;
    }

    /// Read on for about `lines` lines.
    pub fn advance(h: *Highlighter, gpa: Allocator, t: *const Text, lines: u64) error{OutOfMemory}!void {
        if (h.marks.items.len == 0) try h.marks.append(gpa, .{});
        var l = (h.marks.items.len - 1) * step;
        var state = h.marks.items[h.marks.items.len - 1];
        var scratch: Scratch = .{};
        const end = l + lines;
        var r = t.reader(t.lineStart(l) orelse return);
        while (l < end and l < t.lineCount()) {
            state = scratch.next(h.lang, state, &r);
            l += 1;
            if (l % step == 0) try h.marks.append(gpa, state);
        }
    }

    /// The state line `top` begins in. Far into a file not read so far yet, a guess.
    pub fn stateAt(h: *Highlighter, gpa: Allocator, t: *const Text, top: u64) error{OutOfMemory}!State {
        if (h.lang.stateless()) return .{};
        const known = (h.marks.items.len -| 1) * step;
        if (h.marks.items.len <= top / step and top - known <= reach) try h.advance(gpa, t, top - known + step);
        var l: u64 = 0;
        var state: State = .{};
        if (h.marks.items.len > top / step) {
            l = top / step * step;
            state = h.marks.items[@intCast(top / step)];
        } else l = top -| step;
        var scratch: Scratch = .{};
        var r = t.reader(t.lineStart(l) orelse return state);
        while (l < top) : (l += 1) state = scratch.next(h.lang, state, &r);
        return state;
    }
};

/// Room for one line and its classes.
pub const Scratch = struct {
    bytes: [max_line]u8 = undefined,
    classes: [max_line]Class = undefined,
    len: usize = 0,

    /// Colour the line at `r` and move to the next: for reading many in a row.
    fn next(s: *Scratch, lang: Language, state: State, r: *text_mod.Reader) State {
        s.len = 0;
        // What is past `max_line` is passed over, but its last byte matters.
        var cr = false;
        while (true) {
            const part = r.slice();
            if (part.len == 0) {
                cr = false;
                break;
            }
            const nl = std.mem.indexOfScalar(u8, part, '\n');
            const some = part[0 .. nl orelse part.len];
            const n = @min(some.len, max_line - s.len);
            @memcpy(s.bytes[s.len..][0..n], some[0..n]);
            s.len += n;
            if (some.len > 0) cr = some[some.len - 1] == '\r' and n == some.len;
            r.off += some.len;
            if (nl != null) {
                r.off += 1;
                break;
            }
        }
        // The CR of a CRLF is not part of the line.
        if (cr) s.len -= 1;
        return @import("syntax.zig").line(lang, state, s.bytes[0..s.len], &s.classes);
    }

    /// Colour line `l`; `classes[0..len]` are its bytes' classes.
    pub fn line(s: *Scratch, lang: Language, state: State, t: *const Text, l: u64) State {
        const start = t.lineStart(l) orelse {
            s.len = 0;
            return state;
        };
        const n: usize = @intCast(@min(t.contentEnd(l) - start, max_line));
        s.len = t.copy(start, s.bytes[0..n]);
        return @import("syntax.zig").line(lang, state, s.bytes[0..s.len], &s.classes);
    }
};

pub const Indent = struct {
    tabs: bool = true,
    /// Columns of one level, when it is made of spaces.
    width: u8 = 4,
};

/// What this file indents with, from its first lines; `lang`'s custom when they do not say.
pub fn detectIndent(t: *const Text, lang: Language) Indent {
    var tabs: usize = 0;
    var spaces: usize = 0;
    var widths: [9]usize = @splat(0);
    var before: usize = 0;
    var l: u64 = 0;
    while (l < 2000) : (l += 1) {
        const start = t.lineStart(l) orelse break;
        var buf: [64]u8 = undefined;
        const s = buf[0..t.copy(start, &buf)];
        var n: usize = 0;
        while (n < s.len and s[n] == ' ') n += 1;
        if (n == s.len) continue;
        if (s[n] == '\n' or s[n] == '\r') continue;
        if (s[0] == '\t') {
            tabs += 1;
            before = 0;
            continue;
        }
        // ` * ` lines of a block comment are not indented by one.
        if (n > 0 and !(s[n] == '*' and n % 2 == 1)) spaces += 1;
        if (n > before and n - before >= 2 and n - before <= 8) widths[n - before] += 1;
        before = n;
    }
    if (tabs == 0 and spaces == 0) return switch (lang) {
        .zig => .{ .tabs = false, .width = 4 },
        .json, .toml, .markdown => .{ .tabs = false, .width = 2 },
        .plain, .shell, .c => .{},
    };
    if (tabs >= spaces) return .{};
    var best: usize = 4;
    for (widths, 0..) |n, w| {
        if (n > widths[best]) best = w;
    }
    return .{ .tabs = false, .width = @intCast(best) };
}
