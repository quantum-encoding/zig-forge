//! pick OUT SECONDS SEED FILE...: finds small damaged files for each check that refuses
//! something. The file's name is the address where the error came from, a number and the
//! error; tools/pick.py turns addresses into lines. Needs a build with error traces.

const std = @import("std");
const exercise = @import("exercise");

const keep = 3;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const seconds = try std.fmt.parseInt(i64, args[2], 10);
    var prng: std.Random.DefaultPrng = .init(try std.fmt.parseInt(u64, args[3], 10));
    const r = prng.random();
    const files = try arena.alloc([]const u8, args.len - 4);
    for (files, args[4..]) |*f, a| f.* = try std.Io.Dir.cwd().readFileAlloc(init.io, a, arena, .limited(1 << 20));
    const dir = try std.Io.Dir.cwd().createDirPathOpen(init.io, args[1], .{});
    const Found = struct { files: [keep][]const u8 = @splat(&.{}), errors: [keep]anyerror = undefined, count: u64 = 0 };
    var found: std.AutoHashMapUnmanaged(usize, Found) = .empty;
    const start = std.Io.Clock.awake.now(init.io);
    while (start.durationTo(std.Io.Clock.awake.now(init.io)).toSeconds() < seconds) {
        const b = exercise.damage(r, try init.gpa.dupe(u8, files[r.uintLessThan(usize, files.len)]));
        defer init.gpa.free(b);
        const e, const address = refused(init.gpa, b) orelse continue;
        const f = (try found.getOrPutValue(arena, address, .{})).value_ptr;
        f.count += 1;
        for (&f.files, &f.errors) |*o, *x| if (o.len == 0 or b.len < o.len) {
            o.* = try arena.dupe(u8, b);
            x.* = e;
            break;
        };
    }
    var it = found.iterator();
    while (it.next()) |f| for (f.value_ptr.files, f.value_ptr.errors, 0..) |b, e, i| if (b.len > 0) {
        try dir.writeFile(init.io, .{ .sub_path = try std.fmt.allocPrint(arena, "{x}.{d}.{t}", .{ f.key_ptr.*, i, e }), .data = b });
    };
}

noinline fn refused(gpa: std.mem.Allocator, b: []const u8) ?struct { anyerror, usize } {
    _ = exercise.rows(gpa, b, .{ .most = 2000, .column = .{ .page_max = 1 << 22 } }) catch |e| {
        const t = @errorReturnTrace() orelse return null;
        return .{ e, t.instruction_addresses[0] };
    };
    return null;
}
