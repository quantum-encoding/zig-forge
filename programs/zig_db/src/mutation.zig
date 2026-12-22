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
    /// The writer does not ask the kernel for other processes' snapshot pins.
    ignore_foreign_pins,
    /// beginRead does not look at the record again after pinning.
    no_pin_recheck,
    /// commit() does not record that it is about to write pages.
    no_inflight_mark,
    /// The commit is published to other processes before its sync.
    publish_before_sync,
    /// A write transaction ignores another process's writer lock.
    no_writer_lock,
    /// After another process committed, the writer keeps its own old view.
    no_handoff_reload,
    /// Free pages loaded from the file count as reusable at once, whoever still reads them.
    ignore_free_tags,
    /// Opening trusts a lock file whose session nobody holds.
    trust_stale_lock_file,
    /// Recovery from a dead writer reuses the next transaction id.
    no_takeover_burn,
    /// A forked child may use its parent's handle.
    skip_fork_check,
    /// Opening does not test that locks are enforced.
    skip_lock_probe,
};

pub const active: Mutation = std.meta.stringToEnum(Mutation, options.mutation) orelse
    @compileError("unknown -Dmutation value");

pub inline fn is(m: Mutation) bool {
    return active == m;
}
