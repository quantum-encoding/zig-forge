//! Tokens and grammar, POSIX.1-2024 chapter 2. The shell's tokens depend on what has been
//! parsed so far, so there is one pass: the parser asks for tokens as it needs them, and
//! input is read a line at a time and only when a token needs it.
const std = @import("std");
const ast = @import("ast.zig");
const mem = @import("mem.zig");
const Allocator = std.mem.Allocator;
const Word = ast.Word;
const Part = ast.Part;
const Node = ast.Node;

pub const Error = error{ Syntax, OutOfMemory, TooDeep, Interrupted };

pub const Aliases = std.StringHashMapUnmanaged([]const u8);

/// Where more input comes from.
pub const Reader = struct {
    ctx: *anyopaque,
    /// Append the next line, with its newline, to the buffer. False at the end of input.
    more: *const fn (*anyopaque, *std.ArrayList(u8), Allocator) Error!bool,

    fn none(_: *anyopaque, _: *std.ArrayList(u8), _: Allocator) Error!bool {
        return false;
    }
    pub const empty: Reader = .{ .ctx = undefined, .more = none };
};

/// Aliases may expand to aliases; this bounds how much one command can grow.
const max_alias_expansions = 10_000;
const max_fd = 1 << 20;

const Tok = union(enum) {
    eof,
    newline,
    word: Word,
    io_number: i32,
    semi,
    amp,
    pipe,
    and_if,
    or_if,
    dsemi,
    semi_amp,
    lparen,
    rparen,
    redir: ast.Redir.Op,
    /// <<-
    heredoc_strip,
};

const Frame = struct {
    text: []const u8,
    pos: usize,
    parent: ?*Frame,
    alias: []const u8 = "",
};

const Pending = struct { doc: *ast.Heredoc, delim: []const u8, literal: bool, strip: bool };

pub const Parser = struct {
    gpa: Allocator,
    a: Allocator,
    reader: Reader = .empty,
    aliases: ?*const Aliases = null,
    alias_gen: u32 = 0,
    guard: mem.Guard,
    /// Line of the next unread character.
    line: u32 = 1,

    buf: std.ArrayList(u8) = .empty,
    base: Frame = .{ .text = "", .pos = 0, .parent = null },
    top: *Frame = undefined,
    ended: bool = false,

    tok: ?Tok = null,
    tok_line: u32 = 1,
    tok_start: usize = 0,
    /// The alias texts the token began in: their names are not expanded again.
    tok_frame: ?*Frame = null,
    /// The last alias ended in a blank, so the next word is looked up too.
    alias_next: bool = false,
    tok_alias: bool = false,
    expansions: u32 = 0,

    pending: std.ArrayList(Pending) = .empty,
    /// Where `((` was found not to begin arithmetic.
    not_arith: std.AutoHashMapUnmanaged(usize, void) = .empty,

    /// Where in the input the command being read begins.
    began: usize = 0,
    err: []const u8 = "",
    err_line: u32 = 0,
    /// The error is that the input ended too soon.
    incomplete: bool = false,

    /// `gpa` holds the input; the tree goes into the program's arena.
    pub fn init(p: *Parser, gpa: Allocator, guard: mem.Guard) void {
        p.* = .{ .gpa = gpa, .a = gpa, .guard = guard };
        p.top = &p.base;
    }

    pub fn deinit(p: *Parser) void {
        p.buf.deinit(p.gpa);
        p.pending.deinit(p.gpa);
        p.not_arith.deinit(p.gpa);
    }

    /// Parse the text whole, instead of what a reader gives.
    pub fn setText(p: *Parser, text: []const u8) Error!void {
        try p.buf.appendSlice(p.gpa, text);
        p.base.text = p.buf.items;
    }

    /// Forget the rest of the line, after an error at a prompt.
    pub fn reset(p: *Parser) void {
        p.top = &p.base;
        p.buf.clearRetainingCapacity();
        p.base = .{ .text = p.buf.items, .pos = 0, .parent = null };
        p.tok = null;
        p.alias_next = false;
        p.pending.clearRetainingCapacity();
        p.not_arith.clearRetainingCapacity();
        p.err = "";
        p.incomplete = false;
    }

    // ---- Characters ----

    fn fail(p: *Parser, comptime fmt: []const u8, args: anytype) Error {
        if (p.err.len == 0) {
            p.err = try std.fmt.allocPrint(p.a, fmt, args);
            p.err_line = p.line;
        }
        return error.Syntax;
    }

    fn unterminated(p: *Parser, what: []const u8) Error {
        p.incomplete = true;
        return p.fail("unterminated {s}", .{what});
    }

    fn more(p: *Parser) Error!bool {
        if (p.ended) return false;
        const got = try p.reader.more(p.reader.ctx, &p.buf, p.gpa);
        p.base.text = p.buf.items;
        if (!got) p.ended = true;
        return got;
    }

    /// The next character as it is; alias texts that are used up are left behind.
    fn raw(p: *Parser) Error!?u8 {
        while (true) {
            const f = p.top;
            if (f.pos < f.text.len) return f.text[f.pos];
            if (f.parent) |up| {
                if (f.text.len > 0 and isBlank(f.text[f.text.len - 1])) p.alias_next = true;
                p.top = up;
                continue;
            }
            if (!try p.more()) return null;
        }
    }

    fn skip(p: *Parser) void {
        if (p.top.text[p.top.pos] == '\n' and p.top.parent == null) p.line += 1;
        p.top.pos += 1;
    }

    /// The character after the next one, wherever it stands.
    fn second(p: *Parser) Error!?u8 {
        var f: ?*Frame = p.top;
        var skipping: usize = 1;
        while (f) |x| : (f = x.parent) {
            const left = x.text.len - x.pos;
            if (left > skipping) return x.text[x.pos + skipping];
            skipping -= left;
            if (x.parent == null) {
                while (p.base.text.len - p.base.pos <= skipping) if (!try p.more()) return null;
                return p.base.text[p.base.pos + skipping];
            }
        }
        return null;
    }

    /// The next character with line continuations removed.
    fn cur(p: *Parser) Error!?u8 {
        while (true) {
            const c = try p.raw() orelse return null;
            if (c != '\\') return c;
            if (try p.second() != '\n') return c;
            p.skip();
            _ = try p.raw();
            p.skip();
        }
    }

    fn isBlank(c: u8) bool {
        return c == ' ' or c == '\t';
    }

    // ---- Words ----

    const Builder = struct {
        a: Allocator,
        parts: std.ArrayList(Part) = .empty,
        text: std.ArrayList(u8) = .empty,
        quoted: bool = false,

        fn add(b: *Builder, q: bool, c: u8) Error!void {
            if (b.quoted != q) {
                try b.flush();
                b.quoted = q;
            }
            try b.text.append(b.a, c);
        }
        fn flush(b: *Builder) Error!void {
            if (b.text.items.len == 0) return;
            const s = try b.text.toOwnedSlice(b.a);
            try b.parts.append(b.a, if (b.quoted) .{ .quoted = s } else .{ .lit = s });
        }
        fn part(b: *Builder, x: Part) Error!void {
            try b.flush();
            try b.parts.append(b.a, x);
        }
        fn done(b: *Builder) Error!Word {
            try b.flush();
            return b.parts.toOwnedSlice(b.a);
        }
    };

    fn metachar(c: u8) bool {
        return switch (c) {
            ' ', '\t', '\n', ';', '&', '|', '<', '>', '(', ')' => true,
            else => false,
        };
    }

    const Ctx = enum {
        /// An ordinary word, up to a metacharacter.
        word,
        /// The word of ${x-word}, up to the closing brace.
        brace,
        /// The same, inside double quotes.
        brace_quoted,
        /// Up to the closing quote.
        dquote,
        /// The whole text: a here-document or a prompt.
        doc,
        /// Up to the `))`.
        arith,
    };

    fn lexUntil(p: *Parser, ctx: Ctx) Error!Word {
        try p.guard.check();
        var b: Builder = .{ .a = p.a };
        const q = switch (ctx) {
            .word, .brace => false,
            else => true,
        };
        var depth: usize = 0;
        // What may turn out to be commands can have parentheses in quotes.
        var hidden: u8 = 0;
        while (true) {
            const c = try p.cur() orelse switch (ctx) {
                .word, .doc => break,
                .brace, .brace_quoted => return p.unterminated("${"),
                .dquote => return p.unterminated("quoted string"),
                .arith => return p.unterminated("$(("),
            };
            switch (ctx) {
                .word => if (metachar(c)) break,
                .brace, .brace_quoted => if (c == '}') {
                    p.skip();
                    break;
                },
                .dquote => if (c == '"') {
                    p.skip();
                    break;
                },
                .doc => {},
                .arith => if (c == '\'' or c == '"') {
                    if (hidden == 0) hidden = c else if (hidden == c) hidden = 0;
                } else if (hidden == 0) switch (c) {
                    '(' => depth += 1,
                    ')' => {
                        if (depth == 0) {
                            p.skip();
                            const n = try p.cur() orelse return p.unterminated("$((");
                            if (n != ')') return p.fail("missing '))'", .{});
                            p.skip();
                            break;
                        }
                        depth -= 1;
                    },
                    else => {},
                },
            }
            p.skip();
            switch (c) {
                '\\' => {
                    const n = try p.raw() orelse {
                        try b.add(q, '\\');
                        continue;
                    };
                    const escapes = switch (ctx) {
                        .word, .brace => true,
                        .dquote => n == '$' or n == '`' or n == '"' or n == '\\',
                        .brace_quoted => n == '$' or n == '`' or n == '"' or n == '\\' or n == '}',
                        .doc, .arith => n == '$' or n == '`' or n == '\\',
                    };
                    if (escapes) {
                        p.skip();
                        try b.add(true, n);
                    } else try b.add(true, '\\');
                },
                '\'' => {
                    if (q) {
                        try b.add(true, c);
                        continue;
                    }
                    try b.flush();
                    b.quoted = true;
                    while (true) {
                        const n = try p.raw() orelse return p.unterminated("quoted string");
                        p.skip();
                        if (n == '\'') break;
                        try b.text.append(p.a, n);
                    }
                    if (b.text.items.len == 0) try b.part(.{ .quoted = "" });
                },
                '"' => switch (ctx) {
                    .word, .brace => {
                        const inner = try p.lexUntil(.dquote);
                        try b.flush();
                        if (inner.len == 0) try b.part(.{ .quoted = "" }) else try b.parts.appendSlice(p.a, inner);
                    },
                    // Within "${x-...}" it is all quoted already; these protect a brace.
                    .brace_quoted => {
                        try b.flush();
                        try b.parts.appendSlice(p.a, try p.lexUntil(.dquote));
                    },
                    .arith => {},
                    else => try b.add(true, c),
                },
                '$' => try p.dollar(&b, q),
                '`' => try p.backquote(&b, q, ctx == .dquote or ctx == .brace_quoted or ctx == .doc),
                else => try b.add(q, c),
            }
        }
        return b.done();
    }

    fn isSpecial(c: u8) bool {
        return switch (c) {
            '@', '*', '#', '?', '-', '$', '!' => true,
            else => false,
        };
    }

    /// What follows a `$`.
    fn dollar(p: *Parser, b: *Builder, q: bool) Error!void {
        const c = try p.cur() orelse return b.add(q, '$');
        if (c == '(') {
            p.skip();
            return p.parenthesised(b, q);
        }
        if (c == '{') {
            p.skip();
            return b.part(.{ .param = try p.braces(q) });
        }
        if (c == '\'' and !q) {
            p.skip();
            return p.dollarQuote(b);
        }
        const param = try p.a.create(ast.Param);
        if (ast.nameStart(c)) {
            param.* = .{ .name = try p.name(), .quoted = q };
        } else if (std.ascii.isDigit(c) or isSpecial(c)) {
            p.skip();
            param.* = .{ .name = try p.a.dupe(u8, &.{c}), .quoted = q };
        } else return b.add(q, '$');
        return b.part(.{ .param = param });
    }

    fn name(p: *Parser) Error![]const u8 {
        var s: std.ArrayList(u8) = .empty;
        while (try p.cur()) |c| {
            if (!ast.nameChar(c)) break;
            p.skip();
            try s.append(p.a, c);
        }
        return s.items;
    }

    /// ${...}, after the opening brace.
    fn braces(p: *Parser, q: bool) Error!*ast.Param {
        try p.guard.check();
        const r = try p.a.create(ast.Param);
        r.* = .{ .name = "", .quoted = q };
        var c = try p.cur() orelse return p.unterminated("${");
        if (c == '#') {
            // ${#x} is a length, ${#} and ${#-x} are about $#.
            p.skip();
            const n = try p.cur() orelse return p.unterminated("${");
            const after = try p.second();
            const length = ast.nameStart(n) or std.ascii.isDigit(n) or (isSpecial(n) and after == '}');
            if (!length) {
                r.name = "#";
                return p.operator(r, q);
            }
            r.op = .length;
            c = n;
        }
        if (ast.nameStart(c)) {
            r.name = try p.name();
        } else if (std.ascii.isDigit(c)) {
            var s: std.ArrayList(u8) = .empty;
            while (try p.cur()) |d| {
                if (!std.ascii.isDigit(d)) break;
                p.skip();
                try s.append(p.a, d);
            }
            r.name = s.items;
        } else if (isSpecial(c)) {
            p.skip();
            r.name = try p.a.dupe(u8, &.{c});
        } else return p.badSubstitution(r);
        if (r.op == .length) {
            if (try p.cur() != '}') return p.badSubstitution(r);
            p.skip();
            return r;
        }
        return p.operator(r, q);
    }

    /// Not an expansion this shell has: an error when it is expanded, as in other shells.
    fn badSubstitution(p: *Parser, r: *ast.Param) Error!*ast.Param {
        r.op = .bad;
        _ = try p.lexUntil(if (r.quoted) .brace_quoted else .brace);
        return r;
    }

    fn operator(p: *Parser, r: *ast.Param, q: bool) Error!*ast.Param {
        var c = try p.cur() orelse return p.unterminated("${");
        if (c == '}') {
            p.skip();
            return r;
        }
        if (c == ':') {
            p.skip();
            r.colon = true;
            c = try p.cur() orelse return p.unterminated("${");
        }
        r.op = switch (c) {
            '-' => .minus,
            '+' => .plus,
            '=' => .assign,
            '?' => .question,
            '#' => .prefix_min,
            '%' => .suffix_min,
            else => return p.badSubstitution(r),
        };
        const pattern = c == '#' or c == '%';
        if (pattern and r.colon) return p.badSubstitution(r);
        p.skip();
        if (pattern and try p.cur() == c) {
            p.skip();
            r.op = if (c == '#') .prefix_max else .suffix_max;
        }
        // A pattern's quotes mean what they do outside the double quotes.
        r.word = try p.lexUntil(if (q and !pattern) .brace_quoted else .brace);
        r.word = try tildes(p.a, r.word, false);
        return r;
    }

    fn dollarQuote(p: *Parser, b: *Builder) Error!void {
        try b.flush();
        b.quoted = true;
        var ended = false;
        // After \0 or \x00 the rest of the string is dropped.
        var cut = false;
        while (!ended) {
            const c = try p.raw() orelse return p.unterminated("quoted string");
            p.skip();
            var out: [4]u8 = undefined;
            var n: usize = 1;
            out[0] = c;
            if (c == '\'') break;
            if (c == '\\') {
                const e = try p.raw() orelse return p.unterminated("quoted string");
                p.skip();
                switch (e) {
                    'a' => out[0] = 7,
                    'b' => out[0] = 8,
                    'e', 'E' => out[0] = 27,
                    'f' => out[0] = 12,
                    'n' => out[0] = '\n',
                    'r' => out[0] = '\r',
                    't' => out[0] = '\t',
                    'v' => out[0] = 11,
                    '\\', '\'', '"', '?' => out[0] = e,
                    'c' => {
                        const k = try p.raw() orelse return p.unterminated("quoted string");
                        p.skip();
                        if (k == '\\' and try p.raw() == '\\') p.skip();
                        out[0] = if (k == '?') 0x7F else k & 0x1F;
                    },
                    'x' => {
                        const v = try p.digits(16, 2);
                        if (v.n == 0) {
                            out[0..2].* = "\\x".*;
                            n = 2;
                        } else out[0] = @truncate(v.value);
                    },
                    'u', 'U' => {
                        const v = try p.digits(16, if (e == 'u') 4 else 8);
                        const cp = std.math.cast(u21, v.value) orelse 0xFFFD;
                        n = std.unicode.utf8Encode(cp, &out) catch blk: {
                            out[0..3].* = "\u{FFFD}".*;
                            break :blk 3;
                        };
                    },
                    '0'...'7' => {
                        p.top.pos -= 1;
                        const v = try p.digits(8, 3);
                        out[0] = @truncate(v.value);
                    },
                    else => {
                        out[0] = '\\';
                        out[1] = e;
                        n = 2;
                    },
                }
                if (out[0] == 0) cut = true;
            }
            if (!cut) try b.text.appendSlice(p.a, out[0..n]);
            ended = false;
        }
        if (b.text.items.len == 0) try b.part(.{ .quoted = "" });
    }

    fn digits(p: *Parser, base: u8, max: usize) Error!struct { value: u32, n: usize } {
        var v: u32 = 0;
        var n: usize = 0;
        while (n < max) : (n += 1) {
            const c = try p.raw() orelse break;
            const d = std.fmt.charToDigit(c, base) catch break;
            p.skip();
            v = v *% base +% d;
        }
        return .{ .value = v, .n = n };
    }

    const Saved = struct { top: *Frame, positions: []usize, line: u32, alias_next: bool };

    fn save(p: *Parser) Error!Saved {
        var positions: std.ArrayList(usize) = .empty;
        var f: ?*Frame = p.top;
        while (f) |x| : (f = x.parent) try positions.append(p.a, x.pos);
        return .{ .top = p.top, .positions = positions.items, .line = p.line, .alias_next = p.alias_next };
    }

    fn restore(p: *Parser, s: Saved) void {
        p.top = s.top;
        p.line = s.line;
        p.alias_next = s.alias_next;
        var f: ?*Frame = p.top;
        for (s.positions) |pos| {
            f.?.pos = pos;
            f = f.?.parent;
        }
    }

    /// Names a position in the input: alias texts stay where they are, the input may move.
    fn place(p: *Parser) usize {
        return p.top.pos + if (p.top.parent == null) 0 else @intFromPtr(p.top.text.ptr);
    }

    /// $(...) or $((...)), after the first parenthesis.
    fn parenthesised(p: *Parser, b: *Builder, q: bool) Error!void {
        try p.guard.check();
        if (try p.cur() == '(' and !p.not_arith.contains(p.place())) {
            const at = p.place();
            const s = try p.save();
            p.skip();
            if (p.lexUntil(.arith)) |w| {
                return b.part(.{ .arith = .{ .word = w, .quoted = q } });
            } else |e| {
                // $( (cmd) ) written without the space.
                if (e != error.Syntax or p.incomplete) return e;
                p.err = "";
                p.restore(s);
                try p.not_arith.put(p.gpa, at, {});
            }
        }
        const frame = p.top;
        const start = frame.pos;
        const line = p.line;
        // In double quotes the end is found without aliases, which come in when it runs.
        const aliases = p.aliases;
        const plainly = q and frame == p.top and aliases != null and aliases.?.count() > 0;
        if (plainly) p.aliases = null;
        defer p.aliases = aliases;
        const inner = try p.nested();
        const sub = try p.a.create(ast.CmdSub);
        sub.* = .{
            .body = inner,
            .text = if (frame == p.top) try p.a.dupe(u8, frame.text[start .. frame.pos - 1]) else null,
            .alias_gen = if (plainly) ast.CmdSub.stale else p.alias_gen,
            .line = line,
            .quoted = q,
        };
        return b.part(.{ .cmdsub = sub });
    }

    /// The commands of $(...), and the closing parenthesis.
    fn nested(p: *Parser) Error!*ast.Program {
        // The word this is part of has a token under way, and perhaps here-documents to come.
        const outer = .{ p.tok, p.tok_line, p.tok_start, p.tok_frame, p.tok_alias, p.pending };
        p.tok = null;
        p.pending = .empty;
        defer {
            p.pending.deinit(p.gpa);
            p.tok, p.tok_line, p.tok_start, p.tok_frame, p.tok_alias, p.pending = outer;
        }
        const root = try p.compoundList();
        const t = try p.peek();
        if (t != .rparen) {
            if (t == .eof) return p.unterminated("$(");
            return p.unexpected(t);
        }
        const prog = try p.a.create(ast.Program);
        prog.* = .{ .arena = undefined, .root = root, .nested = true };
        return prog;
    }

    fn backquote(p: *Parser, b: *Builder, q: bool, dq: bool) Error!void {
        const line = p.line;
        var text: std.ArrayList(u8) = .empty;
        while (true) {
            const c = try p.raw() orelse return p.unterminated("`");
            p.skip();
            if (c == '`') break;
            if (c == '\\') {
                const n = try p.raw() orelse return p.unterminated("`");
                if (n == '\\' or n == '$' or n == '`' or (dq and n == '"')) {
                    p.skip();
                    try text.append(p.a, n);
                    continue;
                }
            }
            try text.append(p.a, c);
        }
        try p.guard.check();
        var sub: Parser = undefined;
        sub.init(p.gpa, p.guard);
        defer sub.deinit();
        sub.a = p.a;
        sub.aliases = p.aliases;
        sub.alias_gen = p.alias_gen;
        sub.line = line;
        try sub.setText(text.items);
        const root = sub.wholeText() catch |e| {
            p.err = sub.err;
            p.err_line = sub.err_line;
            return e;
        };
        const prog = try p.a.create(ast.Program);
        prog.* = .{ .arena = undefined, .root = root, .nested = true };
        const x = try p.a.create(ast.CmdSub);
        x.* = .{ .body = prog, .text = text.items, .alias_gen = p.alias_gen, .line = line, .quoted = q };
        return b.part(.{ .cmdsub = x });
    }

    fn wholeText(p: *Parser) Error!?*const Node {
        const root = try p.compoundList();
        const t = try p.peek();
        if (t != .eof) return p.unexpected(t);
        return root;
    }

    /// A here-document's body, a prompt or $PS4: text with expansions and no quotes.
    pub fn docText(p: *Parser) Error!Word {
        return p.lexUntil(.doc);
    }

    /// Mark the tilde-prefixes of a word; in an assignment they may follow any colon.
    fn tildes(a: Allocator, w: Word, colons: bool) Error!Word {
        var any = false;
        for (w) |x| if (x == .lit and std.mem.indexOfScalar(u8, x.lit, '~') != null) {
            any = true;
        };
        if (!any) return w;
        var out: std.ArrayList(Part) = .empty;
        for (w, 0..) |x, i| {
            if (x != .lit) {
                try out.append(a, x);
                continue;
            }
            const s = x.lit;
            var from: usize = 0;
            var at: usize = 0;
            while (at < s.len) : (at += 1) {
                const starts = (at == 0 and i == 0) or (colons and at > 0 and s[at - 1] == ':');
                if (s[at] != '~' or !starts) continue;
                var end = at + 1;
                while (end < s.len and s[end] != '/' and !(colons and s[end] == ':')) end += 1;
                // The name must be all there, unquoted.
                if (end == s.len and i + 1 < w.len) continue;
                if (at > from) try out.append(a, .{ .lit = s[from..at] });
                try out.append(a, .{ .tilde = s[at + 1 .. end] });
                from = end;
                at = end - 1;
            }
            if (from < s.len) try out.append(a, .{ .lit = s[from..] });
        }
        return out.items;
    }

    // ---- Tokens ----

    fn peek(p: *Parser) Error!Tok {
        if (p.tok) |t| return t;
        const t = try p.lex();
        p.tok = t;
        return t;
    }

    fn take(p: *Parser) void {
        p.tok = null;
    }

    fn lex(p: *Parser) Error!Tok {
        while (try p.cur()) |c| {
            if (isBlank(c)) {
                p.skip();
            } else if (c == '#') {
                while (try p.raw()) |x| {
                    if (x == '\n') break;
                    p.skip();
                }
            } else break;
        }
        const first = try p.cur();
        p.tok_alias = p.alias_next;
        p.alias_next = false;
        p.tok_line = p.line;
        p.tok_start = p.base.pos;
        p.tok_frame = p.top;
        const c = first orelse return .eof;
        switch (c) {
            '\n' => {
                p.skip();
                try p.heredocs();
                return .newline;
            },
            ';' => {
                p.skip();
                if (try p.follow(';')) return .dsemi;
                if (try p.follow('&')) return .semi_amp;
                return .semi;
            },
            '&' => {
                p.skip();
                return if (try p.follow('&')) .and_if else .amp;
            },
            '|' => {
                p.skip();
                return if (try p.follow('|')) .or_if else .pipe;
            },
            '(' => {
                p.skip();
                return .lparen;
            },
            ')' => {
                p.skip();
                return .rparen;
            },
            '<' => {
                p.skip();
                if (try p.follow('<')) return if (try p.follow('-')) .heredoc_strip else .{ .redir = .heredoc };
                if (try p.follow('&')) return .{ .redir = .dup_in };
                if (try p.follow('>')) return .{ .redir = .rdwr };
                return .{ .redir = .in };
            },
            '>' => {
                p.skip();
                if (try p.follow('>')) return .{ .redir = .append };
                if (try p.follow('&')) return .{ .redir = .dup_out };
                if (try p.follow('|')) return .{ .redir = .clobber };
                return .{ .redir = .out };
            },
            else => {},
        }
        const w = try p.lexUntil(.word);
        if (w.len == 1 and w[0] == .lit and std.ascii.isDigit(w[0].lit[0])) {
            const n = try p.cur();
            if (n == '<' or n == '>') digits: {
                for (w[0].lit) |d| if (!std.ascii.isDigit(d)) break :digits;
                const fd = std.fmt.parseInt(i32, w[0].lit, 10) catch max_fd;
                if (fd >= max_fd) return p.fail("{s}: bad file descriptor number", .{clip(w[0].lit)});
                return .{ .io_number = fd };
            }
        }
        return .{ .word = w };
    }

    fn follow(p: *Parser, c: u8) Error!bool {
        if (try p.cur() != c) return false;
        p.skip();
        return true;
    }

    fn plain(t: Tok) ?[]const u8 {
        return switch (t) {
            .word => |w| if (w.len == 1 and w[0] == .lit) w[0].lit else null,
            else => null,
        };
    }

    /// Replace the token by its alias's text, if it is one. The caller then peeks again.
    fn expandAlias(p: *Parser) Error!bool {
        const t = p.tok orelse return false;
        const table = p.aliases orelse return false;
        const word = plain(t) orelse return false;
        const text = table.get(word) orelse return false;
        var f = p.tok_frame;
        while (f) |x| : (f = x.parent) if (x.parent != null and std.mem.eql(u8, x.alias, word)) return false;
        p.expansions += 1;
        if (p.expansions > max_alias_expansions) return p.fail("too many alias substitutions", .{});
        // An alias text the token ended still counts for what comes out of this one.
        const frame = try p.a.create(Frame);
        frame.* = .{ .text = try p.a.dupe(u8, text), .pos = 0, .parent = p.top, .alias = word };
        p.top = frame;
        // What an argument's alias yields is looked up as the argument was.
        p.alias_next = p.tok_alias;
        p.tok = null;
        return true;
    }

    /// The next token where a command may begin: reserved words first, then aliases.
    fn command(p: *Parser) Error!Tok {
        while (true) {
            const t = try p.peek();
            if (plain(t)) |s| {
                if (reserved.has(s)) return t;
                if (try p.expandAlias()) continue;
            }
            return t;
        }
    }

    /// The next token elsewhere: an alias is looked up only after one that ended in a blank.
    fn argument(p: *Parser) Error!Tok {
        while (true) {
            const t = try p.peek();
            if (p.tok_alias and try p.expandAlias()) continue;
            return t;
        }
    }

    /// The next token where the grammar has a place for one reserved word: that word is not
    /// looked up. `anywhere` looks up others whatever came before.
    fn argumentOr(p: *Parser, word: []const u8, anywhere: bool) Error!Tok {
        while (true) {
            const t = try p.peek();
            if (isWord(t, word) or isWord(t, "do")) return t;
            if ((anywhere or p.tok_alias) and try p.expandAlias()) continue;
            return t;
        }
    }

    const reserved = std.StaticStringMap(void).initComptime(.{
        .{"if"},   .{"then"}, .{"else"}, .{"elif"}, .{"fi"}, .{"do"}, .{"done"}, .{"case"}, .{"esac"}, .{"while"}, .{"until"}, .{"for"},
        .{"{"},    .{"}"},    .{"!"},
    });

    fn isWord(t: Tok, s: []const u8) bool {
        return std.mem.eql(u8, plain(t) orelse return false, s);
    }

    /// Words that end a list.
    const closers = std.StaticStringMap(void).initComptime(.{
        .{"then"}, .{"else"}, .{"elif"}, .{"fi"}, .{"do"}, .{"done"}, .{"esac"}, .{"}"},
    });

    fn clip(s: []const u8) []const u8 {
        return s[0..@min(s.len, 60)];
    }

    fn unexpected(p: *Parser, t: Tok) Error {
        p.err_line = p.tok_line;
        switch (t) {
            .eof => {
                p.incomplete = true;
                return p.fail("syntax error: unexpected end of file", .{});
            },
            .word => return p.fail("syntax error: \"{s}\" unexpected", .{clip(plain(t) orelse "word")}),
            else => return p.fail("syntax error: \"{s}\" unexpected", .{switch (t) {
                .newline => "newline",
                .semi => ";",
                .amp => "&",
                .pipe => "|",
                .and_if => "&&",
                .or_if => "||",
                .dsemi => ";;",
                .semi_amp => ";&",
                .lparen => "(",
                .rparen => ")",
                .io_number, .redir, .heredoc_strip => "redirection",
                .eof, .word => unreachable,
            }}),
        }
    }

    fn expect(p: *Parser, s: []const u8) Error!void {
        const t = try p.command();
        if (isWord(t, s)) return p.take();
        if (t == .eof) {
            p.incomplete = true;
            return p.fail("syntax error: unexpected end of file (expecting \"{s}\")", .{s});
        }
        return p.unexpected(t);
    }

    // ---- Grammar ----

    /// One complete command: everything up to the newline that ends it. null at the end of
    /// input. The tree goes into `prog`.
    pub fn next(p: *Parser, prog: *ast.Program) Error!bool {
        p.a = prog.arena.allocator();
        p.tok = null;
        p.expansions = 0;
        p.not_arith.clearRetainingCapacity();
        // What has been parsed is not needed again.
        if (p.top == &p.base and p.base.pos > 0) {
            const left = p.buf.items.len - p.base.pos;
            if (left == 0 or p.base.pos > 64 * 1024) {
                std.mem.copyForwards(u8, p.buf.items[0..left], p.buf.items[p.base.pos..]);
                p.buf.shrinkRetainingCapacity(left);
                p.base.pos = 0;
                p.base.text = p.buf.items;
            }
        }
        const from = p.base.pos;
        p.began = from;
        const t = try p.command();
        if (t == .eof) return false;
        if (t == .newline) {
            p.take();
            return true;
        }
        prog.root = try p.list(false);
        const end = try p.peek();
        switch (end) {
            .newline => p.take(),
            .eof => try p.heredocs(),
            else => return p.unexpected(end),
        }
        prog.text = try p.a.dupe(u8, p.base.text[from..p.base.pos]);
        rebase(@constCast(prog.root.?), from);
        return true;
    }

    /// Spans count from the program's own text.
    fn rebase(n: *Node, from: usize) void {
        if (from == 0) return;
        const f: u32 = @intCast(from);
        switch (n.*) {
            .list => |items| for (@constCast(items)) |*i| {
                i.span.start -|= f;
                i.span.end -|= f;
                rebase(@constCast(i.node), from);
            },
            .pipeline => |*x| {
                x.span.start -|= f;
                x.span.end -|= f;
                for (x.cmds) |c| rebase(@constCast(c), from);
            },
            .and_or => |x| {
                rebase(@constCast(x.first), from);
                for (x.rest) |l| rebase(@constCast(l.node), from);
            },
            .subshell, .brace, .redirected => |x| rebase(@constCast(x.body), from),
            .@"if" => |x| {
                rebase(@constCast(x.cond), from);
                rebase(@constCast(x.then), from);
                if (x.@"else") |e| rebase(@constCast(e), from);
            },
            .loop => |x| {
                rebase(@constCast(x.cond), from);
                rebase(@constCast(x.body), from);
            },
            .@"for" => |x| rebase(@constCast(x.body), from),
            .case => |x| for (x.items) |i| if (i.body) |b| rebase(@constCast(b), from),
            .function => |x| rebase(@constCast(x.body), from),
            .simple => {},
        }
    }

    fn node(p: *Parser, n: Node) Error!*const Node {
        const x = try p.a.create(Node);
        x.* = n;
        return x;
    }

    fn newlines(p: *Parser) Error!void {
        while (try p.command() == .newline) p.take();
    }

    /// Lists over lines, up to a word or operator that cannot begin a command.
    fn compoundList(p: *Parser) Error!?*const Node {
        try p.newlines();
        const t = try p.command();
        if (endsList(t)) return null;
        return try p.list(true);
    }

    fn body(p: *Parser) Error!*const Node {
        return try p.compoundList() orelse p.unexpected(try p.peek());
    }

    fn endsList(t: Tok) bool {
        return switch (t) {
            .eof, .rparen, .dsemi, .semi_amp => true,
            else => if (plain(t)) |s| closers.has(s) else false,
        };
    }

    fn list(p: *Parser, multiline: bool) Error!*const Node {
        try p.guard.check();
        var items: std.ArrayList(ast.Item) = .empty;
        while (true) {
            _ = try p.command();
            const start = p.tok_start;
            const n = try p.andOr();
            const t = try p.peek();
            const span: ast.Span = .{ .start = @intCast(start), .end = @intCast(@max(start, p.tok_start)) };
            var separated = false;
            if (t == .amp or t == .semi) {
                p.take();
                separated = true;
            }
            try items.append(p.a, .{ .node = n, .background = t == .amp, .span = span });
            var after = try p.command();
            // The newline may come out of an alias.
            if (multiline and after == .newline) {
                try p.newlines();
                separated = true;
                after = try p.command();
            }
            if (!separated or after == .newline or endsList(after)) break;
        }
        if (items.items.len == 1 and !items.items[0].background) return items.items[0].node;
        return p.node(.{ .list = items.items });
    }

    fn andOr(p: *Parser) Error!*const Node {
        const first = try p.pipeline();
        var rest: std.ArrayList(ast.Link) = .empty;
        while (true) {
            const t = try p.peek();
            if (t != .and_if and t != .or_if) break;
            p.take();
            try p.newlines();
            try rest.append(p.a, .{ .is_and = t == .and_if, .node = try p.pipeline() });
        }
        if (rest.items.len == 0) return first;
        return p.node(.{ .and_or = .{ .first = first, .rest = rest.items } });
    }

    fn pipeline(p: *Parser) Error!*const Node {
        var negate = false;
        const start_tok = try p.command();
        const start = p.tok_start;
        if (isWord(start_tok, "!")) {
            p.take();
            negate = true;
        }
        const first = try p.commandNode();
        if (!negate and try p.peek() != .pipe) return first;
        var cmds: std.ArrayList(*const Node) = .empty;
        try cmds.append(p.a, first);
        while (try p.peek() == .pipe) {
            p.take();
            try p.newlines();
            try cmds.append(p.a, try p.commandNode());
        }
        _ = try p.peek();
        return p.node(.{ .pipeline = .{
            .cmds = cmds.items,
            .negate = negate,
            .span = .{ .start = @intCast(start), .end = @intCast(@max(start, p.tok_start)) },
        } });
    }

    fn commandNode(p: *Parser) Error!*const Node {
        try p.guard.check();
        const t = try p.command();
        const line = p.tok_line;
        if (t == .lparen) {
            p.take();
            const b = try p.body();
            const e = try p.peek();
            if (e != .rparen) return p.unexpected(e);
            p.take();
            return p.node(.{ .subshell = .{ .body = b, .redirs = try p.redirections(), .line = line } });
        }
        const s = plain(t) orelse return p.simple();
        if (!reserved.has(s)) return p.simple();
        if (closers.has(s) or s[0] == '!') return p.unexpected(t);
        p.take();
        if (s[0] == '{') {
            const b = try p.body();
            try p.expect("}");
            return p.node(.{ .brace = .{ .body = b, .redirs = try p.redirections(), .line = line } });
        }
        const n = if (std.mem.eql(u8, s, "if"))
            try p.ifClause()
        else if (std.mem.eql(u8, s, "for"))
            try p.forClause(line)
        else if (std.mem.eql(u8, s, "case"))
            try p.caseClause(line)
        else blk: {
            const cond = try p.body();
            break :blk try p.node(.{ .loop = .{ .cond = cond, .body = try p.doGroup(), .until = s[0] == 'u' } });
        };
        const r = try p.redirections();
        if (r.len == 0) return n;
        return p.node(.{ .redirected = .{ .body = n, .redirs = r, .line = line } });
    }

    fn doGroup(p: *Parser) Error!*const Node {
        try p.expect("do");
        const b = try p.body();
        try p.expect("done");
        return b;
    }

    fn ifClause(p: *Parser) Error!*const Node {
        try p.guard.check();
        const cond = try p.body();
        try p.expect("then");
        const then = try p.body();
        const t = try p.command();
        var other: ?*const Node = null;
        if (isWord(t, "elif")) {
            p.take();
            other = try p.ifClause();
        } else {
            if (isWord(t, "else")) {
                p.take();
                other = try p.body();
            }
            try p.expect("fi");
        }
        return p.node(.{ .@"if" = .{ .cond = cond, .then = then, .@"else" = other } });
    }

    fn forClause(p: *Parser, line: u32) Error!*const Node {
        const n = plain(try p.argument()) orelse return p.fail("syntax error: bad for loop variable", .{});
        if (!ast.isName(n)) return p.fail("syntax error: bad for loop variable", .{});
        p.take();
        var words: ?[]const Word = null;
        var t = try p.argumentOr("in", false);
        if (t == .semi) {
            p.take();
        } else {
            while (t == .newline) {
                p.take();
                t = try p.argumentOr("in", false);
            }
            if (isWord(t, "in")) {
                p.take();
                var l: std.ArrayList(Word) = .empty;
                while (true) {
                    const x = try p.argument();
                    if (x != .word) {
                        if (x != .semi and x != .newline) return p.unexpected(x);
                        p.take();
                        break;
                    }
                    p.take();
                    try l.append(p.a, try tildes(p.a, x.word, false));
                }
                words = l.items;
            }
        }
        while (try p.argumentOr("do", true) == .newline) p.take();
        return p.node(.{ .@"for" = .{ .name = n, .words = words, .body = try p.doGroup(), .line = line } });
    }

    fn caseClause(p: *Parser, line: u32) Error!*const Node {
        const w = try p.argument();
        if (w != .word) return p.unexpected(w);
        p.take();
        var t = try p.argumentOr("in", false);
        while (t == .newline) {
            p.take();
            t = try p.argumentOr("in", false);
        }
        if (!isWord(t, "in")) return p.unexpected(t);
        p.take();
        var items: std.ArrayList(ast.CaseItem) = .empty;
        while (true) {
            t = try p.argument();
            while (t == .newline) {
                p.take();
                t = try p.argument();
            }
            if (isWord(t, "esac")) break;
            if (t == .lparen) {
                p.take();
                t = try p.argument();
            }
            var pats: std.ArrayList(Word) = .empty;
            while (true) {
                if (t != .word) return p.unexpected(t);
                p.take();
                try pats.append(p.a, try tildes(p.a, t.word, false));
                t = try p.argument();
                if (t != .pipe) break;
                p.take();
                t = try p.argument();
            }
            if (t != .rparen) return p.unexpected(t);
            p.take();
            const b = try p.compoundList();
            t = try p.command();
            try items.append(p.a, .{ .patterns = pats.items, .body = b, .fallthrough = t == .semi_amp });
            if (t != .dsemi and t != .semi_amp) break;
            p.take();
        }
        try p.expect("esac");
        return p.node(.{ .case = .{ .word = try tildes(p.a, w.word, false), .items = items.items, .line = line } });
    }

    fn redirections(p: *Parser) Error![]const ast.Redir {
        var l: std.ArrayList(ast.Redir) = .empty;
        while (try p.redirection(try p.argument())) |r| try l.append(p.a, r);
        return l.items;
    }

    fn redirection(p: *Parser, first: Tok) Error!?ast.Redir {
        var t = first;
        var fd: i32 = -1;
        if (t == .io_number) {
            fd = t.io_number;
            p.take();
            t = try p.peek();
        }
        const op: ast.Redir.Op = switch (t) {
            .redir => |o| o,
            .heredoc_strip => .heredoc,
            else => return null,
        };
        p.take();
        const w = try p.argument();
        if (w != .word) return p.unexpected(w);
        p.take();
        if (op != .heredoc) return .{ .fd = fd, .op = op, .target = try tildes(p.a, w.word, false) };
        const doc = try p.a.create(ast.Heredoc);
        doc.* = .{ .body = &.{} };
        var delim: std.ArrayList(u8) = .empty;
        var literal = false;
        for (w.word) |x| switch (x) {
            .lit => |s| try delim.appendSlice(p.a, s),
            .quoted => |s| {
                literal = true;
                try delim.appendSlice(p.a, s);
            },
            else => return p.fail("syntax error: expansion in here-document delimiter", .{}),
        };
        try p.pending.append(p.gpa, .{ .doc = doc, .delim = delim.items, .literal = literal, .strip = t == .heredoc_strip });
        return .{ .fd = fd, .op = op, .target = w.word, .doc = doc };
    }

    /// The bodies of the here-documents named on the line that just ended.
    fn heredocs(p: *Parser) Error!void {
        const docs = p.pending;
        if (docs.items.len == 0) return;
        p.pending = .empty;
        defer {
            var d = docs;
            d.deinit(p.gpa);
        }
        for (docs.items) |d| {
            var text: std.ArrayList(u8) = .empty;
            const line = p.line;
            while (true) {
                const from = text.items.len;
                if (!try p.docLine(&text, d)) break;
                const l = std.mem.trimEnd(u8, text.items[from..], "\n");
                if (std.mem.eql(u8, l, d.delim)) {
                    text.shrinkRetainingCapacity(from);
                    break;
                }
            }
            if (d.literal) {
                const w = try p.a.alloc(Part, 1);
                w[0] = .{ .quoted = text.items };
                d.doc.body = w;
                continue;
            }
            var sub: Parser = undefined;
            sub.init(p.gpa, p.guard);
            defer sub.deinit();
            sub.a = p.a;
            sub.aliases = p.aliases;
            sub.alias_gen = p.alias_gen;
            sub.line = line;
            try sub.setText(text.items);
            d.doc.body = sub.lexUntil(.doc) catch |e| {
                p.err = sub.err;
                p.err_line = sub.err_line;
                return e;
            };
        }
    }

    /// One line of a here-document; with expansions, a line goes on after a backslash.
    fn docLine(p: *Parser, text: *std.ArrayList(u8), d: Pending) Error!bool {
        var any = false;
        while (true) {
            if (d.strip) while (try p.raw() == '\t') {
                p.skip();
                any = true;
            };
            var slashes: usize = 0;
            while (true) {
                const c = try p.raw() orelse return any;
                any = true;
                p.skip();
                if (c == '\n' and !d.literal and slashes % 2 == 1) {
                    text.shrinkRetainingCapacity(text.items.len - 1);
                    break;
                }
                try text.append(p.a, c);
                if (c == '\n') return true;
                slashes = if (c == '\\') slashes + 1 else 0;
            }
        }
    }

    const declarations = std.StaticStringMap(void).initComptime(.{ .{"export"}, .{"readonly"}, .{"local"} });

    fn simple(p: *Parser) Error!*const Node {
        var assigns: std.ArrayList(ast.Assign) = .empty;
        var args: std.ArrayList(ast.Arg) = .empty;
        var redirs: std.ArrayList(ast.Redir) = .empty;
        const line = p.tok_line;
        var decl = false;
        var undecided = true;
        while (true) {
            const t = if (args.items.len == 0) try p.commandWord(assigns.items.len + redirs.items.len > 0) else try p.argument();
            if (try p.redirection(t)) |r| {
                try redirs.append(p.a, r);
                continue;
            }
            if (t == .lparen and args.items.len == 1 and assigns.items.len == 0 and redirs.items.len == 0) {
                const n = if (args.items[0].word.len == 1 and args.items[0].word[0] == .lit) args.items[0].word[0].lit else "";
                p.take();
                const close = try p.argument();
                if (close != .rparen) return p.unexpected(close);
                p.take();
                if (!ast.isName(n)) return p.fail("syntax error: bad function name", .{});
                try p.newlines();
                const b = try p.command();
                if (b != .lparen and !(plain(b) != null and reserved.has(plain(b).?))) return p.unexpected(b);
                return p.node(.{ .function = .{ .name = n, .body = try p.commandNode() } });
            }
            if (t != .word) break;
            p.take();
            const w = t.word;
            const eq = assignment(w);
            if (args.items.len == 0) {
                if (eq) |n| {
                    try assigns.append(p.a, .{ .name = w[0].lit[0..n], .value = try p.valueOf(w, n) });
                    continue;
                }
            } else if (decl) if (eq) |n| {
                const v = try p.valueOf(w, n);
                const whole = try p.a.alloc(Part, v.len + 1);
                whole[0] = .{ .lit = w[0].lit[0 .. n + 1] };
                @memcpy(whole[1..], v);
                try args.append(p.a, .{ .word = whole, .decl = true });
                continue;
            };
            if (undecided) {
                const s = plain(t) orelse "";
                decl = declarations.has(s);
                undecided = std.mem.eql(u8, s, "command");
            }
            try args.append(p.a, .{ .word = try tildes(p.a, w, false) });
        }
        if (assigns.items.len + args.items.len + redirs.items.len == 0) return p.unexpected(try p.peek());
        return p.node(.{ .simple = .{ .assigns = assigns.items, .args = args.items, .redirs = redirs.items, .line = line } });
    }

    /// The command name may be an alias, wherever it stands. After an assignment or a
    /// redirection reserved words are ordinary ones.
    fn commandWord(p: *Parser, later: bool) Error!Tok {
        if (!later) return p.command();
        while (true) {
            const t = try p.peek();
            if (!try p.expandAlias()) return t;
        }
    }

    fn assignment(w: Word) ?usize {
        if (w.len == 0 or w[0] != .lit) return null;
        const n = std.mem.indexOfScalar(u8, w[0].lit, '=') orelse return null;
        return if (ast.isName(w[0].lit[0..n])) n else null;
    }

    fn valueOf(p: *Parser, w: Word, eq: usize) Error!Word {
        const rest = w[0].lit[eq + 1 ..];
        if (rest.len == 0) {
            // What follows is quoted or an expansion, so no tilde begins the value; one may
            // still follow a colon.
            const v = try p.a.alloc(Part, w.len);
            v[0] = .{ .lit = "" };
            @memcpy(v[1..], w[1..]);
            return tildes(p.a, v, true);
        }
        const v = try p.a.dupe(Part, w);
        v[0] = .{ .lit = rest };
        return tildes(p.a, v, true);
    }
};
