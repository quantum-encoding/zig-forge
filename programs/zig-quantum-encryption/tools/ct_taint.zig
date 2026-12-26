//! Each operation with its secrets marked as undefined for valgrind, which then reports every
//! branch and every address that depends on them. For tools/ct_taint.py.

const std = @import("std");
const pq = @import("pq");
const memcheck = std.valgrind.memcheck;

fn secret(b: []const u8) void {
    memcheck.makeMemUndefined(b);
}

/// What comes out is the caller's, who may look at it.
fn done(x: anytype) void {
    memcheck.makeMemDefined(std.mem.asBytes(x));
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.Usage;
    var d: [32]u8 = @splat(1);
    var z: [32]u8 = @splat(2);
    var m: [32]u8 = @splat(3);
    var x: [32]u8 = @splat(4);
    var kem = try pq.kem.keyGenInternal768(&d, &z);
    var ct = (try pq.kem.encapsInternal768(&kem.ek, &m)).c;
    var dsa = try pq.dsa.keyGen(&d);
    var hybrid = try pq.hybrid.keyGenDeterministic(&d, &z, &x);
    const hybrid_ct = (try pq.hybrid.encapsDeterministic(&hybrid.ek, .v2, &m, &x)).ct;

    const Operation = enum { kem_keygen, kem_encaps, kem_decaps, kem_decaps_damaged, hybrid_encaps, hybrid_decaps, dsa_keygen, dsa_sign };
    const operation = std.meta.stringToEnum(Operation, args[1]) orelse return error.Usage;
    for ([_][]const u8{ &d, &z, &m, &x }) |b| secret(b);
    // The keys but for the public key within, and its hash.
    for ([_][]u8{ &kem.dk.data, &hybrid.dk }) |dk| {
        secret(dk[0..1152]);
        secret(dk[2368..]);
    }
    secret(dsa.sk.data[32..64]);
    secret(dsa.sk.data[128..]);
    switch (operation) {
        .kem_keygen => done(&try pq.kem.keyGenInternal768(&d, &z)),
        .kem_encaps => done(&try pq.kem.encapsInternal768(&kem.ek, &m)),
        .kem_decaps => done(&pq.kem.decaps768(&kem.dk, &ct)),
        .kem_decaps_damaged => {
            ct.data[5] ^= 1;
            done(&pq.kem.decaps768(&kem.dk, &ct));
        },
        .hybrid_encaps => done(&try pq.hybrid.encapsDeterministic(&hybrid.ek, .v2, &m, &x)),
        .hybrid_decaps => done(&pq.hybrid.decapsV2(&hybrid.dk, &hybrid_ct)),
        .dsa_keygen => done(&try pq.dsa.keyGen(&d)),
        .dsa_sign => done(&try pq.dsa.signWithContext(&dsa.sk, "message", "", false)),
    }
    std.debug.print("finished\n", .{});
}
