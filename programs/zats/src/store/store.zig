//! Storage Interface for JetStream Messages
//!
//! Defines the StoredMessage type and the MessageStore vtable interface.
//! Implementations (memory, file) provide the concrete storage backend.

const std = @import("std");

pub const StoredMessage = struct {
    sequence: u64,
    subject: []const u8,
    headers: ?[]const u8,
    data: []const u8,
    timestamp_ns: i64,
    raw_size: usize, // headers + data size for accounting

    /// What the slices point into, when that is the caller's to free; else they are good until
    /// the store changes.
    owned: ?[]u8 = null,

    pub fn release(self: *const StoredMessage, allocator: std.mem.Allocator) void {
        if (self.owned) |o| allocator.free(o);
    }

    /// Total size used for limit accounting.
    pub fn size(self: *const StoredMessage) usize {
        return self.raw_size;
    }
};

pub const StoreError = error{
    NotFound,
    StoreFailed,
    OutOfMemory,
};

/// What a store takes from the machine, everything counted.
pub const Footprint = struct { memory: u64 = 0, storage: u64 = 0 };

pub const MessageStore = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        store: *const fn (ptr: *anyopaque, seq: u64, subject: []const u8, headers: ?[]const u8, data: []const u8, timestamp_ns: i64) StoreError!void,
        load: *const fn (ptr: *anyopaque, seq: u64) ?StoredMessage,
        delete: *const fn (ptr: *anyopaque, seq: u64) bool,
        purge: *const fn (ptr: *anyopaque, subject_filter: ?[]const u8) u64,
        loadBySubject: *const fn (ptr: *anyopaque, subject: []const u8) ?StoredMessage,
        bytes: *const fn (ptr: *anyopaque) u64,
        count: *const fn (ptr: *anyopaque) u64,
        time: *const fn (ptr: *anyopaque, seq: u64) ?i64,
        subject: *const fn (ptr: *anyopaque, seq: u64) ?[]const u8,
        /// The highest sequence there ever was, deleted ones included.
        lastSeq: *const fn (ptr: *anyopaque) u64,
        footprint: *const fn (ptr: *anyopaque) Footprint,
        sync: *const fn (ptr: *anyopaque) void,
    };

    pub fn store(self: *const MessageStore, seq: u64, subject: []const u8, headers: ?[]const u8, data: []const u8, timestamp_ns: i64) StoreError!void {
        return self.vtable.store(self.ptr, seq, subject, headers, data, timestamp_ns);
    }

    pub fn load(self: *const MessageStore, seq: u64) ?StoredMessage {
        return self.vtable.load(self.ptr, seq);
    }

    pub fn delete(self: *const MessageStore, seq: u64) bool {
        return self.vtable.delete(self.ptr, seq);
    }

    pub fn purge(self: *const MessageStore, subject_filter: ?[]const u8) u64 {
        return self.vtable.purge(self.ptr, subject_filter);
    }

    pub fn loadBySubject(self: *const MessageStore, subject: []const u8) ?StoredMessage {
        return self.vtable.loadBySubject(self.ptr, subject);
    }

    pub fn bytes(self: *const MessageStore) u64 {
        return self.vtable.bytes(self.ptr);
    }

    pub fn count(self: *const MessageStore) u64 {
        return self.vtable.count(self.ptr);
    }

    /// When a message came, without reading it.
    pub fn time(self: *const MessageStore, seq: u64) ?i64 {
        return self.vtable.time(self.ptr, seq);
    }

    /// The subject of a message, without reading it.
    pub fn subjectOf(self: *const MessageStore, seq: u64) ?[]const u8 {
        return self.vtable.subject(self.ptr, seq);
    }

    pub fn lastSeq(self: *const MessageStore) u64 {
        return self.vtable.lastSeq(self.ptr);
    }

    pub fn footprint(self: *const MessageStore) Footprint {
        return self.vtable.footprint(self.ptr);
    }

    pub fn sync(self: *const MessageStore) void {
        self.vtable.sync(self.ptr);
    }
};
