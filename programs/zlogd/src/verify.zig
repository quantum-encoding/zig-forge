//! Recomputes the hash chain over every segment.
//!
//! What a clean result means: the entries present are the ones the chain was built over, in
//! order, none missing between the first and the last. What it does not mean: the chain has no
//! key, so whoever can write the files can change an entry and recompute everything after it.
//! Only a chain value recorded beforehand somewhere they cannot reach (`expect`) shows that, and
//! only for entries up to that one.
const std = @import("std");
const format = @import("format.zig");
const reader = @import("reader.zig");
const Storage = @import("storage.zig").Storage;

pub const Head = struct { seq: u64, chain: format.Chain };

pub const Problem = struct {
    kind: enum {
        /// Unreadable bytes. `value` is how many.
        damage,
        bad_header,
        /// Sequence numbers are missing before `seq`. `value` is how many.
        missing,
        /// The entry `seq` is not the one the chain was computed over.
        altered,
        /// The segment does not continue the one before it.
        broken_link,
        /// The entry's checksum is right but its contents are not a valid entry.
        invalid_entry,
        /// The recorded value for `seq` is not the one in the log.
        expectation_failed,
    },
    segment: u64,
    offset: u64,
    seq: u64 = 0,
    value: u64 = 0,
};

pub const Report = struct {
    entries: u64 = 0,
    first_seq: u64 = 0,
    /// The last entry; seq 0 when the log is empty.
    head: Head = .{ .seq = 0, .chain = format.zero_chain },
    /// Bytes after the last entry of the newest segment: a write in progress or cut short.
    unfinished: u64 = 0,
    problems: u64 = 0,
    expectation: enum { none, met, failed, not_in_log } = .none,
};

pub fn verify(
    storage: Storage,
    segments: []const u64,
    buf: *[format.block_len]u8,
    expect: ?Head,
    ctx: anytype,
    comptime onProblem: fn (@TypeOf(ctx), Problem) void,
) reader.Error!Report {
    var rep: Report = .{};
    const v: Sink(@TypeOf(ctx), onProblem) = .{ .report = &rep, .ctx = ctx };
    if (expect != null) rep.expectation = .not_in_log;

    // Null: nothing to check the next value against (the start, or after damage).
    var chain: ?format.Chain = null;
    var last_seq: ?u64 = null;
    for (segments, 0..) |id, i| {
        var r = reader.SegmentReader.open(storage, id, buf) catch |err| switch (err) {
            // Removed by the daemon since the list was made.
            error.NotFound => continue,
            else => return err,
        };
        if (r.header) |h| {
            if (h.segment != id) v.problem(.{ .kind = .bad_header, .segment = id, .offset = 0 });
            if (last_seq) |s| if (h.first_seq > s +| 1) {
                v.problem(.{ .kind = .missing, .segment = id, .offset = 0, .seq = h.first_seq, .value = h.first_seq - s - 1 });
                chain = null;
            };
            if (chain) |c| if (!std.mem.eql(u8, &c, &h.prev_chain)) {
                v.problem(.{ .kind = .broken_link, .segment = id, .offset = 0, .seq = h.first_seq });
            };
            chain = r.header_chain;
            last_seq = h.first_seq -| 1;
        } else {
            v.problem(.{ .kind = .bad_header, .segment = id, .offset = 0 });
            chain = null;
        }
        while (true) switch (try r.next()) {
            .entry => |e| {
                if (last_seq) |s| if (e.seq != s +| 1) {
                    v.problem(.{ .kind = .missing, .segment = id, .offset = e.offset, .seq = e.seq, .value = e.seq -| s -| 1 });
                    chain = null;
                };
                if (chain) |c| if (!std.mem.eql(u8, &format.chainEntry(&c, e.seq, e.payload), &e.chain)) {
                    v.problem(.{ .kind = .altered, .segment = id, .offset = e.offset, .seq = e.seq });
                };
                if (@import("entry.zig").View.decode(e.payload)) |_| {} else |_| {
                    v.problem(.{ .kind = .invalid_entry, .segment = id, .offset = e.offset, .seq = e.seq });
                }
                if (expect) |x| if (x.seq == e.seq) {
                    if (std.mem.eql(u8, &x.chain, &e.chain)) {
                        rep.expectation = .met;
                    } else {
                        rep.expectation = .failed;
                        v.problem(.{ .kind = .expectation_failed, .segment = id, .offset = e.offset, .seq = e.seq });
                    }
                };
                // Carry on from the stored value, so one altered entry is reported once.
                chain = e.chain;
                last_seq = e.seq;
                if (rep.entries == 0) rep.first_seq = e.seq;
                rep.entries += 1;
                rep.head = .{ .seq = e.seq, .chain = e.chain };
            },
            .damage => |d| {
                v.problem(.{ .kind = .damage, .segment = id, .offset = d.offset, .value = d.len });
                chain = null;
            },
            .end => |e| {
                if (e.unfinished > 0) {
                    if (i + 1 == segments.len) {
                        rep.unfinished = e.unfinished;
                    } else {
                        v.problem(.{ .kind = .damage, .segment = id, .offset = e.offset, .value = e.unfinished });
                        chain = null;
                    }
                }
                break;
            },
        };
    }
    return rep;
}

fn Sink(comptime Ctx: type, comptime onProblem: fn (Ctx, Problem) void) type {
    return struct {
        report: *Report,
        ctx: Ctx,
        fn problem(s: @This(), p: Problem) void {
            s.report.problems += 1;
            onProblem(s.ctx, p);
        }
    };
}
