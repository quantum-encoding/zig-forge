//! Every file and directory below a directory, each directory before what is in it.

const std = @import("std");

pub fn Walker(comptime Fs: type) type {
    return struct {
        const W = @This();
        const Iterator = @TypeOf(@as(*Fs.Volume, undefined).iterate(undefined));
        const Node = Fs.Node;

        v: *Fs.Volume,
        stack: std.ArrayList(struct { it: Iterator, len: usize }) = .empty,
        /// Of the file at hand; good until the next call.
        path: std.ArrayList(u8) = .empty,
        /// A directory that contains itself, or that two others share, would have no end.
        seen: std.AutoHashMapUnmanaged(u64, void) = .empty,
        /// Directories that share bytes could be read again and again.
        room: u64 = std.math.maxInt(u64),

        pub fn init(v: *Fs.Volume, dir: Fs.Dir) Fs.Error!W {
            var w: W = .{ .v = v };
            errdefer w.deinit();
            if (@hasDecl(Fs.Volume, "dirBytes")) w.room = (try v.dirBytes()) -| dir.len;
            try w.seen.put(v.gpa, v.root().id(), {});
            try w.seen.put(v.gpa, dir.id(), {});
            try w.stack.append(v.gpa, .{ .it = v.iterate(dir), .len = 0 });
            return w;
        }

        pub fn deinit(w: *W) void {
            w.stack.deinit(w.v.gpa);
            w.path.deinit(w.v.gpa);
            w.seen.deinit(w.v.gpa);
        }

        pub fn next(w: *W) Fs.Error!?Node {
            const gpa = w.v.gpa;
            while (w.stack.items.len != 0) {
                const top = &w.stack.items[w.stack.items.len - 1];
                w.path.shrinkRetainingCapacity(top.len);
                const n = try top.it.next() orelse {
                    _ = w.stack.pop();
                    continue;
                };
                if (top.len != 0) try w.path.append(gpa, '/');
                try w.path.appendSlice(gpa, n.name());
                if (n.isDir()) {
                    if (w.stack.items.len == Fs.max_depth) return error.Corrupt;
                    const d = try n.asDir();
                    const nothing = Fs.empty_dirs and d.id() == 0;
                    if (!nothing and (try w.seen.getOrPut(gpa, d.id())).found_existing) return error.Corrupt;
                    if (@hasDecl(Fs.Volume, "dirBytes")) {
                        if (d.len > w.room) return error.Corrupt;
                        w.room -= d.len;
                    }
                    try w.stack.append(gpa, .{ .it = w.v.iterate(d), .len = w.path.items.len });
                }
                return n;
            }
            return null;
        }
    };
}
