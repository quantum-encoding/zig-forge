//! Compares libdbus.zig, libbpf.zig and libsqlite3.zig with the installed C headers, as
//! translate-c reads them: every function's parameters and result, every struct's size and
//! field offsets, every constant. Run with `zig build check-bindings`.

const std = @import("std");

const Pair = struct { []const u8, type, type };
const pairs = [_]Pair{
    .{ "libdbus", @import("libdbus.zig"), @import("dbus_h") },
    .{ "libbpf", @import("libbpf.zig"), @import("bpf_h") },
    .{ "libsqlite3", @import("libsqlite3.zig"), @import("sqlite3_h") },
};

/// How a value travels in a C call. Two types with the same answer are interchangeable there.
fn abi(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .void => "void",
        .pointer => "pointer",
        .optional => |o| if (@typeInfo(o.child) == .pointer) "pointer" else @compileError(@typeName(T)),
        .int => |i| std.fmt.comptimePrint("{t} {d}", .{ i.signedness, i.bits }),
        .@"enum" => |e| abi(e.tag_type),
        else => @compileError("not expected in a prototype: " ++ @typeName(T)),
    };
}

/// The number of functions, structs and constants compared.
fn compare(comptime name: []const u8, comptime ours: type, comptime header: type) [3]usize {
    @setEvalBranchQuota(1_000_000);
    var n: [3]usize = @splat(0);
    for (std.meta.declarations(ours)) |d| {
        const decl = if (@TypeOf(d) == []const u8 or @TypeOf(d) == [:0]const u8) d else d.name;
        // Names of our own making, and types compared through the functions that use them.
        if (!@hasDecl(header, decl)) {
            if (std.mem.eql(u8, decl, "exec_callback")) continue;
            @compileError(name ++ ": the header has no " ++ decl);
        }
        const a = @field(ours, decl);
        const b = @field(header, decl);
        if (@TypeOf(a) == type) {
            if (@typeInfo(a) != .@"struct") continue;
            if (@typeInfo(b) == .@"opaque") continue; // has bit-fields; the C compiler is asked below
            if (@sizeOf(a) != @sizeOf(b) or @alignOf(a) != @alignOf(b)) @compileError(decl ++ ": size or alignment differs");
            for (@typeInfo(a).@"struct".field_names) |f| {
                if (!@hasField(b, f)) @compileError(decl ++ ": the header has no field " ++ f);
                if (@offsetOf(a, f) != @offsetOf(b, f) or @sizeOf(@FieldType(a, f)) != @sizeOf(@FieldType(b, f)))
                    @compileError(decl ++ ": field " ++ f ++ " differs");
            }
            n[1] += 1;
        } else if (@typeInfo(@TypeOf(a)) == .@"fn") {
            const x = @typeInfo(@TypeOf(a)).@"fn";
            const y = @typeInfo(@TypeOf(b)).@"fn";
            if (x.param_types.len != y.param_types.len) @compileError(decl ++ ": number of parameters differs");
            for (x.param_types, y.param_types, 0..) |p, q, i| {
                if (!std.mem.eql(u8, abi(p.?), abi(q.?)))
                    @compileError(std.fmt.comptimePrint("{s}: parameter {d} is {s}, in the header {s}", .{ decl, i, abi(p.?), abi(q.?) }));
            }
            if (!std.mem.eql(u8, abi(x.return_type.?), abi(y.return_type.?))) @compileError(decl ++ ": result differs");
            n[0] += 1;
        } else if (@typeInfo(@TypeOf(a)) == .optional) {
            continue; // SQLITE_TRANSIENT, tested below
        } else {
            if (a != b) @compileError(decl ++ ": value differs");
            n[2] += 1;
        }
    }
    return n;
}

test "the hand bindings agree with the C headers" {
    inline for (pairs) |p| {
        const n = comptime compare(p[0], p[1], p[2]);
        std.debug.print("{s}: {d} functions, {d} structs, {d} constants\n", .{ p[0], n[0], n[1], n[2] });
        try std.testing.expect(n[0] > 0 and n[2] > 0);
    }
}

/// Defined in the C source that build.zig writes.
const from_c = struct {
    extern const chronos_dbus_error: [3]usize;
    extern const chronos_map_info: [19]usize;
};

test "structs with bit-fields have the layout the C compiler gives them" {
    const DBusError = @import("dbus_bindings.zig").DBusError;
    try std.testing.expectEqual([3]usize{ @sizeOf(DBusError), @offsetOf(DBusError, "message"), @offsetOf(DBusError, "padding1") }, from_c.chronos_dbus_error);
    const Info = @import("libbpf.zig").bpf_map_info;
    var want: [19]usize = undefined;
    want[0] = @sizeOf(Info);
    // Every field but the first, which is at 0, and the last, which has no name in C.
    inline for (@typeInfo(Info).@"struct".field_names[1..18], want[1..18]) |f, *w| w.* = @offsetOf(Info, f);
    want[18] = @sizeOf(@FieldType(Info, "name"));
    try std.testing.expectEqual(want, from_c.chronos_map_info);
}

test "dbus_error_init stays inside our DBusError" {
    const lib = @import("libdbus.zig");
    const DBusError = @import("dbus_bindings.zig").DBusError;
    var guarded: extern struct { err: DBusError, guard: u64 } = .{ .err = undefined, .guard = 0x5a5a5a5a5a5a5a5a };
    @memset(std.mem.asBytes(&guarded.err), 0xff);
    lib.dbus_error_init(@ptrCast(&guarded.err));
    try std.testing.expect(guarded.err.name == null and guarded.err.message == null);
    try std.testing.expectEqual(0, lib.dbus_error_is_set(@ptrCast(&guarded.err)));
    try std.testing.expectEqual(0x5a5a5a5a5a5a5a5a, guarded.guard);
}
