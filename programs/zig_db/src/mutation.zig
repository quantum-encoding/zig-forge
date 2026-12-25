//! Compile-time fault switches for the mutation tests (MUTATIONS.md). Each breaks one
//! durability or isolation rule on purpose; `zig build mutants` runs the fuzzers with each
//! one and requires them to fail. A normal build has `.none` and every check below folds
//! away; `-Dmutation=selectable` builds one binary that takes the fault as an argument.

const std = @import("std");
const options = @import("zig_db_options");

pub const Mutation = enum {
    none,
    /// Chosen at run time (`select`), so one test binary serves every fault.
    selectable,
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
    /// compact() cuts off pages an open snapshot, or the previous commit, still uses.
    trim_pending_pages,
    /// compact() truncates the file after giving up the writer lock.
    truncate_after_unlock,
    /// compact() ends the file one page too early.
    truncate_short,
    /// Recovery overwrites the older metapage before the commit it adopted is durable.
    burn_before_sync,
    /// Recovery only syncs the commit it adopted, as if the cache still owed it to the medium.
    trust_cached_commit,
    /// Any file of up to two pages without a valid metapage is made a new database.
    create_over_any_small,
    /// Only an empty file is: a creation cut short stays unusable.
    create_over_empty_only,
    /// A file that starts like the first metapage is, whatever follows.
    create_over_torn_garbage,
    /// So is one that reaches into the second page.
    create_over_long,
    /// A new vector links to its neighbours, but they do not link back.
    ann_no_backlinks,
    /// Removing a vector leaves the links to it in its neighbours.
    ann_keep_links,
};

pub const active: Mutation = std.meta.stringToEnum(Mutation, options.mutation) orelse
    @compileError("unknown -Dmutation value");

var chosen: Mutation = .none;

/// Pick the fault of a `selectable` build. False: unknown name, or not such a build.
pub fn select(name: []const u8) bool {
    if (active != .selectable) return false;
    chosen = std.meta.stringToEnum(Mutation, name) orelse return false;
    return true;
}

pub fn current() Mutation {
    return if (active == .selectable) chosen else active;
}

pub inline fn is(m: Mutation) bool {
    return if (active == .selectable) chosen == m else active == m;
}
