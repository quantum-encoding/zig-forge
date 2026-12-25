const std = @import("std");
const parse = @import("parse.zig");
const common = @import("common.zig");

fn tryParse(src: []const u8) common.Error!parse.Result {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: common.Diag = .{};
    return parse.parseStatement(arena.allocator(), src, &.{}, &diag);
}

test "statements that parse" {
    for ([_][]const u8{
        "SELECT 1",
        "select a.*, *, b as 'x', c d from t a, (select 1) b left join c on a.x = c.y where not a = 1 and b between 1 and 2 or c in (1,2) group by 1 having count(*) > 1 order by 1 desc nulls last limit 1 offset 2;",
        "select - a || b collate nocase, x is not distinct from y, exists (select 1), not exists (select 2), case a when 1 then 2 else 3 end",
        "create table t(a integer primary key autoincrement, b varchar(10) not null default 'x' unique, c default (1+2) check (c > 0), foreign key (a, b) references p on delete cascade, unique (a, b)) without rowid",
        "insert or replace into t(a, b) values (1, 2), (?, :n) on conflict (a) do update set b = excluded.b where 1",
        "with x(a) as (select 1), y as (select 2) select * from x, y union all values (1, 2) except select 3, 4",
        "SELECT ALL * FROM ( tab0 AS cor0 CROSS JOIN tab1 AS cor1 )",
        "explain query plan delete from t where a = -9223372036854775808",
    }) |s| _ = tryParse(s) catch |e| {
        std.debug.print("{s}\n", .{s});
        return e;
    };
}

test "statements that do not" {
    for ([_][]const u8{
        "SELECT",                "SELECT 1 1",         "SELECT (1",  "SELECT 'abc",              "SELECT 1 FROM", "SELECT a b c",
        "INSERT t VALUES (1)",   "SELECT x'1'",        "SELECT 1 +", "CREATE TABLE t(",          "SELECT 12abc",  "SELECT 0x",
        "SELECT * FROM t WHERE", "VALUES (1), (2, 3)", "SELECT :",   "explain explain select 1",
    }) |s| try std.testing.expectError(error.Sql, tryParse(s));
}

test "nesting and height are bounded" {
    const a = std.testing.allocator;
    var s: std.ArrayList(u8) = .empty;
    defer s.deinit(a);
    for ([_][]const u8{ "(", "- ", "NOT ", "(SELECT ", "CASE WHEN ", "1+" }) |unit| {
        s.clearRetainingCapacity();
        try s.appendSlice(a, "SELECT ");
        for (0..100000) |_| try s.appendSlice(a, unit);
        try std.testing.expectError(error.Limit, tryParse(s.items));
    }
}

test "random token soup never crashes the parser" {
    const words = [_][]const u8{
        "select ",  "from ",       "t ",    "a ",      "1 ",     "( ",     ") ",       ", ",      "where ",  "and ",     "or ",     "not ",
        "in ",      "* ",          ". ",    "'s' ",    "= ",     "join ",  "left ",    "on ",     "group ",  "by ",      "order ",  "limit ",
        "case ",    "when ",       "then ", "end ",    "null ",  "union ", "all ",     "values ", "insert ", "into ",    "create ", "table ",
        "index ",   "primary ",    "key ",  "unique ", "check ", "with ",  "as ",      "is ",     "like ",   "between ", "exists ", "cast ",
        "\"q ",     "x'00' ",      "? ",    ":p ",     "- ",     "|| ",    "collate ", "nocase ", "update ", "set ",     "delete ", "\xff ",
        "default ", "references ", "; ",
    };
    var prng = std.Random.DefaultPrng.init(11);
    const rnd = prng.random();
    const a = std.testing.allocator;
    for (0..30000) |_| {
        var s: std.ArrayList(u8) = .empty;
        defer s.deinit(a);
        const lead = [_][]const u8{ "", "select ", "create table t ( a ", "insert into t ", "select * from t " };
        try s.appendSlice(a, lead[rnd.uintLessThan(usize, lead.len)]);
        for (0..rnd.uintLessThan(usize, 24)) |_| try s.appendSlice(a, words[rnd.uintLessThan(usize, words.len)]);
        _ = tryParse(s.items) catch {};
    }
}
