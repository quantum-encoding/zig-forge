//! zage-keygen: age-keygen's command line.

const std = @import("std");
const Io = std.Io;
const age = @import("zig_age");
const console = @import("console.zig");
const keys = @import("keys.zig");
const quoted = console.quoted;

const version = @import("version").text;

const usage =
    \\Usage:
    \\    zage-keygen [-pq=false] [-o OUTPUT]
    \\    zage-keygen -y [-o OUTPUT] [INPUT]
    \\
    \\Options:
    \\    -pq=false            Make a classic X25519 key, not a post-quantum one
    \\                         (ML-KEM-768 with X25519).
    \\    -o, --output OUTPUT  Write to the new file OUTPUT, which only you can read.
    \\    -y                   Print the recipients that belong to an identity file.
    \\    --version            Print the version.
    \\
    \\Without -o the result goes to standard output. An existing OUTPUT is not overwritten.
    \\INPUT is standard input if it is left out or "-".
;

pub fn main(init: std.process.Init) !u8 {
    console.hardenProcess();
    const c: console.Console = .{ .io = init.io, .name = "zage-keygen" };
    var wiping: age.secret.WipingAllocator = .{ .child = init.gpa };
    var arena: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer arena.deinit();
    run(&c, arena.allocator(), init.io, try init.minimal.args.toSlice(init.arena.allocator())) catch |e| switch (e) {
        error.Reported => return 1,
        error.Usage => {
            c.say("{s}", .{usage});
            return 2;
        },
        error.Help => c.say("{s}", .{usage}),
        error.OutOfMemory => {
            c.say("zage-keygen: error: out of memory", .{});
            return 1;
        },
    };
    return 0;
}

fn run(c: *const console.Console, arena: std.mem.Allocator, io: Io, args: []const [:0]const u8) error{ Reported, Usage, Help, OutOfMemory }!void {
    var output: []const u8 = "";
    var convert = false;
    var post_quantum: ?bool = null;
    var only_version = false;
    var o: console.Options = .{ .args = args, .console = c };
    const Name = enum { o, output, y, pq, version, h, help };
    while (try o.next()) |item| switch (std.meta.stringToEnum(Name, item.name) orelse return o.unknown(item)) {
        .o, .output => output = try o.value(item),
        .y => convert = try o.boolean(item),
        .pq => post_quantum = try o.boolean(item),
        .version => only_version = try o.boolean(item),
        .h, .help => return error.Help,
    };
    if (only_version) return Io.File.stdout().writeStreamingAll(io, version ++ "\n") catch |e| c.fail("{s}", .{console.reason(e)});
    const rest = o.rest();
    if (rest.len > @intFromBool(convert)) return c.fail("too many arguments", .{});
    if (convert and post_quantum != null) return c.fail("-pq cannot be used with -y", .{});

    var text: std.ArrayList(u8) = .empty;
    var public: []const u8 = "";
    if (convert) {
        var k: keys.Keys = .{ .arena = arena, .io = io, .console = c };
        var ids: std.ArrayList(keys.Identity) = .empty;
        try k.identityFile(if (rest.len == 1 and rest[0].len > 0) rest[0] else "-", &ids);
        for (ids.items) |id| switch (id) {
            .encrypted => return c.fail("the identity file is encrypted: decrypt it first", .{}),
            .ssh_ed25519, .encrypted_ssh => return c.fail("an SSH key has its recipient in the .pub file", .{}),
            inline else => |key| {
                try text.appendSlice(arena, &key.toRecipient().toText());
                try text.append(arena, '\n');
            },
        };
    } else {
        const now = std.math.cast(u64, Io.Timestamp.now(io, .real).toSeconds()) orelse 0;
        if (post_quantum orelse true) {
            public = try generate(age.hybrid.Identity, c, arena, io, now, &text);
        } else public = try generate(age.x25519.Identity, c, arena, io, now, &text);
    }

    var out: Io.File = .stdout();
    if (output.len > 0) out = Io.Dir.cwd().createFile(io, output, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |e|
        return c.fail("failed to open output file {f}: {s}", .{ quoted(output), console.reason(e) });
    defer if (output.len > 0) out.close(io);
    if (!convert) {
        if (out.stat(io)) |s| {
            if (s.kind == .file and s.permissions.toMode() & 0o004 != 0) c.warning("writing secret key to a world-readable file", .{});
        } else |_| {}
    }
    out.writeStreamingAll(io, text.items) catch |e| return c.fail("failed to write output: {s}", .{console.reason(e)});
    // Once the secret key is safe: a public key that is used and has none loses what it encrypts.
    if (!convert and !(out.isTty(io) catch false)) c.say("Public key: {s}", .{public});
}

/// The lines of the key file go to `text`; returns the public key in it.
fn generate(comptime Key: type, c: *const console.Console, arena: std.mem.Allocator, io: Io, now: u64, text: *std.ArrayList(u8)) error{ Reported, OutOfMemory }![]const u8 {
    defer age.secret.burnStack();
    var id = Key.generate(.fromIo(&io)) catch |e| return c.fail("{s}", .{console.reason(e)});
    defer id.wipe();
    const public = try arena.dupe(u8, &id.toRecipient().toText());
    var secret = id.toText();
    defer age.secret.wipe(&secret);
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = now };
    const day = seconds.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const time = seconds.getDaySeconds();
    try text.print(arena, "# created: {d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z\n# public key: {s}\n{s}\n", .{
        day.year,               month.month.numeric(),     month.day_index + 1,
        time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
        public,                 secret,
    });
    return public;
}
