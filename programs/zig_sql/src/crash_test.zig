//! Crash safety: SQL transactions on a simulated disk that loses power in the middle of any
//! write, tearing and reordering what was not yet synced. After every crash the reopened
//! database must hold exactly the transactions that were committed, or those and the one in
//! flight, and pass integrity_check.

const std = @import("std");
const sql = @import("root.zig");
const zdb = @import("zig_db");
const options = @import("test_options");
const Allocator = std.mem.Allocator;

const setup = [_][]const u8{
    "CREATE TABLE p(id INTEGER PRIMARY KEY, name TEXT UNIQUE, body TEXT)",
    "CREATE TABLE c(id INTEGER PRIMARY KEY AUTOINCREMENT, pid INT NOT NULL REFERENCES p ON DELETE CASCADE, v)",
    "CREATE INDEX cv ON c(v, pid)",
};

const dump_sql = [_][]const u8{
    "SELECT name, sql FROM sqlite_schema",
    "SELECT * FROM p ORDER BY id",
    "SELECT * FROM c ORDER BY id",
    "SELECT v, pid FROM c ORDER BY v, pid, id",
};

/// Transaction `n` of the workload: one or more statements that commit together.
fn transaction(a: Allocator, rnd: std.Random, n: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const several = rnd.uintLessThan(u8, 3) == 0;
    if (several) try out.appendSlice(a, "BEGIN;");
    for (0..if (several) rnd.uintLessThan(usize, 6) + 1 else 1) |i| {
        const id = rnd.uintLessThan(u32, 40);
        const text = switch (rnd.uintLessThan(u8, 12)) {
            0...3 => try std.fmt.allocPrint(a, "INSERT OR REPLACE INTO p VALUES({d}, 'n{d}', replace(hex(zeroblob({d})), '0', 'x{d}'));", .{ id, rnd.uintLessThan(u32, 60), rnd.uintLessThan(u32, if (rnd.boolean()) 20 else 6000), n }),
            4...6 => try std.fmt.allocPrint(a, "INSERT INTO c(pid, v) SELECT id, id * {d} FROM p WHERE id % 5 = {d};", .{ n, id % 5 }),
            7 => try std.fmt.allocPrint(a, "DELETE FROM p WHERE id = {d};", .{id}),
            8 => try std.fmt.allocPrint(a, "UPDATE c SET v = v + 1 WHERE pid < {d};", .{id}),
            9 => try std.fmt.allocPrint(a, "UPDATE OR IGNORE p SET name = 'm' || id, id = id + 1 WHERE id = {d} AND NOT EXISTS (SELECT 1 FROM c WHERE pid = p.id);", .{id}),
            10 => try std.fmt.allocPrint(a, "DELETE FROM c WHERE id % 7 = {d};", .{id % 7}),
            // One statement each: outside BEGIN two would be two transactions.
            else => if (rnd.boolean()) try std.fmt.allocPrint(a, "CREATE TABLE IF NOT EXISTS x{d}(a UNIQUE, b);", .{id % 4}) else try std.fmt.allocPrint(a, "DROP TABLE IF EXISTS x{d};", .{(id + i) % 4}),
        };
        try out.appendSlice(a, text);
    }
    if (several) try out.appendSlice(a, "COMMIT;");
    return out.items;
}

fn dump(a: Allocator, c: *sql.Connection) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (dump_sql) |q| {
        const st = (try c.prepare(q, null)).?;
        defer st.deinit();
        while (try st.step()) {
            for (st.values()) |v| {
                try sql.appendQuoted(&out, a, v);
                try out.append(a, '|');
            }
            try out.append(a, '\n');
        }
    }
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(out.items, &sum, .{});
    return a.dupe(u8, &sum);
}

pub const Result = struct { crashes: usize = 0, in_flight: usize = 0 };

/// One workload from `seed`, crashed at `crashes` different moments.
pub fn run(gpa: Allocator, seed: u64, transactions: usize, crashes: usize) !Result {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    const work = try a.alloc([]const u8, transactions);
    for (work, 0..) |*w, n| w.* = try transaction(a, rnd, n);

    // Without crashes: what the database holds after each transaction, and its length in
    // device operations.
    const states = try a.alloc([]const u8, transactions + 1);
    var total_ops: u64 = 0;
    {
        var dev = zdb.SimBlockDevice.init(gpa, seed);
        defer dev.deinit();
        const db = try zdb.Db.open(gpa, dev.storage(), .{});
        defer db.close();
        const c = try sql.Connection.init(gpa, db, .{});
        defer c.close();
        for (setup) |s| try c.exec(s);
        const from = dev.ops;
        states[0] = try dump(a, c);
        for (work, states[1..]) |w, *s| {
            try c.exec(w);
            s.* = try dump(a, c);
        }
        total_ops = dev.ops - from;
    }

    var out: Result = .{};
    for (0..crashes) |k| {
        var dev = zdb.SimBlockDevice.init(gpa, seed *% 1000 +% k);
        defer dev.deinit();
        var committed: usize = 0;
        {
            const db = try zdb.Db.open(gpa, dev.storage(), .{});
            defer db.close();
            const c = try sql.Connection.init(gpa, db, .{});
            defer c.close();
            for (setup) |s| try c.exec(s);
            dev.armPowerLoss(rnd.uintLessThan(u64, total_ops) + 1);
            for (work) |w| {
                c.exec(w) catch break;
                committed += 1;
            }
        }
        if (!dev.dead) continue;
        out.crashes += 1;
        const image = try dev.crashImage(rnd.enumValue(@TypeOf(@as(@typeInfo(@TypeOf(zdb.SimBlockDevice.crashImage)).@"fn".param_types[1].?, .random))));
        defer gpa.free(image);
        var after = try zdb.SimBlockDevice.initFromImage(gpa, k, image);
        defer after.deinit();
        const db = try zdb.Db.open(gpa, after.storage(), .{});
        defer db.close();
        const c = try sql.Connection.init(gpa, db, .{});
        defer c.close();
        const now = try dump(a, c);
        const old = std.mem.eql(u8, now, states[committed]);
        const new = committed < transactions and std.mem.eql(u8, now, states[committed + 1]);
        if (!old and !new) {
            std.debug.print("seed {d} crash {d}: after {d} commits the database holds neither state\n", .{ seed, k, committed });
            return error.LostOrTorn;
        }
        if (!old) out.in_flight += 1;
        const st = (try c.prepare("PRAGMA integrity_check", null)).?;
        defer st.deinit();
        _ = try st.step();
        try std.testing.expectEqualStrings("ok", st.values()[0].text);
        // It goes on working.
        try c.exec("INSERT INTO p(name) VALUES('after the crash')");
    }
    return out;
}

test "crash: every reopened database is a committed state" {
    var total: Result = .{};
    for (options.seed..options.seed + if (options.soak) 400 else 4) |seed| {
        const r = try run(std.testing.allocator, seed, 25, 20);
        total.crashes += r.crashes;
        total.in_flight += r.in_flight;
    }
    // The harness must really have cut writes, on both sides of the commit point.
    try std.testing.expect(total.crashes > 60 and total.in_flight > 0);
    if (options.soak) std.debug.print("crash soak: {d} crashes, {d} recovered the transaction in flight\n", .{ total.crashes, total.in_flight });
}
