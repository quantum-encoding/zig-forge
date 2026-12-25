//! Tokens to syntax tree: recursive descent for statements, precedence climbing for
//! expressions. Nesting, tree height and list lengths are bounded by `Limits`; the grammar
//! is the subset of SQLite's listed in the README.

const std = @import("std");
const ast = @import("ast.zig");
const token = @import("token.zig");
const num = @import("num.zig");
const common = @import("common.zig");
const Allocator = std.mem.Allocator;
const Token = token.Token;
const Kind = token.Kind;
const Expr = ast.Expr;
const Error = common.Error;

/// Words that are never names unless quoted.
const reserved = std.StaticStringMapWithEql(void, std.ascii.eqlIgnoreCase).initComptime(blk: {
    const words = [_][]const u8{
        "add",     "all",    "alter",      "and",         "as",         "autoincrement", "between",    "case",   "check",
        "collate", "commit", "constraint", "create",      "cross",      "default",       "deferrable", "delete", "distinct",
        "drop",    "else",   "escape",     "except",      "exists",     "foreign",       "from",       "full",   "group",
        "having",  "in",     "index",      "inner",       "insert",     "intersect",     "into",       "is",     "isnull",
        "join",    "left",   "limit",      "natural",     "not",        "nothing",       "notnull",    "null",   "on",
        "or",      "order",  "outer",      "primary",     "references", "returning",     "right",      "select", "set",
        "table",   "then",   "to",         "transaction", "union",      "unique",        "update",     "using",  "values",
        "when",    "where",
    };
    var kv: [words.len]struct { []const u8 } = undefined;
    for (words, 0..) |w, i| kv[i] = .{w};
    break :blk kv;
});

pub const Result = struct {
    /// Null: only blanks and semicolons were left.
    stmt: ?*ast.Statement,
    /// Bytes consumed, the closing semicolon included.
    end: usize,
    /// Highest parameter number.
    params: u32,
    /// Names of parameters, by number - 1.
    param_names: []const ?[]const u8,
};

pub fn parseStatement(a: Allocator, src: []const u8, limits: *const common.Limits, diag: *common.Diag) Error!Result {
    if (src.len > limits.sql_length) return diag.fail(error.TooBig, "statement too long", .{});
    var p: Parser = .{ .a = a, .src = src, .tz = .{ .src = src }, .limits = limits, .diag = diag };
    p.advance();
    p.advance();
    while (p.cur.kind == .semi) p.advance();
    if (p.cur.kind == .eof) return .{ .stmt = null, .end = src.len, .params = 0, .param_names = &.{} };
    const s = try p.statement();
    if (p.cur.kind != .semi and p.cur.kind != .eof) return p.unexpected();
    return .{ .stmt = s, .end = p.cur.end, .params = @intCast(p.names.items.len), .param_names = p.names.items };
}

const Parser = struct {
    a: Allocator,
    src: []const u8,
    tz: token.Tokenizer,
    cur: Token = undefined,
    peeked: Token = undefined,
    prev_end: u32 = 0,
    name_at: u32 = 0,
    limits: *const common.Limits,
    diag: *common.Diag,
    depth: u32 = 0,
    names: std.ArrayList(?[]const u8) = .empty,

    // ---- token plumbing ---------------------------------------------------------------

    fn advance(p: *Parser) void {
        p.prev_end = p.cur.end;
        p.cur = p.peeked;
        p.peeked = p.tz.next();
    }

    fn unexpected(p: *Parser) Error {
        if (p.cur.kind == .eof) return p.diag.fail(error.Sql, "incomplete input", .{});
        const t = p.cur.text(p.src);
        if (p.cur.kind == .bad) return p.diag.fail(error.Sql, "unrecognized token: \"{s}\"", .{t});
        return p.diag.fail(error.Sql, "near \"{s}\": syntax error", .{t});
    }

    fn unsupported(p: *Parser, what: []const u8) Error {
        return p.diag.fail(error.Unsupported, "{s} is not supported", .{what});
    }

    fn tokIs(p: *const Parser, t: Token, w: []const u8) bool {
        return t.kind == .word and std.ascii.eqlIgnoreCase(t.text(p.src), w);
    }
    fn isWord(p: *const Parser, w: []const u8) bool {
        return p.tokIs(p.cur, w);
    }
    fn peekWord(p: *const Parser, w: []const u8) bool {
        return p.tokIs(p.peeked, w);
    }
    fn accept(p: *Parser, k: Kind) bool {
        if (p.cur.kind != k) return false;
        p.advance();
        return true;
    }
    fn acceptWord(p: *Parser, w: []const u8) bool {
        if (!p.isWord(w)) return false;
        p.advance();
        return true;
    }
    fn expect(p: *Parser, k: Kind) Error!void {
        if (!p.accept(k)) return p.unexpected();
    }
    fn expectWord(p: *Parser, w: []const u8) Error!void {
        if (!p.acceptWord(w)) return p.unexpected();
    }

    fn create(p: *Parser, v: anytype) Error!*@TypeOf(v) {
        const n = try p.a.create(@TypeOf(v));
        n.* = v;
        return n;
    }

    fn enter(p: *Parser) Error!void {
        p.depth += 1;
        if (p.depth > p.limits.parse_depth) return p.diag.fail(error.Limit, "statement nested too deeply (limit {d})", .{p.limits.parse_depth});
    }
    fn leave(p: *Parser) void {
        p.depth -= 1;
    }

    fn checkCount(p: *Parser, n: usize, max: u32, what: []const u8) Error!void {
        if (n > max) return p.diag.fail(error.Limit, "too many {s} (limit {d})", .{ what, max });
    }

    // ---- names ------------------------------------------------------------------------

    fn isName(p: *const Parser, t: Token) bool {
        return switch (t.kind) {
            .quoted => true,
            .word => !reserved.has(t.text(p.src)),
            else => false,
        };
    }

    fn name(p: *Parser) Error![]const u8 {
        // SQLite accepts a string literal where only a name can stand.
        if (!p.isName(p.cur) and p.cur.kind != .string) return p.unexpected();
        const n = try p.unquote(p.cur);
        p.advance();
        return n;
    }

    fn unquote(p: *Parser, t: Token) Error![]const u8 {
        const s = t.text(p.src);
        if (t.kind == .word) return s;
        const q = s[s.len - 1];
        const body = s[1 .. s.len - 1];
        if (q == ']' or std.mem.findScalar(u8, body, q) == null) return body;
        const out = try p.a.alloc(u8, body.len);
        var n: usize = 0;
        var i: usize = 0;
        while (i < body.len) : (i += 1) {
            out[n] = body[i];
            n += 1;
            if (body[i] == q) i += 1;
        }
        return out[0..n];
    }

    /// `name` or `main.name`; `name_at` is where the name itself starts.
    fn objectName(p: *Parser) Error![]const u8 {
        p.name_at = p.cur.start;
        const first = try p.name();
        if (!p.accept(.dot)) return first;
        try p.checkSchema(first);
        p.name_at = p.cur.start;
        return p.name();
    }

    fn checkSchema(p: *Parser, schema: []const u8) Error!void {
        if (!std.ascii.eqlIgnoreCase(schema, "main")) return p.diag.fail(error.Sql, "unknown database {s}", .{schema});
    }

    fn nameList(p: *Parser) Error![][]const u8 {
        try p.expect(.lparen);
        var out: std.ArrayList([]const u8) = .empty;
        while (true) {
            try out.append(p.a, try p.name());
            if (!p.accept(.comma)) break;
        }
        try p.expect(.rparen);
        try p.checkCount(out.items.len, p.limits.columns, "columns");
        return out.items;
    }

    // ---- statements -------------------------------------------------------------------

    fn statement(p: *Parser) Error!*ast.Statement {
        try p.enter();
        defer p.leave();
        return p.create(try p.statementBody());
    }

    fn statementBody(p: *Parser) Error!ast.Statement {
        if (p.cur.kind == .lparen or p.isWord("select") or p.isWord("values")) return .{ .select = try p.select() };
        if (p.isWord("with")) {
            const with = try p.withClause();
            if (p.isWord("select") or p.isWord("values")) {
                const s = try p.select();
                s.with = with;
                return .{ .select = s };
            }
            return p.unsupported("WITH before INSERT, UPDATE or DELETE");
        }
        if (p.isWord("insert") or p.isWord("replace")) return .{ .insert = try p.insert() };
        if (p.acceptWord("update")) return .{ .update = try p.update() };
        if (p.acceptWord("delete")) return .{ .delete = try p.delete() };
        if (p.acceptWord("create")) return p.createStatement();
        if (p.acceptWord("drop")) return p.drop();
        if (p.acceptWord("explain")) {
            if (p.acceptWord("query")) try p.expectWord("plan");
            if (p.isWord("explain")) return p.unexpected();
            return .{ .explain = try p.statement() };
        }
        if (p.acceptWord("begin")) {
            const now = p.acceptWord("immediate") or p.acceptWord("exclusive");
            if (!now) _ = p.acceptWord("deferred");
            _ = p.acceptWord("transaction");
            return .{ .begin = if (now) .immediate else .deferred };
        }
        if (p.acceptWord("commit") or p.acceptWord("end")) {
            _ = p.acceptWord("transaction");
            return .commit;
        }
        if (p.acceptWord("rollback")) {
            _ = p.acceptWord("transaction");
            if (!p.acceptWord("to")) return .rollback;
            _ = p.acceptWord("savepoint");
            return .{ .rollback_to = try p.name() };
        }
        if (p.acceptWord("savepoint")) return .{ .savepoint = try p.name() };
        if (p.acceptWord("release")) {
            _ = p.acceptWord("savepoint");
            return .{ .release = try p.name() };
        }
        if (p.acceptWord("reindex")) {
            return .{ .reindex = if (p.cur.kind != .semi and p.cur.kind != .eof) try p.objectName() else null };
        }
        if (p.acceptWord("analyze")) {
            if (p.cur.kind != .semi and p.cur.kind != .eof) _ = try p.objectName();
            return .analyze;
        }
        if (p.acceptWord("vacuum")) return .vacuum;
        if (p.acceptWord("pragma")) return p.pragma();
        if (p.isWord("alter")) return p.unsupported("ALTER TABLE");
        if (p.isWord("attach") or p.isWord("detach")) return p.unsupported("ATTACH");
        return p.unexpected();
    }

    fn pragma(p: *Parser) Error!ast.Statement {
        const n = try p.objectName();
        var arg: ?[]const u8 = null;
        const paren = p.cur.kind == .lparen;
        if (paren or p.cur.kind == .eq) {
            p.advance();
            const from = p.cur.start;
            _ = p.accept(.minus) or p.accept(.plus);
            switch (p.cur.kind) {
                .word, .integer, .float => {
                    arg = p.src[from..p.cur.end];
                    p.advance();
                },
                else => arg = try p.name(),
            }
            if (paren) try p.expect(.rparen);
        }
        return .{ .pragma = .{ .name = n, .arg = arg } };
    }

    fn ifNotExists(p: *Parser) Error!bool {
        if (!p.isWord("if")) return false;
        p.advance();
        try p.expectWord("not");
        try p.expectWord("exists");
        return true;
    }

    fn createStatement(p: *Parser) Error!ast.Statement {
        if (p.isWord("temp") or p.isWord("temporary")) return p.unsupported("TEMP");
        if (p.acceptWord("table")) return .{ .create_table = try p.createTable() };
        if (p.isWord("virtual")) return p.unsupported("CREATE VIRTUAL TABLE");
        if (p.isWord("trigger")) return p.unsupported("CREATE TRIGGER");
        const unique = p.acceptWord("unique");
        if (p.acceptWord("index")) {
            const ine = try p.ifNotExists();
            const n = try p.objectName();
            const at = p.name_at;
            try p.expectWord("on");
            const table = try p.name();
            const cols = try p.indexedColumns();
            if (p.isWord("where")) return p.unsupported("a partial index");
            return .{ .create_index = try p.create(ast.CreateIndex{ .name = n, .name_at = at, .table = table, .unique = unique, .if_not_exists = ine, .columns = cols }) };
        }
        if (!unique and p.acceptWord("view")) {
            const ine = try p.ifNotExists();
            const n = try p.objectName();
            const at = p.name_at;
            const cols = if (p.cur.kind == .lparen) try p.nameList() else null;
            try p.expectWord("as");
            return .{ .create_view = try p.create(ast.CreateView{ .name = n, .name_at = at, .if_not_exists = ine, .columns = cols, .select = try p.select() }) };
        }
        return p.unexpected();
    }

    fn drop(p: *Parser) Error!ast.Statement {
        const kind: ast.ObjectKind = if (p.acceptWord("table")) .table else if (p.acceptWord("index")) .index else if (p.acceptWord("view")) .view else if (p.isWord("trigger")) return p.unsupported("DROP TRIGGER") else return p.unexpected();
        var ie = false;
        if (p.acceptWord("if")) {
            try p.expectWord("exists");
            ie = true;
        }
        return .{ .drop = .{ .kind = kind, .name = try p.objectName(), .if_exists = ie } };
    }

    fn indexedColumns(p: *Parser) Error![]ast.IndexedColumn {
        try p.expect(.lparen);
        var out: std.ArrayList(ast.IndexedColumn) = .empty;
        while (true) {
            if (!p.isName(p.cur) and p.cur.kind != .string or p.peeked.kind == .lparen) return p.unsupported("an index on an expression");
            var c: ast.IndexedColumn = .{ .name = try p.name() };
            if (p.acceptWord("collate")) c.collation = try p.name();
            if (p.acceptWord("desc")) c.desc = true else _ = p.acceptWord("asc");
            switch (p.cur.kind) {
                .comma, .rparen => {},
                else => return if (p.cur.kind == .eof) p.unexpected() else p.unsupported("an index on an expression"),
            }
            try out.append(p.a, c);
            if (!p.accept(.comma)) break;
        }
        try p.expect(.rparen);
        try p.checkCount(out.items.len, p.limits.columns, "columns in an index");
        return out.items;
    }

    fn conflictClause(p: *Parser) Error!?ast.Conflict {
        if (!p.isWord("on") or !p.peekWord("conflict")) return null;
        p.advance();
        p.advance();
        return try p.conflictAction();
    }

    fn conflictAction(p: *Parser) Error!ast.Conflict {
        inline for (@typeInfo(ast.Conflict).@"enum".field_names) |f| if (p.acceptWord(f)) return @field(ast.Conflict, f);
        return p.unexpected();
    }

    fn createTable(p: *Parser) Error!*ast.CreateTable {
        const t = try p.create(ast.CreateTable{ .if_not_exists = try p.ifNotExists(), .name = undefined });
        t.name = try p.objectName();
        t.name_at = p.name_at;
        if (p.acceptWord("as")) {
            t.as_select = try p.select();
            return t;
        }
        try p.expect(.lparen);
        var cols: std.ArrayList(ast.ColumnDef) = .empty;
        var uniques: std.ArrayList(ast.KeyConstraint) = .empty;
        var checks: std.ArrayList(ast.Check) = .empty;
        var fks: std.ArrayList(ast.ForeignKey) = .empty;
        while (true) {
            if (cols.items.len > 0 and p.atTableConstraint()) break;
            try cols.append(p.a, try p.columnDef(&checks, &fks));
            if (!p.accept(.comma)) break;
        }
        while (p.atTableConstraint()) {
            var cname: ?[]const u8 = null;
            if (p.acceptWord("constraint")) cname = try p.name();
            if (p.acceptWord("primary")) {
                try p.expectWord("key");
                if (t.primary_key != null) return p.diag.fail(error.Sql, "table \"{s}\" has more than one primary key", .{t.name});
                t.primary_key = .{ .columns = try p.indexedColumns(), .conflict = try p.conflictClause() };
            } else if (p.acceptWord("unique")) {
                try uniques.append(p.a, .{ .columns = try p.indexedColumns(), .conflict = try p.conflictClause() });
            } else if (p.acceptWord("check")) {
                try checks.append(p.a, try p.checkClause(cname));
                _ = try p.conflictClause();
            } else if (p.acceptWord("foreign")) {
                try p.expectWord("key");
                const list = try p.nameList();
                try p.expectWord("references");
                try fks.append(p.a, try p.references(list));
            } else return p.unexpected();
            // SQLite lets the comma between table constraints be left out.
            if (!p.accept(.comma) and !p.atTableConstraint()) break;
        }
        try p.expect(.rparen);
        while (p.cur.kind == .word) {
            if (p.acceptWord("without")) {
                if (!p.acceptWord("rowid")) return p.unexpected();
                t.without_rowid = true;
            } else if (p.isWord("strict")) {
                return p.unsupported("a STRICT table");
            } else return p.unexpected();
            if (!p.accept(.comma)) break;
        }
        try p.checkCount(cols.items.len, p.limits.columns, "columns");
        t.columns = cols.items;
        t.uniques = uniques.items;
        t.checks = checks.items;
        t.foreign_keys = fks.items;
        return t;
    }

    fn checkClause(p: *Parser, cname: ?[]const u8) Error!ast.Check {
        try p.expect(.lparen);
        const from = p.cur.start;
        const e = try p.expr();
        const text = p.src[from..p.prev_end];
        try p.expect(.rparen);
        return .{ .name = cname, .e = e, .text = text };
    }

    fn atTableConstraint(p: *const Parser) bool {
        inline for (.{ "constraint", "primary", "unique", "check", "foreign" }) |w| if (p.isWord(w)) return true;
        return false;
    }

    fn typeName(p: *Parser) Error![]const u8 {
        const from = p.cur.start;
        if (!p.isName(p.cur) and p.cur.kind != .string) return "";
        // "GENERATED ALWAYS" would otherwise read as part of the type.
        while (p.isName(p.cur) or p.cur.kind == .string) {
            if (p.isWord("generated")) break;
            p.advance();
        }
        if (p.prev_end <= from) return "";
        if (p.accept(.lparen)) {
            while (true) {
                _ = p.accept(.minus) or p.accept(.plus);
                switch (p.cur.kind) {
                    .integer, .float, .word => p.advance(),
                    else => return p.unexpected(),
                }
                if (!p.accept(.comma)) break;
            }
            try p.expect(.rparen);
        }
        return p.src[from..p.prev_end];
    }

    fn columnDef(p: *Parser, checks: *std.ArrayList(ast.Check), fks: *std.ArrayList(ast.ForeignKey)) Error!ast.ColumnDef {
        var c: ast.ColumnDef = .{ .name = try p.name() };
        c.type_name = try p.typeName();
        while (true) {
            var cname: ?[]const u8 = null;
            if (p.acceptWord("constraint")) cname = try p.name();
            if (p.acceptWord("primary")) {
                try p.expectWord("key");
                if (c.primary_key != null) return p.unexpected();
                const desc = p.acceptWord("desc");
                if (!desc) _ = p.acceptWord("asc");
                const conflict = try p.conflictClause();
                c.primary_key = .{ .desc = desc, .conflict = conflict, .autoincrement = p.acceptWord("autoincrement") };
            } else if (p.isWord("not") and p.peekWord("null")) {
                p.advance();
                p.advance();
                c.not_null = .{ .conflict = try p.conflictClause() };
            } else if (p.acceptWord("null")) {
                _ = try p.conflictClause();
            } else if (p.acceptWord("unique")) {
                c.unique = .{ .conflict = try p.conflictClause() };
            } else if (p.acceptWord("check")) {
                try checks.append(p.a, try p.checkClause(cname));
            } else if (p.acceptWord("default")) {
                c.default = try p.defaultValue();
            } else if (p.acceptWord("collate")) {
                c.collation = try p.name();
            } else if (p.acceptWord("references")) {
                const own = try p.a.alloc([]const u8, 1);
                own[0] = c.name;
                try fks.append(p.a, try p.references(own));
            } else if (p.isWord("generated") or p.isWord("as")) {
                return p.unsupported("a generated column");
            } else if (cname != null) {
                return p.unexpected();
            } else return c;
        }
    }

    fn defaultValue(p: *Parser) Error!*Expr {
        if (p.accept(.lparen)) {
            const e = try p.expr();
            try p.expect(.rparen);
            return e;
        }
        const from = p.cur.start;
        if (p.cur.kind == .minus or p.cur.kind == .plus) {
            const neg = p.cur.kind == .minus;
            p.advance();
            if (p.cur.kind != .integer and p.cur.kind != .float) return p.unexpected();
            return if (neg) p.negated(from) else p.primary();
        }
        switch (p.cur.kind) {
            .integer, .float, .string, .blob => return p.primary(),
            .word, .quoted => {
                inline for (.{ "null", "true", "false", "current_time", "current_date", "current_timestamp" }) |w| if (p.isWord(w)) return p.primary();
                // A bare name as a default is its text, as in SQLite.
                const s = try p.name();
                return p.mk(.{ .literal = .{ .text = s } }, from, 1);
            },
            else => return p.unexpected(),
        }
    }

    fn references(p: *Parser, columns: [][]const u8) Error!ast.ForeignKey {
        var fk: ast.ForeignKey = .{ .columns = columns, .parent = try p.name() };
        if (p.cur.kind == .lparen) fk.parent_columns = try p.nameList();
        while (true) {
            if (p.acceptWord("on")) {
                const deletes = p.acceptWord("delete");
                if (!deletes) try p.expectWord("update");
                const act: ast.FkAction = if (p.acceptWord("cascade")) .cascade else if (p.acceptWord("restrict")) .restrict else if (p.acceptWord("no")) blk: {
                    try p.expectWord("action");
                    break :blk .no_action;
                } else blk: {
                    try p.expectWord("set");
                    if (p.acceptWord("null")) break :blk .set_null;
                    try p.expectWord("default");
                    break :blk .set_default;
                };
                if (deletes) fk.on_delete = act else fk.on_update = act;
            } else if (p.acceptWord("match")) {
                _ = try p.name(); // accepted and ignored, as in SQLite
            } else if (p.isWord("deferrable") or (p.isWord("not") and p.peekWord("deferrable"))) {
                const not = p.acceptWord("not");
                p.advance();
                if (p.acceptWord("initially")) {
                    if (p.acceptWord("deferred")) fk.deferred = !not else try p.expectWord("immediate");
                }
            } else return fk;
        }
    }

    // ---- data changes -----------------------------------------------------------------

    fn insert(p: *Parser) Error!*ast.Insert {
        var ins: ast.Insert = .{ .table = undefined, .columns = null, .source = null };
        if (p.acceptWord("replace")) {
            ins.conflict = .replace;
            ins.conflict_given = true;
        } else {
            p.advance();
            if (p.acceptWord("or")) {
                ins.conflict = try p.conflictAction();
                ins.conflict_given = true;
            }
        }
        try p.expectWord("into");
        ins.table = try p.objectName();
        if (p.acceptWord("as")) ins.alias = try p.name();
        if (p.cur.kind == .lparen and !p.peekWord("select") and !p.peekWord("values") and !p.peekWord("with")) ins.columns = try p.nameList();
        if (p.acceptWord("default")) {
            try p.expectWord("values");
        } else ins.source = try p.selectWith();
        if (p.isWord("on") and p.peekWord("conflict")) {
            p.advance();
            p.advance();
            var up: ast.Upsert = .{ .target = null, .set = null, .where = null };
            if (p.cur.kind == .lparen) up.target = try p.indexedColumns();
            if (p.isWord("where")) return p.unsupported("a WHERE in a conflict target");
            try p.expectWord("do");
            if (!p.acceptWord("nothing")) {
                try p.expectWord("update");
                try p.expectWord("set");
                up.set = try p.assignments();
                if (p.acceptWord("where")) up.where = try p.expr();
            }
            ins.upsert = up;
        }
        if (p.isWord("returning")) return p.unsupported("RETURNING");
        return p.create(ins);
    }

    fn assignments(p: *Parser) Error![]ast.Assignment {
        var out: std.ArrayList(ast.Assignment) = .empty;
        while (true) {
            if (p.cur.kind == .lparen) return p.unsupported("a row value");
            const c = try p.name();
            try p.expect(.eq);
            try out.append(p.a, .{ .column = c, .e = try p.expr() });
            if (!p.accept(.comma)) break;
        }
        try p.checkCount(out.items.len, p.limits.columns, "assignments");
        return out.items;
    }

    fn update(p: *Parser) Error!*ast.Update {
        var u: ast.Update = .{ .table = undefined, .alias = null, .set = undefined, .where = null };
        if (p.acceptWord("or")) {
            u.conflict = try p.conflictAction();
            u.conflict_given = true;
        }
        u.table = try p.objectName();
        if (p.acceptWord("as")) u.alias = try p.name();
        try p.expectWord("set");
        u.set = try p.assignments();
        if (p.isWord("from")) return p.unsupported("UPDATE ... FROM");
        if (p.acceptWord("where")) u.where = try p.expr();
        try p.endOfChange();
        return p.create(u);
    }

    fn delete(p: *Parser) Error!*ast.Delete {
        try p.expectWord("from");
        var d: ast.Delete = .{ .table = try p.objectName(), .alias = null, .where = null };
        if (p.acceptWord("as")) d.alias = try p.name();
        if (p.acceptWord("where")) d.where = try p.expr();
        try p.endOfChange();
        return p.create(d);
    }

    fn endOfChange(p: *Parser) Error!void {
        if (p.isWord("returning")) return p.unsupported("RETURNING");
        if (p.isWord("order") or p.isWord("limit")) return p.unsupported("ORDER BY or LIMIT on UPDATE and DELETE");
    }

    // ---- SELECT -----------------------------------------------------------------------

    fn withClause(p: *Parser) Error![]ast.Cte {
        try p.expectWord("with");
        if (p.isWord("recursive")) return p.unsupported("WITH RECURSIVE");
        var out: std.ArrayList(ast.Cte) = .empty;
        while (true) {
            const n = try p.name();
            const cols = if (p.cur.kind == .lparen) try p.nameList() else null;
            try p.expectWord("as");
            if (p.acceptWord("not")) try p.expectWord("materialized") else _ = p.acceptWord("materialized");
            try p.expect(.lparen);
            const s = try p.selectWith();
            try p.expect(.rparen);
            try out.append(p.a, .{ .name = n, .columns = cols, .select = s });
            if (!p.accept(.comma)) break;
        }
        try p.checkCount(out.items.len, p.limits.from_items, "WITH tables");
        return out.items;
    }

    /// A SELECT that may start with WITH.
    fn selectWith(p: *Parser) Error!*ast.Select {
        if (!p.isWord("with")) return p.select();
        const with = try p.withClause();
        const s = try p.select();
        s.with = with;
        return s;
    }

    fn select(p: *Parser) Error!*ast.Select {
        try p.enter();
        defer p.leave();
        const from = p.cur.start;
        var cores: std.ArrayList(ast.Core) = .empty;
        var op: ast.Compound = .first;
        while (true) {
            try cores.append(p.a, try p.core(op));
            op = if (p.acceptWord("union")) (if (p.acceptWord("all")) .union_all else .union_) else if (p.acceptWord("intersect")) .intersect else if (p.acceptWord("except")) .except else break;
        }
        try p.checkCount(cores.items.len, p.limits.compound, "terms in a compound SELECT");
        const s = try p.create(ast.Select{ .cores = cores.items });
        if (p.acceptWord("order")) {
            try p.expectWord("by");
            s.order_by = try p.orderTerms();
        }
        if (p.acceptWord("limit")) {
            const first = try p.expr();
            if (p.acceptWord("offset")) {
                s.limit = first;
                s.offset = try p.expr();
            } else if (p.accept(.comma)) {
                s.offset = first;
                s.limit = try p.expr();
            } else s.limit = first;
        }
        s.span = .{ .start = from, .end = p.prev_end };
        return s;
    }

    fn orderTerms(p: *Parser) Error![]ast.OrderTerm {
        var out: std.ArrayList(ast.OrderTerm) = .empty;
        while (true) {
            var t: ast.OrderTerm = .{ .e = try p.expr() };
            if (p.acceptWord("desc")) t.desc = true else _ = p.acceptWord("asc");
            if (p.acceptWord("nulls")) {
                if (p.acceptWord("first")) t.nulls_first = true else {
                    try p.expectWord("last");
                    t.nulls_first = false;
                }
            }
            try out.append(p.a, t);
            if (!p.accept(.comma)) break;
        }
        try p.checkCount(out.items.len, p.limits.columns, "ORDER BY terms");
        return out.items;
    }

    fn core(p: *Parser, op: ast.Compound) Error!ast.Core {
        if (p.acceptWord("values")) {
            var rows: std.ArrayList([]*Expr) = .empty;
            while (true) {
                try p.expect(.lparen);
                const row = try p.exprList();
                try p.expect(.rparen);
                if (rows.items.len > 0 and rows.items[0].len != row.len) return p.diag.fail(error.Sql, "all VALUES must have the same number of terms", .{});
                try p.checkCount(row.len, p.limits.columns, "columns");
                try rows.append(p.a, row);
                if (!p.accept(.comma)) break;
            }
            return .{ .op = op, .body = .{ .values = rows.items } };
        }
        try p.expectWord("select");
        var s: ast.Simple = .{ .columns = undefined };
        s.distinct = p.acceptWord("distinct");
        if (!s.distinct) _ = p.acceptWord("all");
        var cols: std.ArrayList(ast.ResultColumn) = .empty;
        while (true) {
            try cols.append(p.a, try p.resultColumn());
            if (!p.accept(.comma)) break;
        }
        try p.checkCount(cols.items.len, p.limits.columns, "columns");
        s.columns = cols.items;
        if (p.acceptWord("from")) {
            var items: std.ArrayList(ast.FromItem) = .empty;
            try p.fromList(&items);
            try p.checkCount(items.items.len, p.limits.from_items, "tables in a join");
            s.from = items.items;
        }
        if (p.acceptWord("where")) s.where = try p.expr();
        if (p.acceptWord("group")) {
            try p.expectWord("by");
            s.group_by = try p.exprList();
            try p.checkCount(s.group_by.len, p.limits.columns, "GROUP BY terms");
        }
        if (p.acceptWord("having")) s.having = try p.expr();
        if (p.isWord("window")) return p.unsupported("a window function");
        return .{ .op = op, .body = .{ .select = s } };
    }

    fn resultColumn(p: *Parser) Error!ast.ResultColumn {
        if (p.accept(.star)) return .star;
        if (p.isName(p.cur) and p.peeked.kind == .dot) {
            // Only two tokens are at hand: look past the dot on a copy.
            var probe = p.tz;
            if (probe.next().kind == .star) {
                const t = try p.name();
                p.advance();
                p.advance();
                return .{ .table_star = t };
            }
        }
        const e = try p.expr();
        return .{ .expr = .{ .e = e, .alias = try p.optionalAlias() } };
    }

    fn optionalAlias(p: *Parser) Error!?[]const u8 {
        if (p.acceptWord("as")) return try p.name();
        if (p.isName(p.cur) or p.cur.kind == .string) return try p.name();
        return null;
    }

    fn fromList(p: *Parser, out: *std.ArrayList(ast.FromItem)) Error!void {
        try p.enter();
        defer p.leave();
        var kind: ast.JoinKind = .inner;
        var natural = false;
        while (true) {
            const first = out.items.len;
            try p.fromItem(out, kind);
            const item = &out.items[first];
            item.natural = natural;
            if (p.acceptWord("on")) {
                const on = try p.expr();
                // The condition of a parenthesised inner join group goes with its last table.
                const last = &out.items[out.items.len - 1];
                last.on = if (last.on) |o| try p.mk(.{ .and_ = .{ .l = o, .r = on } }, on.span.start, @max(o.height, on.height) + 1) else on;
            } else if (p.acceptWord("using")) {
                item.using = try p.nameList();
            }
            kind = .inner;
            natural = false;
            if (p.accept(.comma)) continue;
            natural = p.acceptWord("natural");
            if (p.acceptWord("left")) {
                _ = p.acceptWord("outer");
                kind = .left;
            } else if (p.isWord("right") or p.isWord("full")) {
                return p.unsupported("RIGHT or FULL JOIN");
            } else if (!p.acceptWord("inner")) _ = p.acceptWord("cross");
            if (p.acceptWord("join")) continue;
            if (natural or kind == .left) return p.unexpected();
            return;
        }
    }

    fn fromItem(p: *Parser, out: *std.ArrayList(ast.FromItem), kind: ast.JoinKind) Error!void {
        if (p.accept(.lparen)) {
            if (p.isWord("select") or p.isWord("values") or p.isWord("with")) {
                const s = try p.selectWith();
                try p.expect(.rparen);
                return out.append(p.a, .{ .join = kind, .source = .{ .select = s }, .alias = try p.optionalAlias() });
            }
            const first = out.items.len;
            try p.fromList(out);
            try p.expect(.rparen);
            if (out.items.len - first > 1) {
                if (kind == .left) return p.unsupported("a parenthesised join on the right of LEFT JOIN");
                for (out.items[first..]) |it| if (it.join == .left and first > 0) return p.unsupported("a parenthesised LEFT JOIN after another table");
            }
            out.items[first].join = kind;
            if (p.isWord("as") or p.isName(p.cur)) return p.unsupported("an alias for a parenthesised join");
            return;
        }
        var schema: ?[]const u8 = null;
        var n = try p.name();
        if (p.accept(.dot)) {
            try p.checkSchema(n);
            schema = n;
            n = try p.name();
        }
        if (p.cur.kind == .lparen) return p.unsupported("a table-valued function");
        const alias = if (p.isWord("indexed")) null else try p.optionalAlias();
        if (p.acceptWord("indexed")) {
            try p.expectWord("by");
            _ = try p.name(); // the planner decides
        } else if (p.isWord("not") and p.peekWord("indexed")) {
            p.advance();
            p.advance();
        }
        try out.append(p.a, .{ .join = kind, .source = .{ .table = .{ .schema = schema, .name = n } }, .alias = alias });
    }

    // ---- expressions ------------------------------------------------------------------

    /// Binding strengths, loosest first. A left-associative operator of level L takes a
    /// right operand of level L + 1.
    const level = struct {
        const or_ = 1;
        const and_ = 2;
        const not = 3;
        const equality = 4;
        const relation = 5;
        const bits = 6;
        const sum = 7;
        const product = 8;
        const concat = 9;
        const collate = 10;
        const unary = 11;
    };

    fn mk(p: *Parser, node: Expr.Node, start: u32, height: u32) Error!*Expr {
        if (height > p.limits.expr_height) return p.diag.fail(error.Limit, "Expression tree is too large (maximum depth {d})", .{p.limits.expr_height});
        return p.create(Expr{ .node = node, .span = .{ .start = start, .end = p.prev_end }, .height = height });
    }

    fn exprList(p: *Parser) Error![]*Expr {
        var out: std.ArrayList(*Expr) = .empty;
        while (true) {
            try out.append(p.a, try p.expr());
            if (!p.accept(.comma)) break;
        }
        return out.items;
    }

    fn expr(p: *Parser) Error!*Expr {
        return p.climb(level.or_);
    }

    fn climb(p: *Parser, min: u8) Error!*Expr {
        try p.enter();
        defer p.leave();
        const start = p.cur.start;
        var l = try p.prefix();
        while (true) {
            const op = p.cur;
            switch (op.kind) {
                .concat, .star, .slash, .percent, .plus, .minus, .amp, .pipe, .shl, .shr => {
                    const lv: u8 = switch (op.kind) {
                        .concat => level.concat,
                        .star, .slash, .percent => level.product,
                        .plus, .minus => level.sum,
                        else => level.bits,
                    };
                    if (lv < min) return l;
                    p.advance();
                    const r = try p.climb(lv + 1);
                    const bop: ast.BinaryOp = switch (op.kind) {
                        .concat => .concat,
                        .star => .mul,
                        .slash => .div,
                        .percent => .rem,
                        .plus => .add,
                        .minus => .sub,
                        .amp => .bit_and,
                        .pipe => .bit_or,
                        .shl => .shl,
                        else => .shr,
                    };
                    l = try p.mk(.{ .binary = .{ .op = bop, .l = l, .r = r } }, start, @max(l.height, r.height) + 1);
                },
                .lt, .le, .gt, .ge, .eq, .ne => {
                    const rel = op.kind != .eq and op.kind != .ne;
                    const lv: u8 = if (rel) level.relation else level.equality;
                    if (lv < min) return l;
                    p.advance();
                    const r = try p.climb(lv + 1);
                    const cop: ast.CompareOp = switch (op.kind) {
                        .lt => .lt,
                        .le => .le,
                        .gt => .gt,
                        .ge => .ge,
                        .eq => .eq,
                        else => .ne,
                    };
                    l = try p.mk(.{ .compare = .{ .op = cop, .l = l, .r = r } }, start, @max(l.height, r.height) + 1);
                },
                .word => l = (try p.wordOperator(l, start, min)) orelse return l,
                else => return l,
            }
        }
    }

    /// AND, OR, IS, IN, LIKE, BETWEEN, COLLATE ... after `l`; null if none applies here.
    fn wordOperator(p: *Parser, l: *Expr, start: u32, min: u8) Error!?*Expr {
        if (p.isWord("collate")) {
            if (level.collate < min) return null;
            p.advance();
            return try p.mk(.{ .collate = .{ .e = l, .name = try p.name() } }, start, l.height + 1);
        }
        if (p.isWord("and")) {
            if (level.and_ < min) return null;
            p.advance();
            const r = try p.climb(level.and_ + 1);
            return try p.mk(.{ .and_ = .{ .l = l, .r = r } }, start, @max(l.height, r.height) + 1);
        }
        if (p.isWord("or")) {
            if (level.or_ < min) return null;
            p.advance();
            const r = try p.climb(level.or_ + 1);
            return try p.mk(.{ .or_ = .{ .l = l, .r = r } }, start, @max(l.height, r.height) + 1);
        }
        if (level.equality < min) return null;
        const operand = level.equality + 1;
        if (p.acceptWord("isnull")) return try p.mk(.{ .is_null = .{ .e = l, .not = false } }, start, l.height + 1);
        if (p.acceptWord("notnull")) return try p.mk(.{ .is_null = .{ .e = l, .not = true } }, start, l.height + 1);
        if (p.acceptWord("is")) {
            var not = p.acceptWord("not");
            if (p.isWord("distinct") and p.peekWord("from")) {
                p.advance();
                p.advance();
                not = !not;
            }
            const r = try p.climb(operand);
            if (r.node == .literal and r.node.literal == .null) return try p.mk(.{ .is_null = .{ .e = l, .not = not } }, start, l.height + 1);
            return try p.mk(.{ .compare = .{ .op = if (not) .is_not else .is, .l = l, .r = r } }, start, @max(l.height, r.height) + 1);
        }
        var not = false;
        if (p.isWord("not")) {
            const follows = p.peekWord("in") or p.peekWord("like") or p.peekWord("glob") or p.peekWord("between") or p.peekWord("null") or p.peekWord("match") or p.peekWord("regexp");
            if (!follows) return null;
            p.advance();
            if (p.acceptWord("null")) return try p.mk(.{ .is_null = .{ .e = l, .not = true } }, start, l.height + 1);
            not = true;
        }
        if (p.acceptWord("between")) {
            const lo = try p.climb(operand);
            try p.expectWord("and");
            const hi = try p.climb(operand);
            return try p.mk(.{ .between = .{ .e = l, .lo = lo, .hi = hi, .not = not } }, start, @max(l.height, lo.height, hi.height) + 1);
        }
        if (p.isWord("like") or p.isWord("glob")) {
            const glob = p.isWord("glob");
            p.advance();
            const pat = try p.climb(operand);
            var esc: ?*Expr = null;
            if (p.acceptWord("escape")) esc = try p.climb(operand);
            const h = @max(l.height, pat.height, if (esc) |e| e.height else 0) + 1;
            return try p.mk(.{ .like = .{ .glob = glob, .e = l, .pattern = pat, .escape = esc, .not = not } }, start, h);
        }
        if (p.acceptWord("in")) return try p.inOperator(l, start, not);
        if (p.isWord("match") or p.isWord("regexp")) return p.unsupported("MATCH and REGEXP");
        return if (not) p.unexpected() else null;
    }

    fn inOperator(p: *Parser, l: *Expr, start: u32, not: bool) Error!*Expr {
        if (!p.accept(.lparen)) {
            // x IN table
            const t = try p.objectName();
            const cols = try p.a.alloc(ast.ResultColumn, 1);
            cols[0] = .star;
            const from = try p.a.alloc(ast.FromItem, 1);
            from[0] = .{ .source = .{ .table = .{ .schema = null, .name = t } } };
            const cores = try p.a.alloc(ast.Core, 1);
            cores[0] = .{ .body = .{ .select = .{ .columns = cols, .from = from } } };
            const s = try p.create(ast.Select{ .cores = cores });
            return p.mk(.{ .in_select = .{ .e = l, .select = s, .not = not } }, start, l.height + 1);
        }
        if (p.isWord("select") or p.isWord("values") or p.isWord("with")) {
            const s = try p.selectWith();
            try p.expect(.rparen);
            return p.mk(.{ .in_select = .{ .e = l, .select = s, .not = not } }, start, l.height + 1);
        }
        const list: []*Expr = if (p.cur.kind == .rparen) &.{} else try p.exprList();
        try p.expect(.rparen);
        var h = l.height;
        for (list) |e| h = @max(h, e.height);
        return p.mk(.{ .in_list = .{ .e = l, .list = list, .not = not } }, start, h + 1);
    }

    fn prefix(p: *Parser) Error!*Expr {
        const start = p.cur.start;
        const op: ast.UnaryOp = switch (p.cur.kind) {
            .minus => .neg,
            .plus => .pos,
            .tilde => .bit_not,
            .word => if (p.isWord("not") and !p.peekWord("exists")) .not else return p.primary(),
            else => return p.primary(),
        };
        p.advance();
        if (op == .neg and (p.cur.kind == .integer or p.cur.kind == .float)) return p.negated(start);
        const e = try p.climb(if (op == .not) level.not else level.unary);
        return p.mk(.{ .unary = .{ .op = op, .e = e } }, start, e.height + 1);
    }

    /// A number after a minus sign, so that -9223372036854775808 is an integer.
    fn negated(p: *Parser, start: u32) Error!*Expr {
        const t = p.cur.text(p.src);
        if (p.cur.kind == .integer and std.mem.eql(u8, t, "9223372036854775808")) {
            p.advance();
            return p.mk(.{ .literal = .{ .int = std.math.minInt(i64) } }, start, 1);
        }
        const e = try p.primary();
        return p.mk(.{ .unary = .{ .op = .neg, .e = e } }, start, e.height + 1);
    }

    fn integerLiteral(p: *Parser, t: []const u8) Error!ast.Value {
        if (t.len > 2 and (t[1] | 0x20) == 'x') {
            const digits = std.mem.trimStart(u8, t[2..], "0");
            if (digits.len > 16) return p.diag.fail(error.Sql, "hex literal too big: {s}", .{t});
            const v = if (digits.len == 0) 0 else std.fmt.parseInt(u64, digits, 16) catch return p.unexpected();
            return .{ .int = @bitCast(v) };
        }
        const i = num.parseInt(t);
        return if (i.overflow) .{ .real = num.parse(t).value } else .{ .int = i.value };
    }

    fn primary(p: *Parser) Error!*Expr {
        const t = p.cur;
        const s = t.text(p.src);
        switch (t.kind) {
            .integer => {
                const v = try p.integerLiteral(s);
                p.advance();
                return p.mk(.{ .literal = v }, t.start, 1);
            },
            .float => {
                p.advance();
                return p.mk(.{ .literal = .{ .real = num.parse(s).value } }, t.start, 1);
            },
            .string => {
                const v = try p.unquote(t);
                p.advance();
                return p.mk(.{ .literal = .{ .text = v } }, t.start, 1);
            },
            .blob => {
                const hex = s[2 .. s.len - 1];
                const out = try p.a.alloc(u8, hex.len / 2);
                _ = std.fmt.hexToBytes(out, hex) catch return p.unexpected();
                p.advance();
                return p.mk(.{ .literal = .{ .blob = out } }, t.start, 1);
            },
            .param => {
                const n = try p.parameter(s);
                p.advance();
                return p.mk(.{ .param = n }, t.start, 1);
            },
            .lparen => {
                p.advance();
                if (p.isWord("select") or p.isWord("values") or p.isWord("with")) {
                    const q = try p.selectWith();
                    try p.expect(.rparen);
                    return p.mk(.{ .subquery = q }, t.start, 1);
                }
                const e = try p.expr();
                if (p.cur.kind == .comma) return p.unsupported("a row value");
                try p.expect(.rparen);
                return e;
            },
            .quoted => return p.columnOrCall(),
            .word => {
                if (p.acceptWord("null")) return p.mk(.{ .literal = .null }, t.start, 1);
                if (p.acceptWord("case")) return p.caseExpr(t.start);
                if (p.acceptWord("cast")) {
                    try p.expect(.lparen);
                    const e = try p.expr();
                    try p.expectWord("as");
                    const ty = try p.typeName();
                    try p.expect(.rparen);
                    return p.mk(.{ .cast = .{ .e = e, .type_name = ty } }, t.start, e.height + 1);
                }
                const not = p.isWord("not"); // NOT EXISTS
                if (not) p.advance();
                if (p.acceptWord("exists")) {
                    try p.expect(.lparen);
                    const q = try p.selectWith();
                    try p.expect(.rparen);
                    const e = try p.mk(.{ .exists = q }, t.start, 1);
                    return if (not) p.mk(.{ .unary = .{ .op = .not, .e = e } }, t.start, 2) else e;
                }
                if (p.isWord("raise") and p.peeked.kind == .lparen) return p.unsupported("RAISE");
                inline for (.{ "current_time", "current_date", "current_timestamp" }) |w| if (p.isWord(w)) return p.unsupported("CURRENT_TIME, CURRENT_DATE or CURRENT_TIMESTAMP");
                if (p.peeked.kind != .dot and p.peeked.kind != .lparen) {
                    if (p.acceptWord("true")) return p.mk(.{ .boolean = true }, t.start, 1);
                    if (p.acceptWord("false")) return p.mk(.{ .boolean = false }, t.start, 1);
                }
                return p.columnOrCall();
            },
            else => return p.unexpected(),
        }
    }

    fn parameter(p: *Parser, s: []const u8) Error!u32 {
        if (s[0] == '?') {
            if (s.len == 1) return p.addParam(null);
            const n = std.fmt.parseInt(u32, s[1..], 10) catch 0;
            if (n < 1 or n > p.limits.params) return p.diag.fail(error.Sql, "variable number must be between ?1 and ?{d}", .{p.limits.params});
            while (p.names.items.len < n) try p.names.append(p.a, null);
            return n;
        }
        for (p.names.items, 1..) |have, i| if (have) |h| if (std.mem.eql(u8, h, s)) return @intCast(i);
        return p.addParam(s);
    }

    fn addParam(p: *Parser, n: ?[]const u8) Error!u32 {
        if (p.names.items.len >= p.limits.params) return p.diag.fail(error.Limit, "too many SQL variables", .{});
        try p.names.append(p.a, n);
        return @intCast(p.names.items.len);
    }

    fn caseExpr(p: *Parser, start: u32) Error!*Expr {
        var h: u32 = 0;
        const base = if (p.isWord("when")) null else try p.expr();
        if (base) |b| h = b.height;
        var whens: std.ArrayList(ast.When) = .empty;
        while (p.acceptWord("when")) {
            const w = try p.expr();
            try p.expectWord("then");
            const t = try p.expr();
            h = @max(h, w.height, t.height);
            try whens.append(p.a, .{ .when = w, .then = t });
        }
        if (whens.items.len == 0) return p.unexpected();
        const els = if (p.acceptWord("else")) try p.expr() else null;
        if (els) |e| h = @max(h, e.height);
        try p.expectWord("end");
        return p.mk(.{ .case = .{ .base = base, .whens = whens.items, .else_ = els } }, start, h + 1);
    }

    fn columnOrCall(p: *Parser) Error!*Expr {
        const start = p.cur.start;
        const callable = p.cur.kind == .word and p.peeked.kind == .lparen;
        if (!callable and !p.isName(p.cur)) return p.unexpected();
        const quoted_call = p.cur.kind == .quoted and p.peeked.kind == .lparen;
        // "left(", "replace(" and the like: any word before a parenthesis names a function,
        // except the reserved ones SQLite refuses too.
        if (callable and reserved.has(p.cur.text(p.src))) return p.unexpected();
        const first = try p.name();
        if (callable or quoted_call) return p.call(first, start);
        if (!p.accept(.dot)) return p.mk(.{ .column = .{ .name = first } }, start, 1);
        const second = try p.name();
        if (!p.accept(.dot)) return p.mk(.{ .column = .{ .table = first, .name = second } }, start, 1);
        try p.checkSchema(first);
        return p.mk(.{ .column = .{ .schema = first, .table = second, .name = try p.name() } }, start, 1);
    }

    fn call(p: *Parser, fname: []const u8, start: u32) Error!*Expr {
        try p.expect(.lparen);
        var c: ast.Call = .{ .name = fname, .args = &.{} };
        if (p.accept(.star)) {
            c.star = true;
        } else if (p.cur.kind != .rparen) {
            c.distinct = p.acceptWord("distinct");
            if (!c.distinct) _ = p.acceptWord("all");
            c.args = try p.exprList();
            try p.checkCount(c.args.len, p.limits.function_args, "function arguments");
            if (p.acceptWord("order")) {
                try p.expectWord("by");
                c.order_by = try p.orderTerms();
            }
        }
        try p.expect(.rparen);
        if (p.isWord("filter") and p.peeked.kind == .lparen) {
            p.advance();
            p.advance();
            try p.expectWord("where");
            c.filter = try p.expr();
            try p.expect(.rparen);
        }
        if (p.isWord("over")) return p.unsupported("a window function");
        var h: u32 = if (c.filter) |f| f.height else 0;
        for (c.args) |a| h = @max(h, a.height);
        for (c.order_by) |o| h = @max(h, o.e.height);
        return p.mk(.{ .call = c }, start, h + 1);
    }
};
