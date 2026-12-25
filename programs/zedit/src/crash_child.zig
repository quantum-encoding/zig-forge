//! The program `crash_test.zig` kills: opens a file, edits it, records the edit, saves, edits
//! again and records that. Real files, real system calls.
//!
//!     crash_child FILE STATE_DIR PROGRESS_FD

const std = @import("std");
const core = @import("core.zig");
const os = @import("os.zig");

pub fn main(init: std.process.Init.Minimal) !void {
    var args = init.args.iterate();
    _ = args.next();
    const path = args.next().?;
    const state = args.next().?;
    const progress = try std.fmt.parseInt(i32, args.next().?, 10);
    const f = os.fs();
    var fba = std.heap.FixedBufferAllocator.init(&memory);
    const a = fba.allocator();

    var d = try core.Document.init(a, 1);
    const h = try f.open(path, .read, 0);
    const bytes = try f.readAll(a, h, 1 << 20);
    const st = try f.statHandle(h);
    try f.close(h);
    try d.appendCopy(bytes);
    var j = try core.journal.Journal.init(a, f, state, path, core.journal.Journal.keyFor(path));
    j.setBase(.{ .size = d.len(), .hash = core.save.hashText(&d.text) });
    d.observer = j.observer();
    say(progress, "o");
    _ = try d.replace(0, 0, "NEW ", .other, .at(0), .at(4));
    j.flush(&d);
    if (j.failure == null) say(progress, "r");
    const r = try core.save.save(f, .{
        .path = path,
        .text = &d.text,
        .expect = st.identity(),
        .nonce = 42,
        .backup = j.backup(),
        .ctx = &j,
        .beforeCommit = noteSaving,
    });
    say(progress, if (r.how == .renamed) "s" else "i");
    j.clear();
    j.setBase(.{ .size = d.len(), .hash = r.hash });
    d.markSaved();
    _ = try d.replace(0, 0, "MORE ", .other, .at(0), .at(5));
    j.flush(&d);
    if (j.failure == null) say(progress, "R");
}

var memory: [8 << 20]u8 = undefined;

fn noteSaving(ctx: *anyopaque, hash: u64, size: u64) void {
    const j: *core.journal.Journal = @ptrCast(@alignCast(ctx)); // zig-lens-ignore: NAKED-POINTER-CAST our own context
    j.noteSaving(hash, size);
}

/// Tell the parent how far we are, through a pipe it can read after our death.
fn say(fd: i32, s: []const u8) void {
    _ = std.os.linux.write(fd, s.ptr, 1);
}
