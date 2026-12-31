//! /proc as Linux 6 wrote it, with what `ps` said of the same processes.

const std = @import("std");
const proc = @import("zmonitor_ui").proc;
const testing = std.testing;
const expect = testing.expect;

/// A program that was copied to a file of this name, to be taken for another.
const hostile = "3388130 (a) R 1 (b) S 3388129 3388127 3388127 0 -1 4194304 123 0 0 0 0 0 0 0 25 5 1 0 5111871 3129344 490 18446744073709551615 94278247976960 94278247999233 140728670317824 0 0 0 0 6 0 1 0 0 17 11 0 0 0 0 0 94278248012592 94278248013988 94278528278528 140728670326102 140728670326117 140728670326117 140728670326764 0\n";
const init = "1 (systemd) S 0 1 1 0 -1 4194560 12346731 330663323 2589 132126 8742 12212 4026798 1321812 20 0 1 0 19 111357952 14612 18446744073709551615 1 1 0 0 0 0 671173123 4096 1260 0 0 0 17 7 0 0 0 0 1247293 0 0 0 0 0 0 0 0\n";

test "a process: name, state, time, memory, though the name plays at being fields" {
    const h = proc.stat(hostile).?;
    try testing.expectEqualStrings("a) R 1 (b", h.name);
    // ps: 3388130 3388129 SN, VSZ 3056 kB, one thread; RSS 2056 kB from another file, which counts
    // pages that this one is behind with.
    try expect(h.pid == 3388130 and h.parent == 3388129 and h.state == .sleeping and h.threads == 1);
    try expect(h.resident_pages * 4 == 1960 and h.virtual_bytes == 3056 * 1024 and h.started == 5111871 and h.ticks == 0);
    // ps: TIME 00:03:29, at 100 ticks a second.
    const i = proc.stat(init).?;
    try expect(i.ticks / 100 == 3 * 60 + 29 and i.virtual_bytes == 108748 * 1024 and i.parent == 0);
}

test "the system: processors, memory, time since boot" {
    const text = "cpu  19086961 8322771 2875751 50832668 209389 217611 68330 0 1270240 2493802\ncpu0 1009940 688174 188437 3177828 12349 14212 6579 0 59150 203655\ncpu1 1049456 669223 181432 3167841 11623 14378 5874 0 56399 184201\nbtime 1798152374\n";
    const c = proc.cpu(text).?;
    try expect(c.busy == 19086961 + 8322771 + 2875751 + 217611 + 68330 and c.all == c.busy + 50832668 + 209389);
    try expect(proc.cpus(text) == 2);
    // One processor, by the same rule: waiting for a disk is not work.
    const n, const one = proc.core("cpu1 1049456 669223 181432 3167841 11623 14378 5874 0 56399 184201").?;
    try expect(n == 1 and one.?.busy == 1049456 + 669223 + 181432 + 14378 + 5874 and one.?.all == one.?.busy + 3167841 + 11623);
    // Not counted is not idle.
    try expect(proc.cpu("cpu  0 0 0 0 0 0 0 0 0 0\ncpu0 0 0 0 0 0 0 0 0 0 0\n") == null);
    const m = proc.memory("MemTotal:       65592616 kB\nMemFree:         7588104 kB\nMemAvailable:   41627312 kB\nBuffers:          988204 kB\n").?;
    try expect(m.total == 65592616 * 1024 and m.free == 41627312 * 1024);
    try expect(proc.memory("MemTotal: 1000 kB\nMemFree: 400 kB\n").?.free == 400 * 1024);
    try expect(proc.uptime("51124.84 508326.68\n").? == 51124);
    try expect(proc.user("Name:\ta) R 1 (b\nState:\tS (sleeping)\nUid:\t1000\t1001\t1002\t1003\n").? == 1000);
}

test "what is cut or no number is not there, wherever it is cut" {
    for (0..hostile.len) |n| {
        const got = proc.stat(hostile[0..n]) orelse continue;
        // Enough of it: up to the resident pages, which may be cut themselves.
        try expect(got.pid == 3388130 and n >= std.mem.indexOf(u8, hostile, " 490 ").? + 2);
    }
    for ([_][]const u8{ "", "1", "1 (a", "1 a) S", ") (", "x (a) S 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1", "1 (a) S -1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1" }) |t| try expect(proc.stat(t) == null);
    for ([_][]const u8{ "", "cpu", "cpu 1 2 3", "cpu a b c d", "cpu0 1 2 3 4" }) |t| try expect(proc.cpu(t) == null);
    for ([_][]const u8{ "", "MemTotal: 1 kB", "MemTotal: x kB\nMemFree: 1 kB", "MemTotal: 1\nMemFree: 1 kB" }) |t| try expect(proc.memory(t) == null);
    try expect(proc.user("Uid:\n") == null and proc.user("Uidx: 1\n") == null and proc.uptime("") == null);
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    var b: [hostile.len]u8 = undefined;
    for (0..50_000) |_| {
        @memcpy(&b, hostile);
        for (0..r.uintLessThan(usize, 6)) |_| b[r.uintLessThan(usize, b.len)] = r.int(u8);
        _ = proc.stat(b[0..r.uintAtMost(usize, b.len)]);
        _ = proc.cpu(&b);
        _ = proc.memory(&b);
        _ = proc.user(&b);
    }
}
