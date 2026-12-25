//! Where the solver reports each step of its reasoning, and the file formats for it.
//!
//! Every clause has a number, and no number is used twice. Each lemma comes with hints: the
//! numbers of the clauses that, taken in order, each leave one literal once the lemma is
//! assumed false, the last one leaving none (reverse unit propagation).

const std = @import("std");
const Lit = @import("types.zig").Lit;
const Writer = std.Io.Writer;

pub const Error = error{ProofFailed};

pub const Sink = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        original: *const fn (*anyopaque, id: u64, lits: []const Lit) Error!void,
        lemma: *const fn (*anyopaque, id: u64, lits: []const Lit, hints: []const u64) Error!void,
        delete: *const fn (*anyopaque, id: u64, lits: []const Lit) Error!void,
    };

    pub fn original(s: Sink, id: u64, lits: []const Lit) Error!void {
        return s.vtable.original(s.context, id, lits);
    }
    pub fn lemma(s: Sink, id: u64, lits: []const Lit, hints: []const u64) Error!void {
        return s.vtable.lemma(s.context, id, lits, hints);
    }
    pub fn delete(s: Sink, id: u64, lits: []const Lit) Error!void {
        return s.vtable.delete(s.context, id, lits);
    }

    /// `T` has methods original, lemma and delete.
    pub fn of(comptime T: type, context: *T) Sink {
        const V = struct {
            fn original(p: *anyopaque, id: u64, lits: []const Lit) Error!void {
                return @as(*T, @ptrCast(@alignCast(p))).original(id, lits);
            }
            fn lemma(p: *anyopaque, id: u64, lits: []const Lit, hints: []const u64) Error!void {
                return @as(*T, @ptrCast(@alignCast(p))).lemma(id, lits, hints);
            }
            fn delete(p: *anyopaque, id: u64, lits: []const Lit) Error!void {
                return @as(*T, @ptrCast(@alignCast(p))).delete(id, lits);
            }
        };
        return .{ .context = context, .vtable = &.{ .original = V.original, .lemma = V.lemma, .delete = V.delete } };
    }
};

/// Everything to two sinks.
pub const Tee = struct {
    a: Sink,
    b: Sink,

    pub fn sink(t: *Tee) Sink {
        return .of(Tee, t);
    }
    pub fn original(t: *Tee, id: u64, lits: []const Lit) Error!void {
        try t.a.original(id, lits);
        try t.b.original(id, lits);
    }
    pub fn lemma(t: *Tee, id: u64, lits: []const Lit, hints: []const u64) Error!void {
        try t.a.lemma(id, lits, hints);
        try t.b.lemma(id, lits, hints);
    }
    pub fn delete(t: *Tee, id: u64, lits: []const Lit) Error!void {
        try t.a.delete(id, lits);
        try t.b.delete(id, lits);
    }
};

pub const Format = enum {
    /// Text without hints, for drat-trim.
    drat,
    /// The same in the binary form.
    drat_binary,
    /// Text with hints, for lrat-check and cake_lpr.
    lrat,
};

/// Writes a proof about clauses that were all added before the first lemma: the file has no
/// place for clauses that came later.
pub const File = struct {
    w: *Writer,
    format: Format,
    originals: u64 = 0,
    last: u64 = 0,
    /// Set when `original` was called after a lemma. The file proves nothing about it.
    late: bool = false,

    pub fn sink(f: *File) Sink {
        return .of(File, f);
    }

    pub fn original(f: *File, id: u64, _: []const Lit) Error!void {
        if (f.last != f.originals) {
            f.late = true;
            return error.ProofFailed;
        }
        f.originals = id;
        f.last = id;
    }

    pub fn lemma(f: *File, id: u64, lits: []const Lit, hints: []const u64) Error!void {
        f.last = id;
        f.step(id, lits, hints) catch return error.ProofFailed;
    }

    pub fn delete(f: *File, id: u64, lits: []const Lit) Error!void {
        f.drop(id, lits) catch return error.ProofFailed;
    }

    fn step(f: *File, id: u64, lits: []const Lit, hints: []const u64) Writer.Error!void {
        switch (f.format) {
            .drat_binary => try f.binary('a', lits),
            .drat => try f.text(lits),
            .lrat => {
                try f.w.printInt(id, 10, .lower, .{});
                try f.w.writeByte(' ');
                for (lits) |l| {
                    try f.w.printInt(l.toDimacs(), 10, .lower, .{});
                    try f.w.writeByte(' ');
                }
                try f.w.writeAll("0 ");
                for (hints) |h| {
                    try f.w.printInt(h, 10, .lower, .{});
                    try f.w.writeByte(' ');
                }
                try f.w.writeAll("0\n");
            },
        }
    }

    fn drop(f: *File, id: u64, lits: []const Lit) Writer.Error!void {
        switch (f.format) {
            .drat_binary => try f.binary('d', lits),
            .drat => {
                try f.w.writeAll("d ");
                try f.text(lits);
            },
            .lrat => try f.w.print("{d} d {d} 0\n", .{ f.last, id }),
        }
    }

    fn text(f: *File, lits: []const Lit) Writer.Error!void {
        for (lits) |l| {
            try f.w.printInt(l.toDimacs(), 10, .lower, .{});
            try f.w.writeByte(' ');
        }
        try f.w.writeAll("0\n");
    }

    fn binary(f: *File, kind: u8, lits: []const Lit) Writer.Error!void {
        try f.w.writeByte(kind);
        for (lits) |l| {
            // 2 * the DIMACS variable, plus the sign, in groups of seven bits.
            var n = l.index() + 2;
            while (n >= 0x80) : (n >>= 7) try f.w.writeByte(@intCast(n & 0x7f | 0x80));
            try f.w.writeByte(@intCast(n));
        }
        try f.w.writeByte(0);
    }
};

test "binary DRAT: the example of the format's description" {
    // https://github.com/marijnheule/drat-trim, README.md, "Binary DRAT Format".
    var buffer: [64]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    var f: File = .{ .w = &w, .format = .drat_binary };
    const lits = struct {
        fn of(comptime ns: []const i32) [ns.len]Lit {
            var r: [ns.len]Lit = undefined;
            for (&r, ns) |*l, n| l.* = Lit.fromDimacs(n).?;
            return r;
        }
    };
    try f.delete(1, &lits.of(&.{ -63, -8193 }));
    try f.lemma(3, &lits.of(&.{ 129, -8191 }), &.{});
    try std.testing.expectEqualSlices(u8, &.{ 0x64, 0x7f, 0x83, 0x80, 0x01, 0x00, 0x61, 0x82, 0x02, 0xff, 0x7f, 0x00 }, w.buffered());
}
