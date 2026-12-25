//! zig_sql: an embedded SQL database over zig_db. README.md has the scope, SPEC.md the file
//! format, DECISIONS.md the choices and every difference from SQLite.

const conn = @import("conn.zig");
const common = @import("common.zig");

pub const Connection = conn.Connection;
pub const Statement = conn.Statement;
pub const Options = conn.Options;
pub const Value = @import("value.zig").Value;
pub const Limits = common.Limits;
pub const Error = common.Error;
/// Text forms of values, as SQL shows them.
pub const format = @import("num.zig");
pub const appendQuoted = @import("func.zig").appendQuoted;
/// The key-value store underneath: storages, open options.
pub const zig_db = @import("zig_db");

test {
    _ = @import("num.zig");
    _ = @import("value.zig");
    _ = @import("codec.zig");
    _ = @import("token.zig");
    _ = @import("parse_test.zig");
    _ = @import("func.zig");
    _ = @import("memory.zig");
    _ = @import("sql_test.zig");
    _ = @import("golden_test.zig");
    _ = @import("api_test.zig");
    _ = @import("audit_fuzz.zig");
    _ = @import("stack_test.zig");
    _ = @import("audit_test.zig");
    _ = @import("crash_test.zig");
    _ = @import("hostile_test.zig");
}
