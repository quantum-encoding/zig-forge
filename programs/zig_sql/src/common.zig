//! What every layer shares: the error set, the message that goes with an error, limits.

const std = @import("std");

pub const Error = error{
    /// The statement is wrong: syntax, or names that do not resolve.
    Sql,
    /// Valid SQL outside the supported subset (README).
    Unsupported,
    /// A NOT NULL, UNIQUE, PRIMARY KEY, CHECK or FOREIGN KEY rule was broken.
    Constraint,
    /// A value that cannot be stored where it was sent (a non-integer rowid).
    Mismatch,
    /// A value or statement over its size limit.
    TooBig,
    /// Another configured limit: nesting, terms, memory.
    Limit,
    /// `Connection.interrupt` was set.
    Interrupted,
    /// Another writer is active, or the snapshot is too old to write from.
    Busy,
    ReadOnly,
    /// The file is damaged, or was not written by zig_sql.
    Corrupt,
    NotADatabase,
    Io,
    NoSpace,
    OutOfMemory,
    /// The API was used out of order.
    Misuse,
};

/// Every bound that hostile SQL or a hostile file runs into. All are per statement.
pub const Limits = struct {
    sql_length: u32 = 16 << 20,
    /// Nested parentheses, subqueries, operators waiting for their right side.
    parse_depth: u32 = 400,
    /// Height of an expression tree (`a+a+a...` is as high as it is long).
    expr_height: u32 = 1000,
    /// Bound expression nodes, all views and subqueries expanded.
    nodes: u32 = 1 << 20,
    /// Levels of SELECT inside SELECT, views included.
    select_depth: u32 = 48,
    columns: u32 = 2000,
    from_items: u32 = 64,
    compound: u32 = 500,
    params: u32 = 32766,
    function_args: u32 = 127,
    /// Longest text or blob a statement may build or store.
    value_length: u32 = 64 << 20,
    /// Memory one statement may hold at once (sorts, groups, hash tables, results).
    memory: usize = 1 << 30,
    /// Cascade steps one row change may trigger.
    cascade_depth: u32 = 64,
    pattern_length: u32 = 50000,
};

/// The text that explains the last error.
pub const Diag = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    pub fn message(d: *const Diag) []const u8 {
        return d.buf[0..d.len];
    }

    pub fn clear(d: *Diag) void {
        d.len = 0;
    }

    /// Record a message and hand the error back; a long message is cut, not lost.
    pub fn fail(d: *Diag, e: Error, comptime fmt: []const u8, args: anytype) Error {
        var w: std.Io.Writer = .fixed(&d.buf);
        w.print(fmt, args) catch {};
        d.len = w.end;
        return e;
    }
};

pub fn eqlName(x: []const u8, y: []const u8) bool {
    return std.ascii.eqlIgnoreCase(x, y);
}
