//! Uses all of the core, for the check that it needs no operating system.

const std = @import("std");
const age = @import("root.zig");

export fn encrypt(gpa: *const std.mem.Allocator, entropy: *const age.Entropy, out: *std.Io.Writer, text: [*]const u8, len: usize) bool {
    return tryEncrypt(gpa.*, entropy.*, out, text[0..len]) catch false;
}

fn tryEncrypt(gpa: std.mem.Allocator, entropy: age.Entropy, out: *std.Io.Writer, text: []const u8) !bool {
    var x: age.x25519.Identity = try .generate(entropy);
    defer x.wipe();
    const xr: age.x25519.Recipient = try .parse(&x.toRecipient().toText());
    var h: age.hybrid.Identity = try .generate(entropy);
    defer h.wipe();
    const hr: age.hybrid.Recipient = try .parse(&h.toRecipient().toText());
    const s: age.scrypt.Recipient = .{ .passphrase = text };
    const ed: age.ssh_ed25519.Recipient = try .parse(text);
    const all = [_]age.Recipient{ xr.recipient(), hr.recipient(), s.recipient(), ed.recipient() };
    for (all) |r| {
        var e: age.Encryptor = try .init(gpa, out, &.{r}, entropy, .{ .armor = true });
        defer e.deinit();
        try e.write(text);
        try e.finish();
    }
    return true;
}

export fn decrypt(gpa: *const std.mem.Allocator, in: *std.Io.Reader, out: *std.Io.Writer, text: [*]const u8, len: usize) bool {
    return tryDecrypt(gpa.*, in, out, text[0..len]) catch false;
}

fn tryDecrypt(gpa: std.mem.Allocator, in: *std.Io.Reader, out: *std.Io.Writer, text: []const u8) !bool {
    const x: age.x25519.Identity = try .parse(text);
    const h: age.hybrid.Identity = try .parse(text);
    const s: age.scrypt.Identity = .{ .passphrase = text };
    const e: age.ssh_ed25519.Identity = try .fromFile(gpa, text, text);
    var d: age.Decryptor = try .init(gpa, in, &.{ x.identity(), h.identity(), s.identity(), e.identity() }, .{});
    defer d.deinit();
    while (try d.next()) |piece| try out.writeAll(piece);
    return true;
}

pub const panic = std.debug.no_panic;
