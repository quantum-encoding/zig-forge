//! The git pre-push hook: installs and removes only zss' own.

const std = @import("std");
const Io = std.Io;

pub const name = "pre-push";
pub const backup_name = "pre-push.before-zss";

/// Tells zss' hook from another one. Installed hooks carry this line: keep it.
const marker = "# Zig Secret Scanner pre-push hook";

const content =
    \\#!/bin/sh
    \\# Zig Secret Scanner pre-push hook
    \\# Prevents pushing commits containing secrets
    \\
    \\echo "Running secret scan..."
    \\
    \\# Find zss binary
    \\if command -v zss >/dev/null 2>&1; then
    \\    ZSS="zss"
    \\elif [ -x "./zig-out/bin/zss" ]; then
    \\    ZSS="./zig-out/bin/zss"
    \\else
    \\    echo "Warning: zss not found, skipping secret scan"
    \\    exit 0
    \\fi
    \\
    \\# Run scan with high+ severity
    \\$ZSS scan --severity high --quiet .
    \\
    \\if [ $? -ne 0 ]; then
    \\    echo ""
    \\    echo "Secret scan failed! Secrets detected in repository."
    \\    echo "Run 'zss scan .' to see details."
    \\    echo ""
    \\    echo "To bypass this check (not recommended):"
    \\    echo "  git push --no-verify"
    \\    exit 1
    \\fi
    \\
    \\echo "No secrets detected."
    \\exit 0
    \\
;

const Present = enum { none, ours, other };

fn present(io: Io, hooks: Io.Dir) !Present {
    // A link that leads nowhere is somebody's hook too.
    _ = hooks.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .none,
        else => return err,
    };
    var buf: [content.len + 4096]u8 = undefined;
    const text = hooks.readFile(io, name, &buf) catch |err| switch (err) {
        error.FileNotFound => return .other,
        else => return err,
    };
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r"), marker)) return .ours;
    }
    return .other;
}

pub const Installed = enum { installed, installed_and_kept_other };

/// `error.OtherHook`: there is a hook that is not from zss, and `force` is off.
/// `error.PathAlreadyExists`: `force` has no free name to keep that hook under.
pub fn install(io: Io, hooks: Io.Dir, force: bool) !Installed {
    const moved = switch (try present(io, hooks)) {
        .none, .ours => false,
        .other => moved: {
            if (!force) return error.OtherHook;
            try hooks.renamePreserve(name, hooks, backup_name, io);
            break :moved true;
        },
    };
    errdefer if (moved) hooks.rename(backup_name, hooks, name, io) catch {};

    const file = try hooks.createFile(io, name, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, content);
    // Git silently ignores a hook that is not executable.
    try file.setPermissions(io, .fromMode(0o755));
    if ((try file.stat(io)).permissions.toMode() & 0o111 == 0) return error.HookNotExecutable;
    return if (moved) .installed_and_kept_other else .installed;
}

/// `error.OtherHook`: the hook is not from zss and stays.
pub fn uninstall(io: Io, hooks: Io.Dir) !enum { removed, not_installed } {
    switch (try present(io, hooks)) {
        .none => return .not_installed,
        .other => return error.OtherHook,
        .ours => {},
    }
    try hooks.deleteFile(io, name);
    return .removed;
}

const testing = std.testing;
const other_hook = "#!/bin/sh\necho mine\n";

fn expectText(dir: Io.Dir, path: []const u8, expected: []const u8) !void {
    var buf: [content.len + 4096]u8 = undefined;
    try testing.expectEqualStrings(expected, try dir.readFile(testing.io, path, &buf));
}

test "install: a new hook is executable, and zss replaces its own" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (0..2) |_| {
        try testing.expectEqual(.installed, try install(testing.io, tmp.dir, false));
        try expectText(tmp.dir, name, content);
    }
    const stat = try tmp.dir.statFile(testing.io, name, .{});
    try testing.expectEqual(0o111, stat.permissions.toMode() & 0o111);
}

test "install: another hook stays" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = other_hook });
    try testing.expectError(error.OtherHook, install(testing.io, tmp.dir, false));
    try expectText(tmp.dir, name, other_hook);
}

test "install --force: another hook is kept, and an earlier copy is not overwritten" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = other_hook });
    try testing.expectEqual(.installed_and_kept_other, try install(testing.io, tmp.dir, true));
    try expectText(tmp.dir, name, content);
    try expectText(tmp.dir, backup_name, other_hook);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "second\n" });
    try testing.expectError(error.PathAlreadyExists, install(testing.io, tmp.dir, true));
    try expectText(tmp.dir, name, "second\n");
    try expectText(tmp.dir, backup_name, other_hook);
}

test "uninstall: removes zss' own hook only" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectEqual(.not_installed, try uninstall(testing.io, tmp.dir));

    _ = try install(testing.io, tmp.dir, false);
    try testing.expectEqual(.removed, try uninstall(testing.io, tmp.dir));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, name, .{}));

    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = other_hook });
    try testing.expectError(error.OtherHook, uninstall(testing.io, tmp.dir));
    try expectText(tmp.dir, name, other_hook);
}
