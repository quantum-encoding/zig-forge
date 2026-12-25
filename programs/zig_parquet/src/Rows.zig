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
};

gpa: std.mem.Allocator,
schema: *const Schema,
/// One for each column, in the order of the schema. Null for those not asked for.
cursors: []?Cursor,
/// For each node the first column in it that was asked for.
first: []const ?u32,
left: u64,
/// How much one row may have: see `value.Effort`. Can be set after `init`.
row_max: usize = value.Effort.default,
effort: value.Effort = .{ .left = 0 },

const Cursor = struct {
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

/// `wanted` says for each column whether to read it; without it, all are read.
pub fn init(gpa: std.mem.Allocator, file: *const File, group: usize, wanted: ?[]const bool, options: Column.Options) File.ColumnError!Rows {
    const s = &file.schema;
    const first = try gpa.alloc(?u32, s.nodes.len);
    errdefer gpa.free(first);
    for (first, s.nodes) |*f, n| f.* = for (n.first_leaf..n.end_leaf) |l| {
        if (wanted == null or wanted.?[l]) break @intCast(l);
    } else null;
    const cursors = try gpa.alloc(?Cursor, s.leaves.len);
    errdefer gpa.free(cursors);
    @memset(cursors, null);
    errdefer for (cursors) |*c| if (c.*) |*x| x.column.deinit();
    for (cursors, 0..) |*c, l| if (wanted == null or wanted.?[l]) {
        // Not in place: what fails half way must not look like a column to `errdefer`.
        const column = try file.column(group, l, options);
        c.* = .{ .column = column };
    };
    // Without a column there is nothing that says how many rows there really are.
    const rows: u64 = @intCast(file.meta.row_groups[group].num_rows);
    return .{ .gpa = gpa, .schema = s, .cursors = cursors, .first = first, .left = if (first[0] == null) 0 else rows };
}

/// The same, but begin with row `from` of the group. Columns with a page index are read from
/// the page with that row on, the others from their beginning. That an index tells the truth
/// about its rows cannot be seen: whoever needs to be sure uses `init`.
pub fn initFrom(gpa: std.mem.Allocator, file: *const File, group: usize, wanted: ?[]const bool, from: u64, options: Column.Options) (File.ColumnError || Error)!Rows {
    var r: Rows = try .init(gpa, file, group, wanted, options);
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
    for (r.cursors, 0..) |*c, l| if (c.*) |*x| {
        // An index that is no good is one that is not there.
        const found: ?Pages = file.pages(group, l) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else null;
        var before: u64 = 0;
        if (found) |index| {
            var p = index;
            defer p.deinit();
            const i = p.find(from).?;
            if (i > 0) {
                const column = try file.columnPages(group, l, &p, i, p.pages.len, options);
                x.column.deinit();
                x.column = column;
                before = p.pages[i].first_row;
            }
        }
        try x.skip(from - before);
    };
    return r;
}

pub fn deinit(r: *Rows) void {
    for (r.cursors) |*c| if (c.*) |*x| x.column.deinit();
    r.gpa.free(r.cursors);
    r.gpa.free(r.first);
    r.* = undefined;
}

/// Write the next row. False at the end, when all columns were read to theirs.
pub fn next(r: *Rows, w: *Writer) Error!bool {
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
    var it = r.schema.children(group);
    while (it.next()) |n| {
        if (r.first[n] == null) continue;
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
    return &r.cursors[r.first[node].?].?;
}

fn absent(r: *Rows, node: u32, rep: u8) Error!void {
    const n = &r.schema.nodes[node];
    const def = try r.cursor(node).def();
    for (r.cursors[n.first_leaf..n.end_leaf]) |*c| if (c.*) |*x| {
        if (try x.rep() != rep or try x.def() != def) return error.ColumnsDisagree;
        x.entry += 1;
    };
}

fn content(r: *Rows, w: *Writer, node: u32, rep: u8) Error!void {
    const n = &r.schema.nodes[node];
    switch (r.schema.shape(node)) {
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
    if (r.first[key] != null) {
        try w.writeAll("\"key\":");
        try r.field(w, key, rep);
    }
    if (val) |v| if (r.first[v] != null) {
        if (r.first[key] != null) try w.writeByte(',');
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
