//! Profiles: JSON files that say what a program may do. A key that this program doesn't know is
//! an error, so that nobody counts on a rule that isn't enforced.

const std = @import("std");
const syscalls = @import("syscalls.zig");
const caps = @import("capabilities.zig");

pub const Action = enum { kill, errno, allow };
pub const Network = enum { none, host };

pub const Profile = struct {
    profile_name: []const u8,
    description: []const u8 = "",
    version: []const u8 = "",
    author: []const u8 = "",
    threat_model: []const u8 = "",
    metadata: std.json.Value = .null,

    syscalls: Syscalls,
    capabilities: Capabilities = .{},
    namespaces: Namespaces = .{},
    filesystem: Filesystem = .{},
    limits: Limits = .{},

    pub const Syscalls = struct {
        comment: []const u8 = "",
        default_action: Action,
        errno_value: ?u16 = null,
        allowed: []const []const u8,
        blocked: []const []const u8 = &.{},
    };

    pub const Capabilities = struct {
        comment: []const u8 = "",
        keep: []const []const u8 = &.{},
    };

    pub const Namespaces = struct {
        comment: []const u8 = "",
        network: Network = .none,
    };

    pub const Filesystem = struct {
        comment: []const u8 = "",
        /// Host paths that may be written to. One that doesn't exist is left out.
        writable_paths: []const []const u8 = &.{},
        /// Host paths that are covered. "~/" is the home directory in HOME.
        hidden_paths: []const []const u8 = &.{},
    };

    pub const Limits = struct {
        comment: []const u8 = "",
        max_open_files: ?u32 = null,
        max_memory_mb: ?u32 = null,
        max_cpu_time_sec: ?u32 = null,
        max_processes: ?u32 = null,
        max_execution_time_sec: ?u32 = null,
    };
};

const max_errno = 4095;

pub fn parse(arena: std.mem.Allocator, text: []const u8) !Profile {
    const p = try std.json.parseFromSliceLeaky(Profile, arena, text, .{ .allocate = .alloc_always });
    try validate(&p);
    return p;
}

fn has(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn validate(p: *const Profile) !void {
    const s = &p.syscalls;
    for ([_][]const []const u8{ s.allowed, s.blocked }) |names| for (names) |n| {
        if (syscalls.number(n) == null) return fail(error.UnknownSyscall, n);
    };
    for (s.allowed) |n| {
        if (has(s.blocked, n)) return fail(error.AllowedAndBlocked, n);
        // The filter doesn't see what is asked for through a ring.
        if (std.mem.startsWith(u8, n, "io_uring_")) return fail(error.GoesRoundTheFilter, n);
    }
    if (s.default_action == .errno) {
        const e = s.errno_value orelse return fail(error.InvalidErrno, "missing");
        if (e == 0 or e > max_errno) return fail(error.InvalidErrno, "out of range");
        // A program refused random bytes with an error may go on and make its keys from a guess.
        // Being killed for asking is safe.
        if (!has(s.allowed, "getrandom") and !has(s.blocked, "getrandom")) return fail(error.GetrandomFails, "getrandom");
    }
    for (p.capabilities.keep) |n| if (caps.number(n) == null) return fail(error.UnknownCapability, n);
    for (p.filesystem.writable_paths) |n| if (!std.fs.path.isAbsolute(n)) return fail(error.InvalidPath, n);
    for (p.filesystem.hidden_paths) |n| {
        if (!std.fs.path.isAbsolute(n) and !std.mem.startsWith(u8, n, "~/")) return fail(error.InvalidPath, n);
    }
    inline for (.{ "max_open_files", "max_memory_mb", "max_cpu_time_sec", "max_processes", "max_execution_time_sec" }) |name| {
        if (@field(p.limits, name)) |v| if (v == 0) return fail(error.InvalidLimit, name);
    }
}

fn fail(err: anyerror, what: []const u8) anyerror {
    if (!@import("builtin").is_test) std.debug.print("zig-jail: {t}: {s}\n", .{ err, what });
    return err;
}

/// Letters, digits, '-', '_' and '.', not first: the name is no way out of the directory.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 100 or name[0] == '.') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

const testing = std.testing;

fn parsed(text: []const u8) !Profile {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try parse(arena.allocator(), text);
    // Only numbers outlive the arena.
    p.profile_name = "";
    return p;
}

test "keys that nothing enforces are refused, at every level" {
    const ok =
        \\{"profile_name":"t","syscalls":{"default_action":"kill","allowed":["read"]}}
    ;
    try testing.expectEqual(Network.none, (try parsed(ok)).namespaces.network);
    for ([_][]const u8{
        \\{"profile_name":"t","syscalls":{"default_action":"kill","allowed":[]},"network_filter":{}}
        ,
        \\{"profile_name":"t","syscalls":{"default_action":"kill","allowed":[],"conditional":[]}}
        ,
        \\{"profile_name":"t","syscalls":{"default_action":"kill","allowed":[]},"filesystem":{"protected_paths":["/etc"]}}
        ,
        \\{"profile_name":"t","syscalls":{"default_action":"kill","allowed":[]},"limits":{"max_files":1}}
        ,
        \\{"profile_name":"t","syscalls":{"default_action":"kill","allowed":[]},"capabilities":{"drop_all":false}}
        ,
    }) |text| try testing.expectError(error.UnknownField, parsed(text));
}

test "a profile that is cut, empty or of other types gives an error" {
    const full =
        \\{"profile_name":"t","syscalls":{"default_action":"errno","errno_value":1,"allowed":["read","getrandom"],"blocked":["ptrace"]},"limits":{"max_processes":3}}
    ;
    _ = try parsed(full);
    for (0..full.len) |n| if (parsed(full[0..n])) |_| return error.CutProfileAccepted else |_| {};
    for ([_][]const u8{ "[]", "null", "{}", "{\"profile_name\":1}", "{\"profile_name\":\"t\",\"syscalls\":[]}" }) |text| {
        if (parsed(text)) |_| return error.Accepted else |_| {}
    }
}

test "rules that can't hold are refused" {
    const t =
        \\{{"profile_name":"t","syscalls":{{"default_action":"{s}","allowed":[{s}],"blocked":[{s}]}}{s}}}
    ;
    const cases = [_]struct { a: []const u8 = "kill", allowed: []const u8 = "", blocked: []const u8 = "", rest: []const u8 = "", err: ?anyerror }{
        .{ .blocked = "\"ptrace\",\"bpf\"", .err = null },
        .{ .blocked = "\"ptraec\"", .err = error.UnknownSyscall },
        .{ .allowed = "\"waitpid\"", .err = error.UnknownSyscall },
        .{ .allowed = "\"read\"", .blocked = "\"read\"", .err = error.AllowedAndBlocked },
        .{ .allowed = "\"io_uring_setup\"", .err = error.GoesRoundTheFilter },
        .{ .a = "errno", .allowed = "\"getrandom\"", .err = error.InvalidErrno },
        .{ .a = "errno", .rest = ",\"x\":1", .err = error.UnknownField },
        .{ .a = "other", .err = error.InvalidEnumTag },
        .{ .rest = ",\"capabilities\":{\"keep\":[\"CAP_NET_RAW\"]}", .err = null },
        .{ .rest = ",\"capabilities\":{\"keep\":[\"CAP_NET_ROW\"]}", .err = error.UnknownCapability },
        .{ .rest = ",\"filesystem\":{\"writable_paths\":[\"tmp\"]}", .err = error.InvalidPath },
        .{ .rest = ",\"filesystem\":{\"hidden_paths\":[\"~x\"]}", .err = error.InvalidPath },
        .{ .rest = ",\"filesystem\":{\"hidden_paths\":[\"~/x\",\"/y\"]}", .err = null },
        .{ .rest = ",\"limits\":{\"max_processes\":0}", .err = error.InvalidLimit },
    };
    for (cases) |c| {
        const text = try std.fmt.allocPrint(testing.allocator, t, .{ c.a, c.allowed, c.blocked, c.rest });
        defer testing.allocator.free(text);
        if (c.err) |e| try testing.expectError(e, parsed(text)) else _ = try parsed(text);
    }
}

test "one that answers getrandom with an error is refused" {
    const t =
        \\{{"profile_name":"t","syscalls":{{"default_action":"errno","errno_value":{d},"allowed":[{s}],"blocked":[{s}]}}}}
    ;
    const cases = [_]struct { errno: u32 = 1, allowed: []const u8 = "\"read\"", blocked: []const u8 = "", err: ?anyerror }{
        .{ .err = error.GetrandomFails },
        .{ .allowed = "\"getrandom\"", .err = null },
        .{ .blocked = "\"getrandom\"", .err = null },
        .{ .errno = 0, .allowed = "\"getrandom\"", .err = error.InvalidErrno },
        .{ .errno = 4096, .allowed = "\"getrandom\"", .err = error.InvalidErrno },
    };
    for (cases) |c| {
        const text = try std.fmt.allocPrint(testing.allocator, t, .{ c.errno, c.allowed, c.blocked });
        defer testing.allocator.free(text);
        if (c.err) |e| try testing.expectError(e, parsed(text)) else _ = try parsed(text);
    }
}

test "a profile's name is no path" {
    for ([_][]const u8{ "minimal", "python-safe", "a.b_c-1" }) |n| try testing.expect(validName(n));
    for ([_][]const u8{ "", ".", "..", "../x", "a/b", "/etc/x", ".x", "a\x00b", "a b" }) |n| try testing.expect(!validName(n));
}
