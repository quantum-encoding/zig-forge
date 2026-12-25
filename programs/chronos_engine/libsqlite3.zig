//! Hand bindings for the part of sqlite3.h that cognitive-watcher uses. Zig 0.17 has no
//! @cImport. `zig build check-bindings` compares all of it with the installed header.

const std = @import("std");

pub const sqlite3 = opaque {};
pub const sqlite3_stmt = opaque {};

pub const SQLITE_OK: c_int = 0;
pub const SQLITE_DONE: c_int = 101;

/// A function pointer in C. Its one special value here, -1, is not a valid function address on
/// every architecture, so it is passed as plain data, which has the same ABI.
pub const sqlite3_destructor_type = ?*const anyopaque;
/// SQLite makes its own copy of the text.
pub const SQLITE_TRANSIENT: sqlite3_destructor_type = @ptrFromInt(std.math.maxInt(usize));

pub const exec_callback = ?*const fn (?*anyopaque, c_int, [*c][*c]u8, [*c][*c]u8) callconv(.c) c_int;

pub extern "c" fn sqlite3_open(filename: [*c]const u8, db: *?*sqlite3) c_int;
pub extern "c" fn sqlite3_close(db: ?*sqlite3) c_int;
pub extern "c" fn sqlite3_errmsg(db: ?*sqlite3) [*c]const u8;
pub extern "c" fn sqlite3_exec(db: ?*sqlite3, sql: [*c]const u8, callback: exec_callback, arg: ?*anyopaque, err: *[*c]u8) c_int;
pub extern "c" fn sqlite3_free(p: ?*anyopaque) void;
pub extern "c" fn sqlite3_prepare_v2(db: ?*sqlite3, sql: [*c]const u8, n: c_int, stmt: *?*sqlite3_stmt, tail: ?*[*c]const u8) c_int;
pub extern "c" fn sqlite3_step(stmt: ?*sqlite3_stmt) c_int;
pub extern "c" fn sqlite3_finalize(stmt: ?*sqlite3_stmt) c_int;
pub extern "c" fn sqlite3_bind_int(stmt: ?*sqlite3_stmt, i: c_int, value: c_int) c_int;
pub extern "c" fn sqlite3_bind_int64(stmt: ?*sqlite3_stmt, i: c_int, value: c_longlong) c_int;
pub extern "c" fn sqlite3_bind_null(stmt: ?*sqlite3_stmt, i: c_int) c_int;
pub extern "c" fn sqlite3_bind_text(stmt: ?*sqlite3_stmt, i: c_int, text: [*c]const u8, n: c_int, destructor: sqlite3_destructor_type) c_int;
