// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! The pages that an answer names as its sources.

const std = @import("std");
const reply = @import("reply.zig");
const Allocator = std.mem.Allocator;

pub const Source = struct {
    title: []u8,
    uri: []u8,
    allocator: Allocator,

    pub fn deinit(self: *Source) void {
        self.allocator.free(self.title);
        self.allocator.free(self.uri);
    }

    pub fn jsonStringify(self: Source, jw: anytype) !void {
        try jw.write(.{ .title = self.title, .uri = self.uri });
    }
};

pub const List = struct {
    items: std.ArrayListUnmanaged(Source) = .empty,

    pub fn deinit(self: *List, allocator: Allocator) void {
        for (self.items.items) |*s| s.deinit();
        self.items.deinit(allocator);
    }

    /// Without an address it is no source.
    pub fn add(self: *List, allocator: Allocator, title: ?[]const u8, uri: ?[]const u8) !void {
        const address = uri orelse return;
        if (address.len == 0) return;
        const own_title = try allocator.dupe(u8, title orelse "");
        errdefer allocator.free(own_title);
        const own_uri = try allocator.dupe(u8, address);
        errdefer allocator.free(own_uri);
        try self.items.append(allocator, .{ .title = own_title, .uri = own_uri, .allocator = allocator });
    }

    /// Gemini's `groundingMetadata`
    pub fn addGrounding(self: *List, allocator: Allocator, metadata: ?std.json.Value) !void {
        for (reply.list(metadata orelse return, .{"groundingChunks"})) |chunk| {
            try self.add(allocator, reply.text(chunk, .{ "web", "title" }), reply.text(chunk, .{ "web", "uri" }));
        }
    }
};

pub fn show(sources: []const Source) void {
    if (sources.len == 0) return;
    std.debug.print("\n--- Sources ({d}) ---\n", .{sources.len});
    for (sources, 1..) |src, idx| {
        if (src.title.len > 0) {
            std.debug.print("{d}. {f}\n   {f}\n", .{ idx, reply.line(src.title), reply.line(src.uri) });
        } else {
            std.debug.print("{d}. {f}\n", .{ idx, reply.line(src.uri) });
        }
    }
}
