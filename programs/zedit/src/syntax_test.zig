//! Colouring: Zig against the compiler's own tokenizer, JSON against `std.json`'s scanner, the
//! others against marked-up examples; any bytes at all; and the bookkeeping between lines.

const std = @import("std");
const core = @import("core.zig");
const syntax = core.syntax;
const Class = syntax.Class;
const State = syntax.State;
const Text = core.Text;

const testing = std.testing;
const gpa = testing.allocator;

/// Colour all of `s`; the result has a class per byte, line endings `.text`.
fn colour(lang: syntax.Language, s: []const u8) ![]Class {
    const out = try gpa.alloc(Class, s.len);
    errdefer gpa.free(out);
    @memset(out, .text);
    var state: State = .{};
    var at: usize = 0;
    while (at <= s.len) {
        const nl = std.mem.indexOfScalarPos(u8, s, at, '\n') orelse s.len;
        state = syntax.line(lang, state, s[at..nl], out[at..nl]);
        at = nl + 1;
    }
    return out;
}

const sources = [_][]const u8{
    @embedFile("syntax.zig"),     @embedFile("text.zig"),           @embedFile("regex.zig"),       @embedFile("editor.zig"),
    @embedFile("journal.zig"),    @embedFile("os.zig"),             @embedFile("save.zig"),        @embedFile("editor_test.zig"),
    @embedFile("regex_test.zig"), @embedFile("unicode_tables.zig"), @embedFile("syntax_test.zig"),
    // Every kind of token, and what looks like one but is not.
    "const @\"while\" = 0x1.8p-3 + 1_000e+5 + 0b1 + 0o7 + 'a' + '\\'' + '\\u{1F600}';\n" ++
        "fn f(a: u8, b: i65535, c: u0, d: u01, e: usize) !void { \\\\ not \"a\" // string\n return @as(u8, a..b); }\n" ++
        "/// doc\n//! top\n//// four\nconst s = \"// no \\\" \\\\\"; if (x) |y| z.? else 1.0; a.*; 0..5; x0; _ = .{ .@\"if\" = 1 };\n",
};

test "Zig: every token of this program's sources, as std.zig.Tokenizer has it" {
    var tokens: usize = 0;
    for (sources) |src| {
        const z = try gpa.dupeSentinel(u8, src, 0);
        defer gpa.free(z);
        const got = try colour(.zig, src);
        defer gpa.free(got);
        var t = std.zig.Tokenizer.init(z);
        var end: usize = 0;
        while (true) {
            const tok = t.next();
            // Between tokens there are blanks and ordinary comments.
            var gap = src[end..tok.loc.start];
            var gap_at = end;
            while (std.mem.indexOf(u8, gap, "//")) |c| {
                const e = std.mem.indexOfScalarPos(u8, gap, c, '\n') orelse gap.len;
                for (got[gap_at + c .. gap_at + e]) |k| try testing.expectEqual(Class.comment, k);
                gap_at += e;
                gap = gap[e..];
            }
            if (tok.tag == .eof) break;
            end = tok.loc.end;
            tokens += 1;
            const word = src[tok.loc.start..tok.loc.end];
            const first = got[tok.loc.start];
            errdefer std.debug.print("{t} \"{s}\" coloured {t}\n", .{ tok.tag, word, first });
            switch (tok.tag) {
                .string_literal, .char_literal, .multiline_string_literal_line => for (got[tok.loc.start..tok.loc.end]) |k| {
                    try testing.expect(k == .string or k == .escape);
                },
                .number_literal => for (got[tok.loc.start..tok.loc.end]) |k| try testing.expectEqual(Class.number, k),
                .doc_comment, .container_doc_comment => try testing.expectEqual(Class.comment, first),
                .builtin => for (got[tok.loc.start..tok.loc.end]) |k| try testing.expectEqual(Class.special, k),
                .identifier => {
                    const want: Class = if (std.zig.primitives.isPrimitive(word))
                        (for ([_][]const u8{ "true", "false", "null", "undefined" }) |w| {
                            if (std.mem.eql(u8, w, word)) break .constant;
                        } else .type)
                    else
                        .text;
                    for (got[tok.loc.start..tok.loc.end]) |k| try testing.expect(k == want or (word[0] == '@' and k == .escape));
                },
                else => if (std.mem.startsWith(u8, @tagName(tok.tag), "keyword_")) {
                    try testing.expectEqual(Class.keyword, first);
                } else try testing.expectEqual(Class.text, first),
            }
        }
    }
    try testing.expect(tokens > 30_000);
}

test "JSON: every token of a document, as std.json.Scanner has it" {
    const doc =
        \\{"key": "value \"quoted\" \\ \u00e9", "n": [0, -1, 2.5e+10, 1E-3, -0.0],
        \\  "nested" : {"t": true, "f": false, "z": null, "e": {}, "a": []},
        \\  "colon:in": "a: b", "": ""}
    ;
    const got = try colour(.json, doc);
    defer gpa.free(got);
    var sc = std.json.Scanner.initCompleteInput(gpa, doc);
    defer sc.deinit();
    var tokens: usize = 0;
    while (true) {
        const start_guess = sc.cursor;
        const is_key = sc.string_is_object_key;
        const tok = try sc.next();
        const end = sc.cursor;
        // The scanner's cursor passes blanks and separators before the token.
        var start = start_guess;
        while (start < end and std.mem.indexOfScalar(u8, " \n,:", doc[start]) != null) start += 1;
        const want: Class = switch (tok) {
            .end_of_document => break,
            .number, .partial_number => .number,
            .true, .false, .null => .constant,
            .string, .partial_string, .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => .string,
            else => .text,
        };
        tokens += 1;
        for (got[start..end], start..) |k, i| {
            errdefer std.debug.print("{t} at {}: \"{s}\"\n", .{ tok, i, doc[start..end] });
            if (want == .string) {
                const next = std.mem.trimStart(u8, doc[std.mem.indexOfScalarPos(u8, doc, end - 1, '"') orelse end ..], "\" ");
                _ = is_key;
                const key = next.len > 0 and next[0] == ':';
                try testing.expect(k == .escape or k == (if (key) Class.keyword else .string));
            } else try testing.expectEqual(want, k);
        }
    }
    try testing.expect(tokens > 30);
}

/// Letters under the text name the class of the bytes above them; a space is `.text`.
fn expectMarked(lang: syntax.Language, marked: []const u8) !void {
    var src: std.ArrayListUnmanaged(u8) = .empty;
    defer src.deinit(gpa);
    var want: std.ArrayListUnmanaged(u8) = .empty;
    defer want.deinit(gpa);
    var lines = std.mem.splitScalar(u8, marked, '\n');
    while (lines.next()) |l| {
        const m = lines.next().?;
        try src.appendSlice(gpa, l);
        try src.append(gpa, '\n');
        try want.appendSlice(gpa, m);
        try want.appendNTimes(gpa, ' ', l.len - m.len);
        try want.append(gpa, '\n');
    }
    const got = try colour(lang, src.items);
    defer gpa.free(got);
    const letters = try gpa.alloc(u8, got.len);
    defer gpa.free(letters);
    for (got, src.items, letters) |k, b, *x| x.* = if (b == '\n') '\n' else switch (k) {
        .text => ' ',
        .keyword => 'k',
        .type => 't',
        .constant => 'c',
        .string => 's',
        .escape => 'e',
        .number => 'n',
        .comment => '/',
        .special => 'x',
        .heading => 'h',
    };
    try testing.expectEqualStrings(want.items, letters);
}

test "C: comments and strings over several lines, directives, numbers" {
    try expectMarked(.c,
        \\#include <stdio.h> // io
        \\xxxxxxxx sssssssss /////
        \\#define MAX 0x1Fu /* a
        \\xxxxxxx     nnnnn ////
        \\ still */ static int x = 1.5e-3f;
        \\///////// kkkkkk ttt     nnnnnnn
        \\// one \
        \\////////
        \\still a comment
        \\///////////////
        \\return 'x' + '\'' - .5;
        \\kkkkkk sss   sees   nn
    );
    try expectMarked(.c, "s = \"a\\\n    sse\nb\" + 1;\nss   n");
}

test "shell: quotes and here-documents over several lines" {
    try expectMarked(.shell,
        \\#!/bin/sh
        \\/////////
        \\if [ "$a" = 'b#c' ]; then # why
        \\kk   sxxs   sssss    kkkk /////
        \\echo a#b ${x:-y} $1 $? \" $(ls)
        \\         xxxxxxx xx xx ee
        \\cat <<-'EOF' | sort
        \\       xxxxx
        \\  $not a "variable
        \\ssssssssssssssssss
    ++ "\n\tEOF\nxxxx\n" ++
        \\cat << END; echo $((1 << 2))
        \\       xxx          n    n
        \\x $HOME '
        \\ssxxxxxss
        \\END
        \\xxx
        \\s='two
        \\  ssss
        \\lines' done
        \\ssssss kkkk
        \\s="a $b
        \\  sssxx
        \\c" <<< word
        \\ss
    );
}

test "TOML: keys, tables, dates, strings over several lines" {
    try expectMarked(.toml,
        \\# c
        \\///
        \\[a.b] # t
        \\hhhhhh///
        \\key-1 = "v\n" # c
        \\kkkkk   ssees ///
        \\  "q k" = 'lit\' 
        \\  kkkkk   ssssss
        \\d = 1979-05-27T07:32:00Z
        \\k   nnnnnnnnnnnnnnnnnnnn
        \\n = [ 1, -2.5e3, true, inf ]
        \\k     n  nnnnnn  cccc  ccc
        \\t = { x = 1, y = "=" }
        \\k     k   n  k   sss
        \\m = """a
        \\k   ssss
        \\key = \" "" b""" # c
        \\sssssseessssssss ///
        \\l = '''
        \\k   sss
        \\# no'''
        \\sssssss
    );
}

test "Markdown: headings, fences, code, links, emphasis" {
    try expectMarked(.markdown,
        \\# Title
        \\hhhhhhh
        \\#no
        \\
        \\- a `co``de` *em* \*
        \\x   ssssssss tttt ee
        \\1. **strong** snake_case_x
        \\xx tttttttttt
        \\> [t](u) http://x.y/z)
        \\x    ccc cccccccccccc
        \\````zig
        \\xxxxxxx
        \\```
        \\sss
        \\# not
        \\sssss
        \\````
        \\xxxx
        \\~~~
        \\xxx
        \\```
        \\sss
        \\~~~~
        \\xxxx
        \\plain `open
        \\
    );
}

test "languages by name and by first line" {
    const L = syntax.Language;
    const cases = [_]struct { []const u8, []const u8, L }{
        .{ "/a/b.zig", "", .zig },       .{ "build.zig.zon", "", .zig },            .{ "x.C", "", .c },                           .{ "x.h", "", .c },
        .{ "a.json", "", .json },        .{ "Cargo.toml", "", .toml },              .{ "README.md", "", .markdown },              .{ ".bashrc", "", .shell },
        .{ "run", "#!/bin/sh", .shell }, .{ "run", "#!/usr/bin/env bash", .shell }, .{ "run", "#!/usr/bin/env python3", .plain }, .{ "zig", "", .plain },
        .{ "a.zig/file", "", .plain },   .{ "", "", .plain },                       .{ "x.", "", .plain },
    };
    for (cases) |c| try testing.expectEqual(c[2], syntax.detect(c[0], c[1]));
}

test "indentation: what the file does, else what the language usually does" {
    const cases = [_]struct { []const u8, syntax.Language, syntax.Indent }{
        .{ "a\n\tb\n\t\tc\n", .c, .{} },
        .{ "a\n  b\n    c\n  d\n", .c, .{ .tabs = false, .width = 2 } },
        .{ "a {\n    b\n\n        c\n    d\n}\n", .c, .{ .tabs = false, .width = 4 } },
        .{ "/*\n * x\n * y\n */\nf\n\tg\n\th\n", .c, .{} },
        .{ "", .zig, .{ .tabs = false, .width = 4 } },
        .{ "{}", .json, .{ .tabs = false, .width = 2 } },
        .{ "all:\n\tcc\n", .plain, .{} },
        .{ "def f():\r\n   x\r\n", .plain, .{ .tabs = false, .width = 3 } },
    };
    for (cases) |c| {
        var t = try Text.init(gpa, 1);
        defer t.deinit();
        if (c[0].len > 0) try t.appendOwned(try gpa.dupe(u8, c[0]));
        try testing.expectEqual(c[2], syntax.detectIndent(&t, c[1]));
    }
}

test "the state of any line is the same worked out alone, in steps, and after edits" {
    var prng = std.Random.DefaultPrng.init(99);
    const rand = prng.random();
    const pieces = [_][]const u8{ "/* ", "*/ ", "\"", "\\", "x ", "'", "```\n", "<<E\n", "E\n", "\"\"\"", "\n", "\r\n", "\r", "\n", "~~~\n" };
    for ([_]syntax.Language{ .c, .shell, .toml, .markdown }) |lang| {
        var d = try core.Document.init(gpa, 3);
        defer d.deinit();
        var src: std.ArrayListUnmanaged(u8) = .empty;
        defer src.deinit(gpa);
        for (0..4000) |_| try src.appendSlice(gpa, pieces[rand.uintLessThan(usize, pieces.len)]);
        try d.appendCopy(src.items);
        var h: syntax.Highlighter = .{ .lang = lang };
        defer h.deinit(gpa);
        for (0..15) |_| {
            const off = rand.uintAtMost(u64, d.len());
            const ins = pieces[rand.uintLessThan(usize, pieces.len)];
            const l = d.text.lineOf(off);
            _ = try d.replace(off, @min(3, d.len() - off), ins, .other, .at(0), .at(0));
            h.changed(l);
            const top = rand.uintLessThan(u64, d.text.lineCount());
            const got = try h.stateAt(gpa, &d.text, top);
            var fresh: syntax.Highlighter = .{ .lang = lang };
            defer fresh.deinit(gpa);
            var state: State = .{};
            var scratch: syntax.Scratch = .{};
            for (0..@intCast(top)) |i| state = scratch.line(lang, state, &d.text, i);
            try testing.expectEqual(state, got);
        }
    }
}

test "fuzz: any bytes in any state" {
    var prng = std.Random.DefaultPrng.init(4);
    const rand = prng.random();
    const bits = "\"'`#$\\/*<>-=[]{}()~_ \t.:,@01xeE\xC3\xFF";
    var buf: [80]u8 = undefined;
    var classes: [80]Class = undefined;
    for (std.enums.values(syntax.Language)) |lang| {
        var state: State = .{};
        for (0..10_000) |i| {
            const n = rand.uintAtMost(usize, buf.len);
            for (buf[0..n]) |*b| b.* = if (rand.uintLessThan(u8, 6) == 0) rand.int(u8) else bits[rand.uintLessThan(usize, bits.len)];
            if (i % 7 == 0) state = .{ .mode = rand.enumValue(State.Mode), .flag = rand.boolean(), .quoted = rand.boolean(), .count = rand.int(u16), .hash = rand.int(u32) };
            state = syntax.line(lang, state, buf[0..n], &classes);
        }
    }
}
