// A payment is credited once, across restarts, crashes and failed writes.

const std = @import("std");
const Dir = std.Io.Dir;
const testing = std.testing;
const store_mod = @import("store.zig");
const types = @import("types.zig");
const Store = store_mod.Store;

const Fixture = struct {
    threaded: std.Io.Threaded,
    dir: []u8,

    fn init(self: *Fixture, name: []const u8) !void {
        self.threaded = .init(std.heap.smp_allocator, .{});
        self.dir = try std.fmt.allocPrint(testing.allocator, "/tmp/zig_ai_payment_test_{s}_{x}", .{ name, std.testing.random_seed });
        Dir.cwd().deleteTree(self.io(), self.dir) catch {};
        try Dir.cwd().createDirPath(self.io(), self.dir);
    }
    fn deinit(self: *Fixture) void {
        Dir.cwd().deleteTree(self.io(), self.dir) catch {};
        testing.allocator.free(self.dir);
        self.threaded.deinit();
    }
    fn io(self: *Fixture) std.Io {
        return self.threaded.io();
    }
    fn open(self: *Fixture) Store {
        var store = Store.init(testing.allocator, self.dir);
        _ = store.recover(self.io());
        return store;
    }
    fn path(self: *Fixture, name: []const u8, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ self.dir, name });
    }
    fn read(self: *Fixture, name: []const u8) ![]u8 {
        var buf: [256]u8 = undefined;
        return Dir.cwd().readFileAlloc(self.io(), try self.path(name, &buf), testing.allocator, .unlimited);
    }
    fn write(self: *Fixture, name: []const u8, data: []const u8) !void {
        var buf: [256]u8 = undefined;
        try Dir.cwd().writeFile(self.io(), .{ .sub_path = try self.path(name, &buf), .data = data });
    }
    fn remove(self: *Fixture, name: []const u8) !void {
        var buf: [256]u8 = undefined;
        try Dir.cwd().deleteFile(self.io(), try self.path(name, &buf));
    }
};

fn addUser(store: *Store, io: std.Io) !void {
    try store.createAccount(io, .{ .id = types.FixedStr64.fromSlice("u1"), .balance_ticks = 100 });
}

fn balance(store: *Store) i64 {
    return store.getAccountLocked("u1").?.balance_ticks;
}

const pay_a = comptimeKey("cs_a");
const pay_b = comptimeKey("cs_b");

fn comptimeKey(comptime id: []const u8) Store.PaymentKey {
    @setEvalBranchQuota(100_000);
    return Store.paymentKey(.stripe, id);
}

test "payment keys: SHA-256 of provider, colon and id" {
    // printf 'stripe:cs_a' | openssl dgst -sha256
    var hex: [64]u8 = undefined;
    types.hexEncode(&pay_a, &hex);
    try testing.expectEqualStrings("b7018905a9ae5c0e4b07cd938fde081b526fbed05df32adb9f597e5a89a70631", &hex);
    try testing.expect(!std.mem.eql(u8, &Store.paymentKey(.apple, "1"), &Store.paymentKey(.google, "1")));
}

test "a payment credited before a restart is a duplicate after it" {
    var fx: Fixture = undefined;
    try fx.init("restart");
    defer fx.deinit();
    {
        var store = fx.open();
        defer store.deinit();
        try addUser(&store, fx.io());
        try testing.expectEqual(.credited, try store.creditPayment(fx.io(), pay_a, "u1", 7));
        try testing.expectEqual(.duplicate, try store.creditPayment(fx.io(), pay_a, "u1", 7));
    }
    for (0..2) |_| {
        var store = fx.open();
        defer store.deinit();
        try testing.expectEqual(107, balance(&store));
        try testing.expectEqual(.duplicate, try store.creditPayment(fx.io(), pay_a, "u1", 7));
        try testing.expectEqual(107, balance(&store));
    }
}

test "a WAL cut anywhere inside the entry has neither the credit nor the payment" {
    var fx: Fixture = undefined;
    try fx.init("cut");
    defer fx.deinit();
    var before: usize = 0;
    {
        var store = fx.open();
        defer store.deinit();
        try addUser(&store, fx.io());
        before = store.wal.sizeBytes(fx.io());
        _ = try store.creditPayment(fx.io(), pay_a, "u1", 7);
    }
    const whole = try fx.read("wal.log");
    defer testing.allocator.free(whole);

    for (before..whole.len) |len| for ([_]bool{ false, true }) |zero_filled| {
        const data = try testing.allocator.dupe(u8, whole);
        defer testing.allocator.free(data);
        @memset(data[len..], 0);
        try fx.write("wal.log", if (zero_filled) data else data[0..len]);
        {
            var store = fx.open();
            defer store.deinit();
            try testing.expectEqual(100, balance(&store));
            // Sent again, and followed by another one.
            try testing.expectEqual(.credited, try store.creditPayment(fx.io(), pay_a, "u1", 7));
            try testing.expectEqual(.credited, try store.creditPayment(fx.io(), pay_b, "u1", 20));
        }
        var store = fx.open();
        defer store.deinit();
        try testing.expectEqual(127, balance(&store));
        try testing.expectEqual(.duplicate, try store.creditPayment(fx.io(), pay_a, "u1", 7));
        try testing.expectEqual(.duplicate, try store.creditPayment(fx.io(), pay_b, "u1", 20));
    };
}

test "a snapshot keeps the payments, also when the WAL it covers is still there" {
    var fx: Fixture = undefined;
    try fx.init("snapshot");
    defer fx.deinit();
    var store = fx.open();
    try addUser(&store, fx.io());
    try store.creditAccount(fx.io(), "u1", 1000);
    _ = try store.creditPayment(fx.io(), pay_a, "u1", 7);
    const wal = try fx.read("wal.log");
    defer testing.allocator.free(wal);
    try store.snapshot(fx.io());
    try testing.expectEqual(0, store.wal.sizeBytes(fx.io()));
    store.deinit();

    for ([_][]const u8{ "", wal }) |left| {
        try fx.write("wal.log", left);
        {
            store = fx.open();
            defer store.deinit();
            try testing.expectEqual(1107, balance(&store));
            try testing.expectEqual(.duplicate, try store.creditPayment(fx.io(), pay_a, "u1", 7));
            _ = try store.creditPayment(fx.io(), pay_b, "u1", 20);
        }
        store = fx.open();
        defer store.deinit();
        try testing.expectEqual(1127, balance(&store));
        try testing.expectEqual(.duplicate, try store.creditPayment(fx.io(), pay_b, "u1", 20));
    }
}

test "a payment that cannot be recorded is not credited, and can be sent again" {
    var fx: Fixture = undefined;
    try fx.init("unrecorded");
    defer fx.deinit();
    {
        var store = fx.open();
        defer store.deinit();
        try addUser(&store, fx.io());

        const good = store.wal.file_path;
        store.wal.file_path = "/nonexistent-directory/wal.log";
        try testing.expectError(error.FileNotFound, store.creditPayment(fx.io(), pay_a, "u1", 7));
        try testing.expectError(error.FileNotFound, store.creditAccount(fx.io(), "u1", 7));
        store.wal.file_path = good;

        // Memory runs out at each allocation in turn.
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
            store.allocator = failing.allocator();
            defer store.allocator = testing.allocator;
            try testing.expectEqual(100, balance(&store));
            const result = store.creditPayment(fx.io(), pay_a, "u1", 7) catch |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                continue;
            };
            try testing.expectEqual(.credited, result);
            break;
        }
        try testing.expect(fail_index > 0);
        try testing.expectEqual(107, balance(&store));

        try testing.expectError(error.AccountNotFound, store.creditPayment(fx.io(), pay_b, "nobody", 7));
        try testing.expectError(error.BalanceOverflow, store.creditPayment(fx.io(), pay_b, "u1", std.math.maxInt(i64)));
    }
    var store = fx.open();
    defer store.deinit();
    try testing.expectEqual(107, balance(&store));
    try testing.expectEqual(.credited, try store.creditPayment(fx.io(), pay_b, "u1", 1));
}

test "what a failed append left behind is cut off before the next one" {
    var fx: Fixture = undefined;
    try fx.init("leftover");
    defer fx.deinit();
    {
        var store = fx.open();
        defer store.deinit();
        try addUser(&store, fx.io());
        const good = try fx.read("wal.log");
        defer testing.allocator.free(good);
        const torn = try std.mem.concat(testing.allocator, u8, &.{ good, "\x0a\xff\x00" });
        defer testing.allocator.free(torn);
        try fx.write("wal.log", torn);
        store.wal.cut_at = good.len;
        _ = try store.creditPayment(fx.io(), pay_a, "u1", 7);
    }
    var store = fx.open();
    defer store.deinit();
    try testing.expectEqual(107, balance(&store));
}

test "no payment is credited while stored data is damaged" {
    var fx: Fixture = undefined;
    try fx.init("damaged");
    defer fx.deinit();
    {
        var store = fx.open();
        defer store.deinit();
        try addUser(&store, fx.io());
        _ = try store.creditPayment(fx.io(), pay_a, "u1", 7);
        try store.creditAccount(fx.io(), "u1", 1);
    }
    const wal = try fx.read("wal.log");
    defer testing.allocator.free(wal);
    const at = std.mem.indexOf(u8, wal, "amount_ticks").?;
    wal[at] ^= 1;
    try fx.write("wal.log", wal);

    // The state lasts over restarts and snapshots, and what is written then is kept.
    for (0..3) |i| {
        var store = fx.open();
        defer store.deinit();
        try testing.expectEqual(100 + @as(i64, @intCast(i)), balance(&store));
        try testing.expectError(error.PaymentsUnknown, store.creditPayment(fx.io(), pay_a, "u1", 7));
        try store.creditAccount(fx.io(), "u1", 1);
        if (i == 1) try store.snapshot(fx.io());
    }
    const aside = try fx.read("wal.log.damaged");
    defer testing.allocator.free(aside);
    try testing.expectEqualSlices(u8, wal, aside);

    try fx.remove("wal.log.damaged");
    {
        var store = fx.open();
        defer store.deinit();
        try testing.expectEqual(.credited, try store.creditPayment(fx.io(), pay_b, "u1", 7));
        try store.snapshot(fx.io());
    }

    try fx.write("snapshot.json", "{\"accounts\":[");
    for (0..2) |_| {
        var store = fx.open();
        defer store.deinit();
        if (store.getAccountLocked("u1") == null) try addUser(&store, fx.io());
        try testing.expectError(error.PaymentsUnknown, store.creditPayment(fx.io(), pay_b, "u1", 7));
    }
}

test "an entry of an unknown kind is damage, not a crash" {
    var fx: Fixture = undefined;
    try fx.init("kind");
    defer fx.deinit();
    try fx.write("wal.log", "\xee\x00\x00\x00\x00\x00\x00\x00\x00");
    var store = fx.open();
    defer store.deinit();
    try addUser(&store, fx.io());
    try testing.expectError(error.PaymentsUnknown, store.creditPayment(fx.io(), pay_a, "u1", 7));
}

test "files from before payments were recorded are read" {
    // Written with Python: struct.pack("<BII", op, len, zlib.crc32(payload)) + payload.
    const old_wal = "0162000000520360c57b226964223a227531222c22656d61696c223a2275406578616d706c652e636f6d222c2262616c616e63655f7469636b73223a3130302c22726f6c65223a2275736572222c2274696572223a2266726565222c22637265617465645f6174223a357d020500000072f7b82d75313a3235053a000000cb47e3e17b226964223a312c226163636f756e745f6964223a227531222c22616d6f756e745f7469636b73223a332c22637265617465645f6174223a367d0701000000b7efdc8331";
    var fx: Fixture = undefined;
    try fx.init("old");
    defer fx.deinit();
    var data: [old_wal.len / 2]u8 = undefined;
    try fx.write("wal.log", try std.fmt.hexToBytes(&data, old_wal));
    {
        var store = fx.open();
        defer store.deinit();
        try testing.expectEqual(4, store.wal.entry_count);
        try testing.expectEqual(125, balance(&store));
        try testing.expectEqual(.credited, try store.creditPayment(fx.io(), pay_a, "u1", 7));
    }
    try fx.write("wal.log", "");
    try fx.write("snapshot.json",
        \\{"accounts":[{"id":"u1","email":"","balance_ticks":50,"role":"user","tier":"free","created_at":5}],"keys":[]}
    );
    var store = fx.open();
    defer store.deinit();
    try testing.expectEqual(50, balance(&store));
    try testing.expectEqual(.credited, try store.creditPayment(fx.io(), pay_a, "u1", 7));
}

test "an entry that is written in part is taken back" {
    var fx: Fixture = undefined;
    try fx.init("partial");
    defer fx.deinit();
    {
        var store = fx.open();
        defer store.deinit();
        try addUser(&store, fx.io());

        // The file may grow by the header and three bytes; the rest is EFBIG.
        const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
        var old: std.posix.Sigaction = undefined;
        std.posix.sigaction(.XFSZ, &ignore, &old);
        defer std.posix.sigaction(.XFSZ, &old, null);
        const limit = try std.posix.getrlimit(.FSIZE);
        const size = store.wal.sizeBytes(fx.io());
        try std.posix.setrlimit(.FSIZE, .{ .cur = size + 12, .max = limit.max });
        const result = store.creditPayment(fx.io(), pay_a, "u1", 7);
        try std.posix.setrlimit(.FSIZE, limit);

        try testing.expectError(error.FileTooBig, result);
        try testing.expectEqual(size, store.wal.sizeBytes(fx.io()));
        try testing.expectEqual(100, balance(&store));
        try testing.expectEqual(.credited, try store.creditPayment(fx.io(), pay_b, "u1", 20));
    }
    var store = fx.open();
    defer store.deinit();
    try testing.expectEqual(120, balance(&store));
}

test "an entry that is in the WAL twice counts once" {
    var fx: Fixture = undefined;
    try fx.init("twice");
    defer fx.deinit();
    var before: usize = 0;
    {
        var store = fx.open();
        defer store.deinit();
        try addUser(&store, fx.io());
        before = store.wal.sizeBytes(fx.io());
        _ = try store.creditPayment(fx.io(), pay_a, "u1", 7);
    }
    const wal = try fx.read("wal.log");
    defer testing.allocator.free(wal);
    const twice = try std.mem.concat(testing.allocator, u8, &.{ wal, wal[before..] });
    defer testing.allocator.free(twice);
    try fx.write("wal.log", twice);
    var store = fx.open();
    defer store.deinit();
    try testing.expectEqual(107, balance(&store));
}
