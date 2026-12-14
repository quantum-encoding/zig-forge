// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! Server-sent events: the "interpreting an event stream" rules of the WHATWG
//! HTML Living Standard (§9.2.6). Lines end in CRLF, LF or CR; `data` lines
//! are joined with LF and dispatched at a blank line; `event` names the event;
//! comment lines (leading `:`) and `id`/`retry`/unknown fields are ignored; an
//! event with no blank line after it at end of stream is discarded.

const std = @import("std");

pub const bom = "\xEF\xBB\xBF";

/// Longest line accepted, so a stream without line breaks cannot grow memory
/// without bound.
pub const max_line_len: usize = 16 * 1024 * 1024;

pub const Event = struct {
    data: []const u8,
    /// The `event` field, or "message" when the event set none.
    event: []const u8,
};

/// Field-level state machine. Feed it one line at a time, terminator removed.
pub const Parser = struct {
    data: std.ArrayList(u8) = .empty,
    event_type: std.ArrayList(u8) = .empty,
    /// Buffers of the event last returned are cleared on the next call, so
    /// its slices stay valid until then.
    dispatched: bool = false,

    pub fn deinit(p: *Parser, gpa: std.mem.Allocator) void {
        p.data.deinit(gpa);
        p.event_type.deinit(gpa);
    }

    pub fn feedLine(p: *Parser, gpa: std.mem.Allocator, line: []const u8) !?Event {
        if (p.dispatched) {
            p.data.clearRetainingCapacity();
            p.event_type.clearRetainingCapacity();
            p.dispatched = false;
        }
        if (line.len == 0) {
            if (p.data.items.len == 0) {
                p.event_type.clearRetainingCapacity();
                return null;
            }
            // Every data line appended a trailing LF; the last one is dropped.
            p.data.items.len -= 1;
            p.dispatched = true;
            return .{
                .data = p.data.items,
                .event = if (p.event_type.items.len == 0) "message" else p.event_type.items,
            };
        }
        if (line[0] == ':') return null;

        var field = line;
        var value: []const u8 = "";
        if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
            field = line[0..colon];
            value = line[colon + 1 ..];
            if (value.len > 0 and value[0] == ' ') value = value[1..];
        }
        if (std.mem.eql(u8, field, "data")) {
            try p.data.appendSlice(gpa, value);
            try p.data.append(gpa, '\n');
        } else if (std.mem.eql(u8, field, "event")) {
            p.event_type.clearRetainingCapacity();
            try p.event_type.appendSlice(gpa, value);
        }
        return null;
    }
};

/// Incremental reader: pulls bytes from an `Io.Reader` and returns events as
/// their blank line arrives.
pub const Stream = struct {
    parser: Parser = .{},
    line: std.ArrayList(u8) = .empty,
    /// The previous terminator was CR, so an LF right after it is the same
    /// line break.
    after_cr: bool = false,
    started: bool = false,

    pub fn deinit(s: *Stream, gpa: std.mem.Allocator) void {
        s.parser.deinit(gpa);
        s.line.deinit(gpa);
    }

    /// The next event, or null at end of stream. Slices stay valid until the
    /// next call.
    pub fn next(s: *Stream, gpa: std.mem.Allocator, reader: *std.Io.Reader) !?Event {
        if (!s.started) {
            s.started = true;
            if (reader.peek(bom.len)) |head| {
                if (std.mem.eql(u8, head, bom)) reader.toss(bom.len);
            } else |err| switch (err) {
                error.EndOfStream => {},
                error.ReadFailed => return error.ReadFailed,
            }
        }
        while (true) {
            const byte = reader.takeByte() catch |err| switch (err) {
                error.EndOfStream => return null,
                error.ReadFailed => return error.ReadFailed,
            };
            if (s.after_cr) {
                s.after_cr = false;
                if (byte == '\n') continue;
            }
            if (byte == '\r' or byte == '\n') {
                s.after_cr = byte == '\r';
                const ev = try s.parser.feedLine(gpa, s.line.items);
                s.line.clearRetainingCapacity();
                if (ev) |e| return e;
                continue;
            }
            if (s.line.items.len >= max_line_len) return error.SseLineTooLong;
            try s.line.append(gpa, byte);
        }
    }
};
