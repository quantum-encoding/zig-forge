//! Puts the rows of a row group together again, from the levels of its columns, and writes
//! each as a JSON object. Missing values are null. Lists are arrays, and maps are arrays of
//! objects with "key" and "value".

const std = @import("std");
const Writer = std.Io.Writer;
const Schema = @import("Schema.zig");
const File = @import("File.zig");
const Column = @import("Column.zig");
const Pages = @import("Pages.zig");
const value = @import("value.zig");
const Rows = @This();

pub const Error = Column.Error || value.Error || value.Effort.Error || error{
    /// Columns that share a group do not agree about it, or a vector has the wrong length.
    ColumnsDisagree,
    /// The columns need more memory than `memory_max`.
    MemoryMax,
};

/// What all columns together may take, if nothing else is said.
pub const memory_default = 2 << 30;
/// What is read ahead for all columns together, but no less for one than `ahead_least`.
const ahead_all = 256 << 20;
const ahead_least = 64 << 10;

gpa: std.mem.Allocator,
schema: *const Schema,
/// One for each column, in the order of the schema. Null for those not asked for.
cursors: []?Cursor,
/// For each node what it is and what of it was asked for.
nodes: []const Node,
memory: *Memory,
left: u64,
/// How much one row may have: see `value.Effort`. Can be set after `init`.
row_max: usize = value.Effort.default,
effort: value.Effort = .{ .left = 0 },

const Node = struct {
    shape: Schema.Shape,
    /// The first column in it that was asked for.
    first: ?u32,
    /// Itself if it has such a column, or else the next sibling that has, or the end of the
    /// parent. So nothing has to be passed over in every row.
    next: u32,
};

/// Counts what the columns take. Each can be small in a file and large in memory, and any
/// number of them can be the same bytes of the file.
const Memory = struct {
    gpa: std.mem.Allocator,
    used: usize = 0,
    max: usize,
    /// Whether the last failure was for the limit.
    full: bool = false,

    const Alignment = std.mem.Alignment;

    fn allocator(m: *Memory) std.mem.Allocator {
        return .{ .ptr = m, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn room(m: *Memory, old: usize, new: usize) bool {
        m.full = new > old and new - old > m.max -| m.used;
        return !m.full;
    }

    fn alloc(context: *anyopaque, len: usize, alignment: Alignment, from: usize) ?[*]u8 {
        const m: *Memory = @ptrCast(@alignCast(context));
        if (!m.room(0, len)) return null;
        const p = m.gpa.rawAlloc(len, alignment, from) orelse return null;
        m.used += len;
        return p;
    }

    fn resize(context: *anyopaque, b: []u8, alignment: Alignment, len: usize, from: usize) bool {
        const m: *Memory = @ptrCast(@alignCast(context));
        if (!m.room(b.len, len) or !m.gpa.rawResize(b, alignment, len, from)) return false;
        m.used = m.used - b.len + len;
        return true;
    }

    fn remap(context: *anyopaque, b: []u8, alignment: Alignment, len: usize, from: usize) ?[*]u8 {
        const m: *Memory = @ptrCast(@alignCast(context));
        if (!m.room(b.len, len)) return null;
        const p = m.gpa.rawRemap(b, alignment, len, from) orelse return null;
        m.used = m.used - b.len + len;
        return p;
    }

    fn free(context: *anyopaque, b: []u8, alignment: Alignment, from: usize) void {
        const m: *Memory = @ptrCast(@alignCast(context));
        m.gpa.rawFree(b, alignment, from);
        m.used -= b.len;
    }

    fn why(m: *const Memory, e: anytype) (@TypeOf(e) || error{MemoryMax}) {
        return if (e == error.OutOfMemory and m.full) error.MemoryMax else e;
    }
};

const Cursor = struct {
    /// The next column that was asked for.
    next: u32,
    column: Column,
    batch: Column.Batch = .{ .len = 0, .def = null, .rep = null, .values = .{ .boolean = &.{} } },
    entry: usize = 0,
    value: usize = 0,
    ended: bool = false,

    fn fill(c: *Cursor) Error!bool {
        while (c.entry == c.batch.len) {
            if (c.ended) return false;
            c.entry = 0;
            c.value = 0;
            c.batch = try c.column.next() orelse {
                c.ended = true;
                c.batch.len = 0;
                return false;
            };
        }
        return true;
    }

    fn def(c: *Cursor) Error!u8 {
        if (!try c.fill()) return error.ColumnsDisagree;
        return if (c.batch.def) |d| d[c.entry] else 0;
    }

    /// Leave out `n` rows, which are not the last ones.
    fn skip(c: *Cursor, n: u64) Error!void {
        const most = c.column.place.def;
        var left = n;
        while (try c.fill()) {
            const b = &c.batch;
            while (c.entry < b.len) : (c.entry += 1) {
                if (b.rep == null or b.rep.?[c.entry] == 0) {
                    if (left == 0) return;
                    left -= 1;
                }
                if (b.def == null or b.def.?[c.entry] == most) c.value += 1;
            }
        }
        return error.ColumnsDisagree;
    }

    /// Null at the end.
    fn rep(c: *Cursor) Error!?u8 {
        if (!try c.fill()) return null;
        return if (c.batch.rep) |r| r[c.entry] else 0;
    }
};

pub const Options = struct {
    column: Column.Options = .{},
    /// Bytes that all columns together may take, with their pages and dictionaries.
    memory_max: usize = memory_default,
};

pub const InitError = File.ColumnError || error{MemoryMax};

/// `wanted` says for each column whether to read it; without it, all are read.
pub fn init(gpa: std.mem.Allocator, file: *const File, group: usize, wanted: ?[]const bool, options: Column.Options) InitError!Rows {
    return initWith(gpa, file, group, wanted, .{ .column = options });
}

pub fn initWith(gpa: std.mem.Allocator, file: *const File, group: usize, wanted: ?[]const bool, options: Options) InitError!Rows {
    const s = &file.schema;
    const nodes = try gpa.alloc(Node, s.nodes.len);
    errdefer gpa.free(nodes);
    var many: usize = 0;
    // From the last column to the first, and from the last node to the root: what is in a node
    // and what follows it are known then.
    var after: u32 = @intCast(s.leaves.len);
    var i = nodes.len;
    while (i > 0) {
        i -= 1;
        const x = &s.nodes[i];
        if (x.type != null and (wanted == null or wanted.?[x.first_leaf])) {
            after = x.first_leaf;
            many += 1;
        }
        const first = if (after < x.end_leaf) after else null;
        const next_one = first != null or i == 0 or x.end == s.nodes[x.parent].end;
        nodes[i] = .{
            .shape = s.shape(@intCast(i)),
            .first = first,
            .next = if (first != null) @intCast(i) else if (next_one) x.end else nodes[x.end].next,
        };
    }
    const memory = try gpa.create(Memory);
    errdefer gpa.destroy(memory);
    memory.* = .{ .gpa = gpa, .max = options.memory_max };
    const cursors = try gpa.alloc(?Cursor, s.leaves.len);
    errdefer gpa.free(cursors);
    @memset(cursors, null);
    errdefer for (cursors) |*c| if (c.*) |*x| x.column.deinit();
    const counted = limited(file, memory);
    const column = shared(options.column, many);
    var last: ?*Cursor = null;
    for (cursors, 0..) |*c, l| if (wanted == null or wanted.?[l]) {
        // Not in place: what fails half way must not look like a column to `errdefer`.
        const x = counted.column(group, l, column) catch |e| return memory.why(e);
        c.* = .{ .next = @intCast(cursors.len), .column = x };
        if (last) |before| before.next = @intCast(l);
        last = &c.*.?;
    };
    // Without a column there is nothing that says how many rows there really are.
    const rows: u64 = @intCast(file.meta.row_groups[group].num_rows);
    return .{ .gpa = gpa, .schema = s, .cursors = cursors, .nodes = nodes, .memory = memory, .left = if (many == 0) 0 else rows };
}

/// The file, but what is made from it takes its memory from `memory`.
fn limited(file: *const File, memory: *Memory) File {
    var f = file.*;
    f.gpa = memory.allocator();
    return f;
}

fn shared(options: Column.Options, columns: usize) Column.Options {
    var o = options;
    o.read_ahead = @min(o.read_ahead, @max(ahead_least, ahead_all / @max(1, columns)));
    return o;
}

/// The same, but begin with row `from` of the group. Columns with a page index are read from
/// the page with that row on, the others from their beginning. That an index tells the truth
/// about its rows cannot be seen: whoever needs to be sure uses `init`.
pub fn initFrom(gpa: std.mem.Allocator, file: *const File, group: usize, wanted: ?[]const bool, from: u64, options: Column.Options) (InitError || Error)!Rows {
    return initFromWith(gpa, file, group, wanted, from, .{ .column = options });
}

pub fn initFromWith(gpa: std.mem.Allocator, file: *const File, group: usize, wanted: ?[]const bool, from: u64, options: Options) (InitError || Error)!Rows {
    var r: Rows = try .initWith(gpa, file, group, wanted, options);
    errdefer r.deinit();
    if (from >= r.left) {
        for (r.cursors) |*c| if (c.*) |*x| {
            x.column.deinit();
            c.* = null;
        };
        r.left = 0;
        return r;
    }
    r.left -= from;
    r.go(file, group, from) catch |e| return r.memory.why(e);
    return r;
}

fn go(r: *Rows, file: *const File, group: usize, from: u64) (File.ColumnError || Error)!void {
    const counted = limited(file, r.memory);
    for (r.cursors, 0..) |*c, l| if (c.*) |*x| {
        // An index that is no good is one that is not there.
        const found: ?Pages = counted.pages(group, l) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else null;
        var before: u64 = 0;
        if (found) |index| {
            var p = index;
            defer p.deinit();
            const i = p.find(from).?;
            if (i > 0) {
                const column = try counted.columnPages(group, l, &p, i, p.pages.len, x.column.options);
                x.column.deinit();
                x.column = column;
                before = p.pages[i].first_row;
            }
        }
        try x.skip(from - before);
    };
}

pub fn deinit(r: *Rows) void {
    for (r.cursors) |*c| if (c.*) |*x| x.column.deinit();
    r.gpa.free(r.cursors);
    r.gpa.free(r.nodes);
    r.gpa.destroy(r.memory);
    r.* = undefined;
}

/// Write the next row. False at the end, when all columns were read to theirs.
pub fn next(r: *Rows, w: *Writer) Error!bool {
    return r.row(w) catch |e| return r.memory.why(e);
}

fn row(r: *Rows, w: *Writer) Error!bool {
    if (r.left == 0) {
        for (r.cursors) |*c| if (c.*) |*x| if (try x.fill()) return error.ColumnsDisagree;
        return false;
    }
    r.left -= 1;
    r.effort = .{ .left = r.row_max };
    try r.members(w, 0, 0);
    return true;
}

// `rep` is the repetition level that the next entry has to have. A column whose lists are
// longer or shorter than those of its neighbours is found by that.

fn members(r: *Rows, w: *Writer, group: u32, rep: u8) Error!void {
    var comma = false;
    try w.writeByte('{');
    const end = r.schema.nodes[group].end;
    var at = group + 1;
    while (at < end) {
        const n = r.nodes[at].next;
        if (n == end) break;
        at = r.schema.nodes[n].end;
        if (comma) try w.writeByte(',');
        comma = true;
        try r.effort.spend(r.schema.nodes[n].name.len);
        try value.writeString(w, r.schema.nodes[n].name);
        try w.writeByte(':');
        try r.field(w, n, rep);
    }
    try w.writeByte('}');
}

fn field(r: *Rows, w: *Writer, node: u32, rep: u8) Error!void {
    const n = &r.schema.nodes[node];
    if (n.repetition == .repeated) {
        _ = try r.list(w, node, node, rep);
    } else if (n.repetition == .optional and try r.cursor(node).def() < n.def) {
        try r.absent(node, rep);
        try w.writeAll("null");
    } else try r.content(w, node, rep);
}

fn cursor(r: *Rows, node: u32) *Cursor {
    return &r.cursors[r.nodes[node].first.?].?;
}

fn absent(r: *Rows, node: u32, rep: u8) Error!void {
    const n = &r.schema.nodes[node];
    const def = try r.cursor(node).def();
    // What the node is in is there: by the other columns, or because a list goes on.
    if (def != n.def - 1) return error.ColumnsDisagree;
    var l = r.nodes[node].first.?;
    while (l < n.end_leaf) {
        const x = &r.cursors[l].?;
        try r.effort.spend(0);
        if (try x.rep() != rep or try x.def() != def) return error.ColumnsDisagree;
        x.entry += 1;
        l = x.next;
    }
}

fn content(r: *Rows, w: *Writer, node: u32, rep: u8) Error!void {
    const n = &r.schema.nodes[node];
    switch (r.nodes[node].shape) {
        .leaf => {
            const c = r.cursor(node);
            if (try c.rep() != rep or try c.def() != n.def) return error.ColumnsDisagree;
            try r.effort.spend(switch (c.batch.values) {
                .byte_array, .fixed_len_byte_array => |v| v[c.value].len,
                else => 0,
            });
            try value.write(w, n, c.batch.values, c.value);
            c.entry += 1;
            c.value += 1;
        },
        .@"struct" => try r.members(w, node, rep),
        .list => |l| {
            const len = try r.list(w, l.repeated, l.element, rep);
            if (n.logical == .finite_vector and len != n.logical.finite_vector) return error.ColumnsDisagree;
        },
        .map => |m| {
            const repeated = &r.schema.nodes[m.repeated];
            try w.writeByte('[');
            if (try r.cursor(node).def() < repeated.def) {
                try r.absent(m.repeated, rep);
            } else {
                var level = rep;
                while (true) {
                    try r.effort.spend(0);
                    try r.pair(w, m.key, m.value, level);
                    level = repeated.rep;
                    if (try r.cursor(node).rep() != level) break;
                    try w.writeByte(',');
                }
            }
            try w.writeByte(']');
        },
    }
}

/// An entry of a map, whose fields may have any names.
fn pair(r: *Rows, w: *Writer, key: u32, val: ?u32, rep: u8) Error!void {
    try w.writeByte('{');
    if (r.nodes[key].first != null) {
        try w.writeAll("\"key\":");
        try r.field(w, key, rep);
    }
    if (val) |v| if (r.nodes[v].first != null) {
        if (r.nodes[key].first != null) try w.writeByte(',');
        try w.writeAll("\"value\":");
        try r.field(w, v, rep);
    };
    try w.writeByte('}');
}

/// Returns how many elements there were.
fn list(r: *Rows, w: *Writer, repeated: u32, element: u32, rep: u8) Error!u64 {
    const n = &r.schema.nodes[repeated];
    var len: u64 = 0;
    try w.writeByte('[');
    if (try r.cursor(repeated).def() < n.def) {
        try r.absent(repeated, rep);
    } else {
        var level = rep;
        while (true) {
            try r.effort.spend(0);
            // An element that is the repeated node itself is there.
            if (element == repeated) try r.content(w, element, level) else try r.field(w, element, level);
            len += 1;
            level = n.rep;
            if (try r.cursor(repeated).rep() != level) break;
            try w.writeByte(',');
        }
    }
    try w.writeByte(']');
    return len;
}

test "many columns read ahead less" {
    const o: Column.Options = .{ .read_ahead = 1 << 20 };
    try std.testing.expectEqual(1 << 20, shared(o, 0).read_ahead);
    try std.testing.expectEqual(1 << 20, shared(o, 256).read_ahead);
    try std.testing.expectEqual(1 << 18, shared(o, 1024).read_ahead);
    try std.testing.expectEqual(ahead_least, shared(o, 1 << 30).read_ahead);
    try std.testing.expectEqual(10, shared(.{ .read_ahead = 10 }, 1 << 30).read_ahead);
}
