//! For files.py: what zig_ssh makes of a known_hosts file or a private key.

const std = @import("std");
const ssh = @import("zig_ssh");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const cwd = std.Io.Dir.cwd();
    const text = try cwd.readFileAlloc(init.io, args[2], arena, .limited(1 << 20));
    if (std.mem.eql(u8, args[1], "check")) {
        var buf: [ssh.known_hosts.max_name]u8 = undefined;
        const name = try ssh.known_hosts.fileName(&buf, args[3], try std.fmt.parseInt(u16, args[4], 10));
        const key: ssh.keys.PublicKey = try .fromLine(try cwd.readFileAlloc(init.io, args[5], arena, .limited(1 << 16)));
        return ssh.system.writeAll(1, @tagName(ssh.known_hosts.check(text, name, key)));
    }
    var loaded = ssh.key_file.parse(init.gpa, text, null) catch return ssh.system.writeAll(1, "no");
    defer loaded.deinit(init.gpa);
    try ssh.system.writeAll(1, &loaded.key.publicKey().line());
}
