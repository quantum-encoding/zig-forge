//! The writer: appends entries to the newest segment, starts new segments, removes old ones, and
//! puts the log right after a crash.
//!
//! What survives: every entry appended before the last successful `sync`. Entries after it may be
//! lost, but whatever is read back is always an entry that was appended, whole and in order.
const std = @import("std");
const format = @import("format.zig");
const storage_mod = @import("storage.zig");
const reader = @import("reader.zig");
const Storage = storage_mod.Storage;

/// Segment files the log will handle at once, whatever the options say.
pub const segments_cap = 4096;

pub const Options = struct {
    /// A segment is closed before it would grow past this.
    segment_max: u64 = 16 * 1024 * 1024,
    /// The oldest segments are removed so that all of them, with the newest full, fit in this.
    total_max: u64 = 256 * 1024 * 1024,
    segments_max: usize = 1024,

    pub fn valid(o: Options) bool {
        return o.segment_max >= 2 * format.block_len and o.segment_max <= 1 << 40 and
            o.total_max >= 2 * o.segment_max and o.segments_max >= 2 and o.segments_max < segments_cap;
    }
};

pub const Recovery = struct {
    /// Bytes of an unfinished write that were cut off the newest segment.
    cut: u64 = 0,
    /// The newest segment holds damage that is not an unfinished write; it was left as it is and
    /// a new segment was started.
    damaged: bool = false,
    /// A segment whose creation a crash interrupted was removed.
    removed_empty: bool = false,
};

pub const AppendError = storage_mod.Error || error{EntryTooLong};
pub const OpenError = reader.Error || error{InvalidOptions};

pub const Log = struct {
    storage: Storage,
    options: Options,
    boot: [16]u8,
    /// Sequence number and chain value of the last entry.
    seq: u64 = 0,
    chain: format.Chain = format.zero_chain,
    /// Length of the newest segment.
    end: u64 = 0,
    next_segment: u64 = 1,
    /// Nothing more may be appended to the newest segment.
    closed: bool = true,
    dirty: bool = false,
    recovery: Recovery = .{},
    removed_segments: u64 = 0,
    /// Times entries already appended could not be made durable.
    sync_failures: u64 = 0,
    count: usize = 0,
    segments: [segments_cap]Segment = undefined,
    scratch: [format.block_len]u8 = undefined,

    const Segment = struct { id: u64, size: u64 };

    /// Open the log and repair it. The caller must be its only writer. `now` is the realtime
    /// clock in nanoseconds, stored in a new segment's header.
    pub fn open(l: *Log, storage: Storage, options: Options, boot: [16]u8, now: i64) OpenError!void {
        if (!options.valid()) return error.InvalidOptions;
        l.* = .{ .storage = storage, .options = options, .boot = boot };
        var ids: [segments_cap]u64 = undefined;
        for (try storage.list(&ids)) |id| {
            l.segments[l.count] = .{ .id = id, .size = try storage.size(id) };
            l.count += 1;
        }
        if (l.count > 0) l.next_segment = l.segments[l.count - 1].id +| 1;
        try l.recover();
        if (l.closed) try l.rotate(now);
    }

    fn recover(l: *Log) OpenError!void {
        var newest = true;
        var i = l.count;
        while (i > 0) {
            i -= 1;
            const seg = l.segments[i];
            var r = try reader.SegmentReader.open(l.storage, seg.id, &l.scratch);
            // A crash between creating a segment and syncing its header leaves this, and
            // nothing else does: entries are only written after the header is durable.
            if (newest and r.header == null and seg.size <= format.header_len) {
                try l.storage.remove(seg.id);
                l.count -= 1;
                l.recovery.removed_empty = true;
                continue;
            }
            var found = false;
            var damage_after = false;
            var damage_any = false;
            const end = while (true) switch (try r.next()) {
                .entry => |e| {
                    l.seq = e.seq;
                    l.chain = e.chain;
                    found = true;
                    damage_after = false;
                },
                .damage => {
                    damage_after = true;
                    damage_any = true;
                },
                .end => |e| break e,
            };
            if (!found) if (r.header) |h| {
                l.seq = h.first_seq -| 1;
                l.chain = r.header_chain;
                found = true;
            };
            if (newest) {
                newest = false;
                l.recovery.damaged = damage_any or r.header == null;
                if (r.header != null and !damage_after) try l.settle(i, end.offset, end.unfinished);
            }
            if (found) return;
        }
    }

    /// Decide what to do with the bytes after the newest segment's last entry.
    fn settle(l: *Log, index: usize, end: u64, unfinished: u64) OpenError!void {
        const id = l.segments[index].id;
        if (unfinished > 0) {
            // The torn frame's own magic is where that frame was put: right here, or after
            // padding at the next block. Another one further in means whole entries may lie
            // behind a damaged one: keep the bytes, for a person to look at. (A torn message can
            // hold the magic too; that costs a new segment, nothing more.)
            const size = end + unfinished;
            var at = end;
            const boundary = std.mem.alignForward(u64, end, format.block_len);
            if (boundary > end and boundary < size) {
                const pad = l.scratch[0..@intCast(boundary - end)];
                if (try l.storage.read(id, end, pad) == pad.len and std.mem.allEqual(u8, pad, 0)) at = boundary;
            }
            at += 8;
            while (at < size) {
                const n = try l.storage.read(id, at, &l.scratch);
                if (n == 0) break;
                if (format.holdsFrameMagic(l.scratch[0..n])) {
                    l.recovery.damaged = true;
                    return;
                }
                at += n;
            }
            try l.storage.truncate(id, end);
            try l.storage.sync(id);
            l.segments[index].size = end;
            l.recovery.cut = unfinished;
        }
        l.end = end;
        l.closed = false;
        // The entries read back may never have been synced before the crash.
        l.dirty = true;
    }

    /// How much larger appending `payload_len` bytes makes the log, padding included.
    pub fn growth(l: *const Log, payload_len: usize) u64 {
        const len = format.frameLen(payload_len);
        const at = format.placeFrame(l.end, payload_len);
        if (!l.closed and at + len <= l.options.segment_max) return at + len - l.end;
        return format.placeFrame(format.header_len, payload_len) + len;
    }

    /// Append one encoded entry. On an error nothing was appended and the log is still usable.
    pub fn append(l: *Log, payload: []const u8, now: i64) AppendError!u64 {
        if (payload.len > format.max_payload) return error.EntryTooLong;
        const len = format.frameLen(payload.len);
        var at = format.placeFrame(l.end, payload.len);
        if (l.closed or at + len > l.options.segment_max) {
            try l.rotate(now);
            at = format.placeFrame(l.end, payload.len);
        }
        const seq = std.math.add(u64, l.seq, 1) catch return error.Failed;
        const chain = format.chainEntry(&l.chain, seq, payload);
        const buf = l.scratch[0..len];
        @memcpy(buf[format.frame_head_len..][0..payload.len], payload);
        format.sealFrame(buf, payload.len, seq, &chain);
        const id = l.segments[l.count - 1].id;
        l.dirty = true;
        l.storage.write(id, at, buf) catch |err| {
            // Take back what was written of it. If even that fails, leave the segment alone.
            l.storage.truncate(id, l.end) catch {
                l.closed = true;
            };
            return err;
        };
        l.seq = seq;
        l.chain = chain;
        l.end = at + len;
        l.segments[l.count - 1].size = l.end;
        return seq;
    }

    /// Make every entry appended so far durable.
    pub fn sync(l: *Log) storage_mod.Error!void {
        if (!l.dirty) return;
        // After a failed sync the kernel may have dropped the pages and will report success next
        // time, so this segment cannot be trusted any more: say so once and start another.
        l.dirty = false;
        errdefer l.sync_failures += 1;
        l.storage.sync(l.segments[l.count - 1].id) catch |err| {
            l.closed = true;
            return err;
        };
    }

    fn rotate(l: *Log, now: i64) storage_mod.Error!void {
        // Counted in `sync_failures`; it must not stop the log from moving on.
        l.sync() catch {};
        l.closed = true;
        l.makeRoom();
        if (l.count == segments_cap) return error.TooManySegments;

        const id = l.next_segment;
        const first_seq = std.math.add(u64, l.seq, 1) catch return error.Failed;
        // Never use a number twice, even if removing a half-made file fails.
        l.next_segment = std.math.add(u64, id, 1) catch return error.Failed;
        const header = format.encodeHeader(.{
            .segment = id,
            .first_seq = first_seq,
            .created = now,
            .boot = l.boot,
            .prev_chain = l.chain,
        });
        try l.storage.create(id);
        errdefer l.storage.remove(id) catch {};
        try l.storage.write(id, 0, &header);
        // Both must be durable before any entry: recovery removes a short file without a header.
        try l.storage.sync(id);
        try l.storage.syncNames();
        l.segments[l.count] = .{ .id = id, .size = header.len };
        l.count += 1;
        l.end = header.len;
        l.chain = format.chainHeader(&header);
        l.closed = false;
    }

    /// Remove the oldest segments until a full new one fits.
    fn makeRoom(l: *Log) void {
        var total: u64 = l.options.segment_max;
        for (l.segments[0..l.count]) |s| total +|= s.size;
        var drop: usize = 0;
        while (drop < l.count and (total > l.options.total_max or l.count - drop >= l.options.segments_max)) {
            l.storage.remove(l.segments[drop].id) catch |err| switch (err) {
                error.NotFound => {},
                // Try again at the next rotation.
                else => break,
            };
            total -|= l.segments[drop].size;
            drop += 1;
        }
        l.removed_segments += drop;
        std.mem.copyForwards(Segment, l.segments[0 .. l.count - drop], l.segments[drop..l.count]);
        l.count -= drop;
    }
};
