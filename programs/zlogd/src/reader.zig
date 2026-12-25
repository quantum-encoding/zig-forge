//! Reads one segment, block by block. Never trusts a length or an offset it has not checked, and
//! never resumes after damage anywhere but at a block boundary (see format.zig).
const std = @import("std");
const format = @import("format.zig");
const Storage = @import("storage.zig").Storage;
const StorageError = @import("storage.zig").Error;

pub const Entry = struct {
    segment: u64,
    offset: u64,
    seq: u64,
    chain: format.Chain,
    /// Points into the reader's buffer; good until the next call.
    payload: []const u8,
};

pub const Item = union(enum) {
    entry: Entry,
    /// Bytes that are neither an entry nor padding, with readable blocks after them.
    damage: struct { segment: u64, offset: u64, len: u64 },
    /// No more entries. `offset` is the end of the last one; `unfinished` counts the bytes after
    /// it, which in the newest segment are a write in progress or one a crash cut short.
    /// `refresh` and `next` continue from here once the file has grown.
    end: struct { offset: u64, unfinished: u64 },
};

pub const Error = StorageError || error{UnsupportedVersion};

pub const SegmentReader = struct {
    storage: Storage,
    segment: u64,
    buf: *[format.block_len]u8,
    /// Null when the header is damaged or not written yet.
    header: ?format.Header = null,
    header_chain: format.Chain = format.zero_chain,
    block: u64 = 0,
    have: usize = 0,
    pos: usize = 0,
    /// End of the last entry read (or of the header).
    last_end: u64 = 0,
    last_seq: u64 = 0,
    /// The current block was read after the next one existed, so the writer is done with it.
    settled: bool = false,

    pub fn open(storage: Storage, segment: u64, buf: *[format.block_len]u8) Error!SegmentReader {
        var r: SegmentReader = .{ .storage = storage, .segment = segment, .buf = buf };
        try r.refresh();
        return r;
    }

    /// Read the current block again, to see what was appended since.
    pub fn refresh(r: *SegmentReader) Error!void {
        r.have = try r.storage.read(r.segment, r.block * format.block_len, r.buf);
        // A failed append is cut off again, so the file may have become shorter.
        if (r.block == 0 and r.pos < format.header_len and r.have >= format.header_len) {
            if (format.decodeHeader(r.buf[0..format.header_len])) |h| {
                r.header = h;
                r.header_chain = format.chainHeader(r.buf[0..format.header_len]);
            } else |err| switch (err) {
                error.UnsupportedVersion => return error.UnsupportedVersion,
                error.BadHeader => {},
            }
            r.pos = format.header_len;
            r.last_end = format.header_len;
        }
    }

    /// Start at an entry's offset, as an earlier pass reported it.
    pub fn seek(r: *SegmentReader, offset: u64) Error!void {
        r.block = offset / format.block_len;
        r.have = try r.storage.read(r.segment, r.block * format.block_len, r.buf);
        r.pos = @intCast(offset % format.block_len);
        r.last_end = offset;
        r.last_seq = 0;
        r.settled = false;
    }

    pub fn next(r: *SegmentReader) Error!Item {
        while (true) {
            if (r.pos >= r.have) {
                if (r.have != format.block_len or !try r.nextExists()) return r.atEnd();
                try r.advance();
                continue;
            }
            const here = r.block * format.block_len + r.pos;
            // Before the header is complete there is nothing to parse.
            if (here < format.header_len) return r.atEnd();
            var bad = false;
            switch (format.parseFrame(r.buf[r.pos..r.have])) {
                .frame => |f| if (f.seq > r.last_seq) {
                    r.pos += f.len;
                    r.last_end = here + f.len;
                    r.last_seq = f.seq;
                    return .{ .entry = .{
                        .segment = r.segment,
                        .offset = here,
                        .seq = f.seq,
                        .chain = f.chain,
                        .payload = f.payload,
                    } };
                } else {
                    bad = true;
                },
                .zeros => {},
                .invalid => bad = true,
            }
            const left = r.have - r.pos;
            if (r.have != format.block_len or !try r.nextExists()) return r.atEnd();
            if (!r.settled) {
                // The writer may have finished this block between our reading it and its
                // starting the next: look again before calling anything damaged or empty.
                r.have = try r.storage.read(r.segment, r.block * format.block_len, r.buf);
                r.settled = true;
                continue;
            }
            try r.advance();
            if (bad) return .{ .damage = .{ .segment = r.segment, .offset = here, .len = left } };
        }
    }

    fn nextExists(r: *SegmentReader) Error!bool {
        var probe: [1]u8 = undefined;
        return try r.storage.read(r.segment, (r.block + 1) * format.block_len, &probe) != 0;
    }

    fn advance(r: *SegmentReader) Error!void {
        r.block += 1;
        r.pos = 0;
        r.settled = false;
        r.have = try r.storage.read(r.segment, r.block * format.block_len, r.buf);
    }

    fn atEnd(r: *SegmentReader) Item {
        const size = r.block * format.block_len + r.have;
        return .{ .end = .{ .offset = r.last_end, .unfinished = size -| r.last_end } };
    }
};
