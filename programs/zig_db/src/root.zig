//! zig_db: an embedded, single-writer, copy-on-write B+tree database in pure Zig.
//! See SPEC.md for the file format, commit protocol and guarantees.

const db = @import("db.zig");
const storage = @import("storage.zig");

pub const Db = db.Db;
pub const Txn = db.Txn;
pub const Cursor = db.Cursor;
pub const Entry = db.Entry;
pub const Options = db.Options;
pub const Access = db.Access;
pub const Recovery = db.Recovery;
pub const CompactOptions = @import("compact.zig").Options;
pub const CompactResult = @import("compact.zig").Result;
pub const Error = db.Error;
pub const max_key = db.max_user_key;
pub const ns_search = db.ns_search;
pub const max_value = db.max_value;

pub const Storage = storage.Storage;
pub const Locks = @import("locks.zig").Locks;
pub const MemStorage = storage.MemStorage;
pub const SimBlockDevice = @import("sim.zig").SimBlockDevice;
pub const CrashStyle = @import("sim.zig").CrashStyle;
pub const FileStorage = @import("file.zig").FileStorage;
pub const SyncMode = @import("file.zig").SyncMode;
pub const unlink = @import("file.zig").unlink;
/// Monotonic time for the benchmarks.
pub const clock = @import("clock.zig");
pub const crc32c = @import("crc32c.zig");
pub const vector = @import("vector.zig");
pub const AnnParams = @import("ann.zig").Params;
pub const text = @import("text.zig");

test {
    _ = @import("crc32c.zig");
    _ = @import("page.zig");
    _ = @import("locks.zig");
    _ = @import("share.zig");
    _ = @import("compact.zig");
    _ = @import("sim.zig");
    _ = @import("oracle.zig");
    _ = @import("toy.zig");
    _ = @import("db.zig");
    _ = @import("db_test.zig");
    _ = @import("creation_test.zig");
    _ = @import("verify.zig");
    _ = @import("crashsweep.zig");
    _ = @import("hostile_test.zig");
    _ = @import("fuzz_db.zig");
    _ = @import("fuzz_multi.zig");
    _ = @import("vector.zig");
    _ = @import("ann.zig");
    _ = @import("ann_test.zig");
    _ = @import("compat_test.zig");
    _ = @import("text.zig");
    _ = @import("sort.zig");
}
