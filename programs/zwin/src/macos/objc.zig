//! The part of the Objective-C runtime a Zig program needs to use Cocoa: typed message sends,
//! classes made at run time, strings and autorelease pools. Compiles for other systems, where
//! every message panics and pools do nothing, so callers need no platform checks of their own.

const std = @import("std");
const builtin = @import("builtin");

const available = builtin.os.tag.isDarwin();

pub const Id = *anyopaque;
pub const Sel = *anyopaque;
pub const Class = *anyopaque;
/// Objective-C's BOOL: a C bool on arm64, a signed char on x86_64. One byte, 0 or 1, on both.
pub const Bool = u8;

extern "c" fn objc_msgSend() void;
extern "c" fn objc_getClass(name: [*:0]const u8) ?Class;
extern "c" fn objc_getProtocol(name: [*:0]const u8) ?*anyopaque;
extern "c" fn sel_registerName(name: [*:0]const u8) Sel;
extern "c" fn objc_allocateClassPair(super: ?Class, name: [*:0]const u8, extra: usize) ?Class;
extern "c" fn objc_registerClassPair(cls: Class) void;
extern "c" fn class_addMethod(cls: Class, name: Sel, imp: *const anyopaque, types: [*:0]const u8) bool;
extern "c" fn class_addProtocol(cls: Class, protocol: *anyopaque) bool;
extern "c" fn objc_autoreleasePoolPush() *anyopaque;
extern "c" fn objc_autoreleasePoolPop(pool: *anyopaque) void;

// x86_64 returns structs larger than 16 bytes through a hidden pointer and a separate entry.
const stret = if (builtin.cpu.arch == .x86_64) struct {
    extern "c" fn objc_msgSend_stret() void;
} else struct {};

fn unavailable() noreturn {
    @panic("no Objective-C runtime on this system");
}

/// The registered selector for `name`, looked up once.
pub fn sel(comptime name: [:0]const u8) Sel {
    if (comptime !available) unavailable();
    const cache = struct {
        const key = name;
        var value: ?Sel = null;
    };
    if (@atomicLoad(?Sel, &cache.value, .monotonic)) |s| return s;
    const s = sel_registerName(cache.key);
    @atomicStore(?Sel, &cache.value, s, .monotonic);
    return s;
}

/// A class every supported system has. A missing one is a missing framework at link time.
pub fn class(comptime name: [:0]const u8) Class {
    if (comptime !available) unavailable();
    return objc_getClass(name) orelse std.debug.panic("Objective-C class {s} is missing", .{name});
}

/// Send `name` to `target` with `args`, a tuple whose elements have exactly the C types the
/// method takes. Wrong types here are undefined behaviour: the runtime cannot check them.
pub fn msg(comptime R: type, target: *anyopaque, comptime name: [:0]const u8, args: anytype) R {
    if (comptime !available) unavailable();
    const A = @TypeOf(args);
    const n = args.len;
    const f = if (builtin.cpu.arch == .x86_64 and @sizeOf(R) > 16) &stret.objc_msgSend_stret else &objc_msgSend;
    const F = switch (n) {
        0 => fn (*anyopaque, Sel) callconv(.c) R,
        1 => fn (*anyopaque, Sel, T(A, 0)) callconv(.c) R,
        2 => fn (*anyopaque, Sel, T(A, 0), T(A, 1)) callconv(.c) R,
        3 => fn (*anyopaque, Sel, T(A, 0), T(A, 1), T(A, 2)) callconv(.c) R,
        4 => fn (*anyopaque, Sel, T(A, 0), T(A, 1), T(A, 2), T(A, 3)) callconv(.c) R,
        5 => fn (*anyopaque, Sel, T(A, 0), T(A, 1), T(A, 2), T(A, 3), T(A, 4)) callconv(.c) R,
        6 => fn (*anyopaque, Sel, T(A, 0), T(A, 1), T(A, 2), T(A, 3), T(A, 4), T(A, 5)) callconv(.c) R,
        8 => fn (*anyopaque, Sel, T(A, 0), T(A, 1), T(A, 2), T(A, 3), T(A, 4), T(A, 5), T(A, 6), T(A, 7)) callconv(.c) R,
        10 => fn (*anyopaque, Sel, T(A, 0), T(A, 1), T(A, 2), T(A, 3), T(A, 4), T(A, 5), T(A, 6), T(A, 7), T(A, 8), T(A, 9)) callconv(.c) R,
        9 => fn (*anyopaque, Sel, T(A, 0), T(A, 1), T(A, 2), T(A, 3), T(A, 4), T(A, 5), T(A, 6), T(A, 7), T(A, 8)) callconv(.c) R,
        else => @compileError("msg: add an arity"),
    };
    const p: *const F = @ptrCast(f);
    return @call(.auto, p, .{ target, sel(name) } ++ args);
}

fn T(comptime A: type, comptime i: usize) type {
    const t = @TypeOf(@as(A, undefined)[i]);
    if (t == comptime_int or t == comptime_float) @compileError("msg: give each argument its C type with @as");
    return t;
}

pub fn alloc(comptime name: [:0]const u8) Id {
    return msg(Id, class(name), "alloc", .{});
}

/// `[[Name alloc] init]`; the caller owns it.
pub fn new(comptime name: [:0]const u8) Id {
    return msg(Id, class(name), "new", .{});
}

pub fn release(o: Id) void {
    msg(void, o, "release", .{});
}

pub fn retain(o: Id) Id {
    return msg(Id, o, "retain", .{});
}

/// An autoreleased NSString. Bytes that are not UTF-8 give an empty string.
pub fn string(s: []const u8) Id {
    const o = msg(Id, class("NSString"), "alloc", .{});
    const utf8: usize = 4;
    const made = msg(?Id, o, "initWithBytes:length:encoding:", .{ s.ptr, s.len, utf8 }) orelse
        return msg(Id, class("NSString"), "string", .{});
    return msg(Id, made, "autorelease", .{});
}

/// The UTF-8 of an NSString, valid until the current autorelease pool ends.
pub fn utf8Of(nsstring: Id) []const u8 {
    const p = msg(?[*:0]const u8, nsstring, "UTF8String", .{}) orelse return "";
    return std.mem.span(p);
}

pub const Pool = struct {
    token: *anyopaque,
    pub fn begin() Pool {
        if (comptime !available) return .{ .token = undefined };
        return .{ .token = objc_autoreleasePoolPush() };
    }
    pub fn end(p: Pool) void {
        if (comptime !available) return;
        objc_autoreleasePoolPop(p.token);
    }
};

pub const Method = struct { [:0]const u8, *const anyopaque, [:0]const u8 };

/// Make and register a subclass, or return it if an earlier call did.
pub fn defineClass(comptime name: [:0]const u8, super: Class, protocols: []const [:0]const u8, methods: []const Method) Class {
    if (comptime !available) unavailable();
    if (objc_getClass(name)) |c| return c;
    const c = objc_allocateClassPair(super, name, 0) orelse @panic("cannot make an Objective-C class");
    for (protocols) |p| if (objc_getProtocol(p)) |proto| {
        _ = class_addProtocol(c, proto);
    };
    for (methods) |m| _ = class_addMethod(c, sel_registerName(m[0]), m[1], m[2]);
    objc_registerClassPair(c);
    return c;
}

test "strings go to NSString and back" {
    if (comptime !available) return error.SkipZigTest;
    const pool = Pool.begin();
    defer pool.end();
    try std.testing.expectEqualStrings("héllo, 世界", utf8Of(string("héllo, 世界")));
    try std.testing.expectEqual(@as(usize, 9), msg(usize, string("héllo, 世界"), "length", .{}));
    try std.testing.expectEqualStrings("", utf8Of(string("\xff\xfe")));
}

test "a class made here receives messages" {
    if (comptime !available) return error.SkipZigTest;
    const Impl = struct {
        fn add(_: Id, _: Sel, a: i64, b: f64) callconv(.c) f64 {
            return @as(f64, @floatFromInt(a)) + b;
        }
    };
    const c = defineClass("ZwinTestAdder", class("NSObject"), &.{}, &.{.{ "add:to:", @ptrCast(&Impl.add), "d@:qd" }});
    const o = msg(Id, c, "new", .{});
    defer release(o);
    try std.testing.expectEqual(@as(f64, 5.5), msg(f64, o, "add:to:", .{ @as(i64, 3), @as(f64, 2.5) }));
}
