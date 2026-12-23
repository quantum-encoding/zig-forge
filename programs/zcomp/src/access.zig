//! Who may connect (GUI_SPEC §3.1): the socket's directory is a real directory, 0700 and the
//! session user's, and a connection's SO_PEERCRED uid is the session user's. The process does
//! the system calls; the decisions are here.

const std = @import("std");

const s_ifmt: u32 = 0o170000;
const s_ifdir: u32 = 0o040000;

pub const DirError = error{ NotADirectory, WrongOwner, WrongMode };

/// `mode` and `owner` come from `lstat`, so a symlink is refused as not a directory.
pub fn checkRuntimeDir(mode: u32, owner: u32, session_uid: u32) DirError!void {
    if (mode & s_ifmt != s_ifdir) return error.NotADirectory;
    if (owner != session_uid) return error.WrongOwner;
    if (mode & 0o7777 != 0o700) return error.WrongMode;
}

/// Only the session's own user: root is refused like anyone else.
pub fn peerAllowed(peer_uid: u32, session_uid: u32) bool {
    return peer_uid == session_uid;
}

/// The umask zcomp binds its socket under, so the socket file is 0600.
pub const socket_umask: u32 = 0o177;

const testing = std.testing;

test "§3.1: the socket directory must be a directory, 0700, and the session user's" {
    try checkRuntimeDir(0o040700, 1000, 1000);
    try testing.expectError(error.WrongOwner, checkRuntimeDir(0o040700, 0, 1000));
    try testing.expectError(error.WrongOwner, checkRuntimeDir(0o040700, 1001, 1000));
    for ([_]u32{ 0o040755, 0o040701, 0o040710, 0o040770, 0o040600, 0o041700, 0o042700 }) |m| {
        try testing.expectError(error.WrongMode, checkRuntimeDir(m, 1000, 1000));
    }
    try testing.expectError(error.NotADirectory, checkRuntimeDir(0o120700, 1000, 1000)); // symlink
    try testing.expectError(error.NotADirectory, checkRuntimeDir(0o100700, 1000, 1000)); // file
}

test "§3.1: only the session user's uid may connect, root included in the refusal" {
    try testing.expect(peerAllowed(1000, 1000));
    try testing.expect(!peerAllowed(0, 1000));
    try testing.expect(!peerAllowed(1001, 1000));
    try testing.expect(!peerAllowed(std.math.maxInt(u32), 1000));
}

test "§3.1: a socket bound under the umask is the user's alone" {
    try testing.expectEqual(@as(u32, 0o600), 0o777 & ~socket_umask);
}
