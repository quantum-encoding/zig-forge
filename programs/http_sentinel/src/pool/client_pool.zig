// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

const std = @import("std");
const http_client = @import("../http_client.zig");
const runtime = @import("../runtime.zig");
const HttpClient = http_client.HttpClient;

/// Thread-safe pool of `HttpClient`s. A client serves one borrower at a time
/// and keeps its open connections between borrowers, so work that comes and
/// goes still reuses connections. All clients share one Io runtime.
///
/// Trust anchors set on a borrowed client stay with it. Set them through
/// `Options.ca_bundle_pem`, which applies to every client.
pub const ClientPool = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    owns_runtime: bool,
    options: Options,
    mutex: std.Io.Mutex = .init,
    idle: std.ArrayList(*HttpClient) = .empty,
    /// Clients out on loan.
    borrowed: usize = 0,

    pub const Options = struct {
        /// Idle clients kept. More than this are freed on `release`.
        max_idle: usize = 32,
        /// What every client is set to when it is handed out.
        address_policy: http_client.AddressPolicy = .default,
        request_timeout_ns: u64 = 0,
        /// The only trust anchors, when set. Must outlive the pool.
        ca_bundle_pem: ?[]const u8 = null,
    };

    /// A pool on the process-wide runtime.
    pub fn init(allocator: std.mem.Allocator, options: Options) ClientPool {
        var self = initWithIo(allocator, runtime.acquire(), options);
        self.owns_runtime = true;
        return self;
    }

    /// A pool on the caller's Io, which must outlive it.
    pub fn initWithIo(allocator: std.mem.Allocator, io: std.Io, options: Options) ClientPool {
        return .{ .allocator = allocator, .io = io, .owns_runtime = false, .options = options };
    }

    /// Free the idle clients. Every borrowed client must have been released.
    pub fn deinit(self: *ClientPool) void {
        std.debug.assert(self.borrowed == 0);
        for (self.idle.items) |client| self.destroy(client);
        self.idle.deinit(self.allocator);
        if (self.owns_runtime) runtime.release();
        self.* = undefined;
    }

    /// Borrow a client for one thread. Return it with `release`.
    pub fn acquire(self: *ClientPool) !*HttpClient {
        const reused: ?*HttpClient = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.borrowed += 1;
            break :blk self.idle.pop();
        };
        errdefer {
            self.mutex.lockUncancelable(self.io);
            self.borrowed -= 1;
            self.mutex.unlock(self.io);
        }
        const client = reused orelse try self.create();
        client.request_timeout_ns = self.options.request_timeout_ns;
        client.last_outcome = .{};
        return client;
    }

    /// Return a borrowed client.
    pub fn release(self: *ClientPool, client: *HttpClient) void {
        // A connection opened under another policy was not checked against
        // the pool's.
        if (client.address_policy != self.options.address_policy) {
            client.closeIdleConnections();
            client.address_policy = self.options.address_policy;
        }
        client.clearCapturedError();
        const kept = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.borrowed -= 1;
            if (self.idle.items.len >= self.options.max_idle) break :blk false;
            self.idle.append(self.allocator, client) catch break :blk false;
            break :blk true;
        };
        if (!kept) self.destroy(client);
    }

    fn create(self: *ClientPool) !*HttpClient {
        const client = try self.allocator.create(HttpClient);
        errdefer self.allocator.destroy(client);
        client.* = .initWithIo(self.allocator, self.io);
        errdefer client.deinit();
        client.address_policy = self.options.address_policy;
        if (self.options.ca_bundle_pem) |pem| try client.setCaBundlePem(pem);
        return client;
    }

    fn destroy(self: *ClientPool, client: *HttpClient) void {
        client.deinit();
        self.allocator.destroy(client);
    }
};
