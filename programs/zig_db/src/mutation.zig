//! Compile-time fault switches for the mutation tests (MUTATIONS.md). Each breaks one
//! durability or isolation rule on purpose; `zig build mutants` builds the fuzzer with
//! each one and requires it to fail. A normal build has `.none` and every check below
//! folds away.

const std = @import("std");
const options = @import("zig_db_options");

pub const Mutation = enum {
    none,
    /// commit() never calls sync().
    skip_fsync,
    /// The metapage is written after the sync, so commit() returns before it is durable.
    meta_after_fsync,
    /// Pages are accepted without checking their checksum.
    skip_checksum,
    /// The writer ignores open readers when deciding which freed pages to reuse.
    reuse_reader_pages,
    /// Every commit overwrites the current metapage instead of the other slot.
    same_meta_slot,
    /// A writable open does not burn a transaction id, so a crashed attempt's id is reused.
    no_txn_burn,
};

pub const active: Mutation = std.meta.stringToEnum(Mutation, options.mutation) orelse
    @compileError("unknown -Dmutation value");

pub inline fn is(m: Mutation) bool {
    return active == m;
}
