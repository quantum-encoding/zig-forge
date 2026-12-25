//! zage: age's command line.

const std = @import("std");
const Io = std.Io;
const age = @import("zig_age");
const console = @import("console.zig");
const keys = @import("keys.zig");
const quoted = console.quoted;

const version = @import("version").text;

const usage =
    \\Usage:
    \\    zage [--encrypt] (-r RECIPIENT | -R PATH)... [--armor] [-o OUTPUT] [INPUT]
    \\    zage [--encrypt] --passphrase [--armor] [-o OUTPUT] [INPUT]
    \\    zage --decrypt [-i PATH]... [-o OUTPUT] [INPUT]
    \\
    \\Options:
    \\    -e, --encrypt               Encrypt. This is the default.
    \\    -d, --decrypt               Decrypt.
    \\    -o, --output OUTPUT         Write to the file OUTPUT.
    \\    -a, --armor                 Write text (PEM) when encrypting.
    \\    -p, --passphrase            Encrypt with a passphrase.
    \\    -r, --recipient RECIPIENT   Encrypt to RECIPIENT. Can be repeated.
    \\    -R, --recipients-file PATH  Encrypt to the recipients in PATH. Can be repeated.
    \\    -i, --identity PATH         Decrypt with the identities in PATH. With --encrypt,
    \\                                encrypt to them. Can be repeated.
    \\    --version                   Print the version.
    \\
    \\INPUT is standard input if it is left out or "-", OUTPUT standard output. An existing
    \\OUTPUT is overwritten.
    \\
    \\RECIPIENT is a public key from zage-keygen or age-keygen ("age1...") or an SSH key
    \\("ssh-ed25519 AAAA..."). A recipients file has one on each line, an identity file has
    \\secret keys ("AGE-SECRET-KEY-...") or is an SSH private key (Ed25519).
    \\Empty lines and lines that start with "#" are ignored. An identity file may itself be
    \\encrypted with a passphrase. PATH "-" is standard input.
    \\
    \\Example:
    \\    $ zage-keygen -o key.txt
    \\    Public key: age1pq1...
    \\    $ tar cz data | zage -r age1pq1... > data.tar.gz.age
    \\    $ zage -d -i key.txt -o data.tar.gz data.tar.gz.age
;

const Settings = struct {
    encrypt: bool = false,
    decrypt: bool = false,
    armor: bool = false,
    passphrase: bool = false,
    output: []const u8 = "",
    input: []const u8 = "",
    recipients: std.ArrayList([]const u8) = .empty,
    recipients_files: std.ArrayList([]const u8) = .empty,
    identities: std.ArrayList([]const u8) = .empty,
};

pub fn main(init: std.process.Init) !u8 {
    console.hardenProcess();
    const c: console.Console = .{ .io = init.io, .name = "zage" };
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len <= 1) {
        c.say("{s}", .{usage});
        return 1;
    }
    var wiping: age.secret.WipingAllocator = .{ .child = init.gpa };
    // Everything is erased at the end, which every way out has to come by.
    var arena: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer arena.deinit();
    var tool: Tool = .{
        .c = &c,
        .io = init.io,
        .gpa = wiping.allocator(),
        .arena = arena.allocator(),
        .keys = .{ .arena = arena.allocator(), .io = init.io, .console = &c },
    };
    tool.run(args, init.environ_map) catch |e| switch (e) {
        error.Reported => return 1,
        error.Usage => {
            c.say("{s}", .{usage});
            return 2;
        },
        error.Help => {
            c.say("{s}", .{usage});
            return 0;
        },
        error.OutOfMemory => {
            c.say("zage: error: out of memory", .{});
            return 1;
        },
    };
    return 0;
}

const Tool = struct {
    c: *const console.Console,
    io: Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    keys: keys.Keys,
    s: Settings = .{},
    policy: Policy = .{},

    const Error = error{ Reported, Usage, Help, OutOfMemory };

    fn run(t: *Tool, args: []const [:0]const u8, environment: *const std.process.Environ.Map) Error!void {
        if (!try t.parse(args)) {
            Io.File.stdout().writeStreamingAll(t.io, version ++ "\n") catch |e| return t.c.fail("{s}", .{console.reason(e)});
            return;
        }
        try t.checkSettings();
        t.policy = try .fromEnvironment(t.c, environment);

        var in_file: Io.File = .stdin();
        const from_stdin = t.s.input.len == 0 or std.mem.eql(u8, t.s.input, "-");
        if (from_stdin) {
            t.keys.stdin_in_use = true;
        } else {
            in_file = Io.Dir.cwd().openFile(t.io, t.s.input, .{}) catch |e|
                return t.c.fail("failed to open input file {f}: {s}", .{ quoted(t.s.input), console.reason(e) });
        }
        defer if (!from_stdin) in_file.close(t.io);
        const buffer = try t.arena.alloc(u8, 64 << 10);
        var file_reader = in_file.readerStreaming(t.io, buffer);
        var in: *Io.Reader = &file_reader.interface;

        const typed = from_stdin and in_file.isTty(t.io) catch false;
        var typed_reader: Io.Reader = undefined;
        if (t.s.decrypt and typed) {
            typed_reader = .fixed(try t.typedInput(in_file));
            in = &typed_reader;
        }

        // Decrypted chunks are not held back; the small writes of the encoder are collected.
        var out: console.Output = .init(t.io, t.gpa, if (t.s.decrypt) &.{} else try t.arena.alloc(u8, 64 << 10));
        defer out.deinit();
        var printable_only = false;
        if (t.s.output.len > 0 and !std.mem.eql(u8, t.s.output, "-")) {
            try t.checkOverlap();
            out.to = .{ .path = t.s.output };
        } else if (Io.File.stdout().isTty(t.io) catch false) {
            const forced = t.s.output.len > 0;
            if (!forced and !t.s.decrypt and !t.s.armor) return t.c.failHint("refusing to output binary to the terminal", .{}, &.{ "did you mean to use -a/--armor?", "force anyway with \"-o -\"" });
            printable_only = !forced and t.s.decrypt;
            // Nothing in between what is typed, either.
            if (printable_only or typed) out.to = .{ .memory = .empty };
        }

        (if (t.s.decrypt) t.decrypt(in, &out) else t.encrypt(in, &out)) catch |e| switch (e) {
            error.Reported => return error.Reported,
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => return if (out.to == .path or out.to == .file)
                t.c.fail("failed to write output file {f}: {s}", .{ quoted(t.s.output), console.reason(out.failure orelse e) })
            else
                t.c.fail("failed to write output: {s}", .{console.reason(out.failure orelse e)}),
            error.ReadFailed => return t.c.fail("failed to read the input: {s}", .{console.reason(file_reader.err orelse e)}),
            else => return t.c.fail("{s}", .{keys.describe(e)}),
        };

        if (out.to == .memory) {
            const text = out.to.memory.items;
            if (printable_only and !printable(text)) return t.c.failHint("refusing to output binary to the terminal", .{}, &.{"force anyway with \"-o -\""});
            Io.File.stdout().writeStreamingAll(t.io, text) catch |e| return t.c.fail("failed to write output: {s}", .{console.reason(e)});
        }
    }

    /// False if only the version was asked for.
    fn parse(t: *Tool, args: []const [:0]const u8) Error!bool {
        var o: console.Options = .{ .args = args, .console = t.c };
        const Name = enum { e, encrypt, d, decrypt, o, output, a, armor, p, passphrase, r, recipient, R, @"recipients-file", i, identity, j, version, h, help };
        var only_version = false;
        while (try o.next()) |item| switch (std.meta.stringToEnum(Name, item.name) orelse return o.unknown(item)) {
            .e, .encrypt => t.s.encrypt = try o.boolean(item),
            .d, .decrypt => t.s.decrypt = try o.boolean(item),
            .a, .armor => t.s.armor = try o.boolean(item),
            .p, .passphrase => t.s.passphrase = try o.boolean(item),
            .version => only_version = try o.boolean(item),
            .o, .output => t.s.output = try o.value(item),
            .r, .recipient => try t.s.recipients.append(t.arena, try o.value(item)),
            .R, .@"recipients-file" => try t.s.recipients_files.append(t.arena, try o.value(item)),
            .i, .identity => try t.s.identities.append(t.arena, try o.value(item)),
            .j => return t.c.fail("plugins are not supported", .{}),
            .h, .help => return error.Help,
        };
        if (only_version) return false;
        const rest = o.rest();
        if (rest.len > 1) return t.c.failHint("too many INPUT arguments, the second is {f}", .{quoted(rest[1])}, &.{
            if (rest[1].len > 0 and rest[1][0] == '-') "the input file must be specified after all flags" else "only a single input file may be specified at a time",
        });
        if (rest.len == 1) t.s.input = rest[0];
        return true;
    }

    fn checkSettings(t: *Tool) Error!void {
        const s = &t.s;
        const c = t.c;
        if (s.decrypt) {
            if (s.encrypt) return c.fail("-e/--encrypt can't be used with -d/--decrypt", .{});
            if (s.armor) return c.failHint("-a/--armor can't be used with -d/--decrypt", .{}, &.{"armored files are detected automatically"});
            if (s.passphrase) return c.failHint("-p/--passphrase can't be used with -d/--decrypt", .{}, &.{"password protected files are detected automatically"});
            const mean = "did you mean to use -i/--identity to specify a private key?";
            if (s.recipients.items.len > 0) return c.failHint("-r/--recipient can't be used with -d/--decrypt", .{}, &.{mean});
            if (s.recipients_files.items.len > 0) return c.failHint("-R/--recipients-file can't be used with -d/--decrypt", .{}, &.{mean});
        } else {
            if (s.identities.items.len > 0 and !s.encrypt) return c.failHint("-i/--identity can't be used in encryption mode unless -e/--encrypt is given", .{}, &.{"did you forget to specify -d/--decrypt?"});
            const none = s.recipients.items.len + s.recipients_files.items.len + s.identities.items.len == 0;
            if (none and !s.passphrase) return c.failHint("missing recipients", .{}, &.{"did you forget to specify -r/--recipient, -R/--recipients-file or -p/--passphrase?"});
            if (s.passphrase) {
                if (s.recipients.items.len > 0) return c.fail("-p/--passphrase can't be combined with -r/--recipient", .{});
                if (s.recipients_files.items.len > 0) return c.fail("-p/--passphrase can't be combined with -R/--recipients-file", .{});
                if (s.identities.items.len > 0) return c.fail("-p/--passphrase can't be combined with -i/--identity", .{});
            }
        }
        warnTwice(c, s.recipients.items, "recipient");
        warnTwice(c, s.recipients_files.items, "recipients file");
        warnTwice(c, s.identities.items, "identity file");
    }

    fn warnTwice(c: *const console.Console, list: []const []const u8, what: []const u8) void {
        for (list, 0..) |a, i| {
            var before: usize = 0;
            for (list[0..i]) |b| before += @intFromBool(std.mem.eql(u8, a, b));
            if (before == 1) c.warning("duplicate {s} {f}", .{ what, quoted(a) });
        }
    }

    /// Writing over the input would lose it before it has been read, and over a key for good.
    fn checkOverlap(t: *Tool) Error!void {
        const out = console.FileId.ofPath(t.s.output) orelse return;
        const lists = [_][]const []const u8{ t.s.identities.items, t.s.recipients_files.items, &.{t.s.input} };
        for (lists) |list| for (list) |path| {
            const id = console.FileId.ofPath(path) orelse continue;
            if (id.same(out)) return t.overlap();
        };
        const id = console.FileId.ofFile(.stdin()) orelse return;
        if (id.regular and id.same(out)) return t.overlap();
    }

    fn overlap(t: *Tool) error{Reported} {
        return t.c.fail("input and output file are the same: {f}", .{quoted(t.s.output)});
    }

    /// Armor that is typed or pasted, up to its end, so that a question for a passphrase does
    /// not come in between.
    fn typedInput(t: *Tool, file: Io.File) Error![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        while (std.mem.indexOf(u8, text.items, age.armor.end ++ "\n") == null) {
            if (text.items.len > 64 << 20) return t.c.fail("the input is too long to be typed", .{});
            // The terminal gives one line at a time.
            const room = try text.addManyAsSlice(t.arena, 4096);
            const n = file.readStreaming(t.io, &.{room}) catch |e| switch (e) {
                error.EndOfStream => 0,
                else => return t.c.fail("failed to read the input: {s}", .{console.reason(e)}),
            };
            text.shrinkRetainingCapacity(text.items.len - 4096 + n);
            if (n == 0) break;
        }
        return text.items;
    }

    fn encrypt(t: *Tool, in: *Io.Reader, out: *console.Output) !void {
        var passphrase: [console.max_passphrase]u8 = undefined;
        defer age.secret.wipe(&passphrase);
        var scrypt: age.scrypt.Recipient = undefined;
        var list: std.ArrayList(age.Recipient) = .empty;
        var classic: std.ArrayList([]const u8) = .empty;
        if (t.s.passphrase) {
            scrypt = .{ .passphrase = try keys.newPassphrase(&t.keys, &passphrase) };
            try list.append(t.arena, scrypt.recipient());
        } else {
            var all: std.ArrayList(keys.Recipient) = .empty;
            for (t.s.recipients.items) |text| try all.append(t.arena, try t.keys.recipientArgument(text));
            for (t.s.recipients_files.items) |path| try t.keys.recipientsFile(path, &all);
            for (t.s.identities.items) |path| {
                var ids: std.ArrayList(keys.Identity) = .empty;
                try t.keys.identityFile(path, &ids);
                for (ids.items) |id| try id.recipients(t.arena, &all);
            }
            for (all.items) |*r| {
                try list.append(t.arena, r.recipient());
                switch (r.*) {
                    inline .x25519, .ssh_ed25519 => |*key| try classic.append(t.arena, try t.arena.dupe(u8, &key.toText())),
                    .hybrid => {},
                }
            }
            // Mixing comes first: a policy would only hide the simpler mistake.
            if (classic.items.len > 0 and classic.items.len < list.items.len) return t.c.fail("post-quantum recipients can't be combined with others in one file", .{});
        }
        if (classic.items.len > 0 and t.policy.required != .ALLOW_INSECURE) {
            t.c.say("zage: error: refusing to encrypt to recipients that are not post-quantum", .{});
            for (classic.items) |r| t.c.hint("    {s}", .{r});
            t.c.hint("force anyway with AGE_PQC_REQUIRED=ALLOW_INSECURE", .{});
            return error.Reported;
        }
        var e: age.Encryptor = try .init(t.gpa, &out.interface, list.items, .fromIo(&t.io), .{ .armor = t.s.armor });
        defer e.deinit();
        t.policy.warn(t.c, classic.items);
        while (true) {
            const piece = in.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => return error.ReadFailed,
            };
            try e.write(piece);
            in.toss(piece.len);
        }
        try e.finish();
        try out.interface.flush();
    }

    fn decrypt(t: *Tool, in: *Io.Reader, out: *console.Output) !void {
        // PowerShell's redirection makes CR LF of line feeds, or UTF-16 of everything.
        if (in.peek(22)) |start| {
            if (std.mem.eql(u8, start, "age-encryption.org/v1\r") or std.mem.startsWith(u8, start, "\xff\xfea\x00g\x00e\x00-\x00"))
                return t.c.failHint("invalid header intro", .{}, &.{ "it looks like this file was corrupted by PowerShell redirection", "consider using -o or -a to encrypt files in PowerShell" });
        } else |_| {}

        var ids: std.ArrayList(age.Identity) = .empty;
        try ids.append(t.arena, .{ .context = t, .unwrapFn = checkPolicy });
        const ask: keys.Passphrase = .{ .keys = &t.keys };
        const with_keys = t.s.identities.items.len > 0;
        if (with_keys) {
            var all: std.ArrayList(keys.Identity) = .empty;
            for (t.s.identities.items) |path| try t.keys.identityFile(path, &all);
            for (all.items) |id| try ids.append(t.arena, id.identity());
            try ids.append(t.arena, .{ .context = t, .unwrapFn = refusePassphrase });
        } else try ids.append(t.arena, ask.identity());

        var d = age.Decryptor.init(t.gpa, in, ids.items, .{}) catch |e| return switch (e) {
            error.IdentityFailed => error.Reported,
            error.NoMatch => if (with_keys) e else t.c.failHint("file is not passphrase-encrypted, identities are required", .{}, &.{"specify identities with -i/--identity to decrypt this file"}),
            else => e,
        };
        defer d.deinit();
        t.policy.warn(t.c, try t.classicStanzas(d.header.stanzas));
        while (try d.next()) |piece| try out.interface.writeAll(piece);
        // Of a file without content too.
        try out.create();
    }

    fn classicStanzas(t: *Tool, stanzas: []const age.Stanza) error{OutOfMemory}![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        // Known not to be post-quantum; others say nothing.
        const classic = [_][]const u8{ "X25519", "ssh-ed25519", "ssh-rsa", "p256tag", "piv-p256", "tpm-ecc", "tlock" };
        for (stanzas) |s| for (classic) |name| {
            if (std.mem.eql(u8, s.type, name)) try out.append(t.arena, name);
        };
        return out.items;
    }

    fn checkPolicy(context: *const anyopaque, _: std.mem.Allocator, stanzas: []const age.Stanza, _: *age.FileKey) age.UnwrapError!bool {
        const t: *Tool = @ptrCast(@alignCast(@constCast(context)));
        if (t.policy.required != .YES) return false;
        const classic = try t.classicStanzas(stanzas);
        if (classic.len == 0) return false;
        t.c.say("zage: error: refusing to decrypt a file that is not encrypted to post-quantum recipients", .{});
        for (classic) |name| t.c.hint("    {s} recipient", .{name});
        t.c.hint("force anyway with AGE_PQC_REQUIRED=ALLOW_ONLY_DECRYPT", .{});
        return error.IdentityFailed;
    }

    fn refusePassphrase(context: *const anyopaque, _: std.mem.Allocator, stanzas: []const age.Stanza, _: *age.FileKey) age.UnwrapError!bool {
        const t: *const Tool = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, stanzas[0].type, age.scrypt.stanza_type)) return false;
        t.c.failHint("file is passphrase-encrypted but identities were specified with -i/--identity", .{}, &.{"remove all -i/--identity flags to decrypt passphrase-encrypted files"}) catch return error.IdentityFailed;
    }
};

/// What age's environment variables say about recipients that a quantum computer could break.
const Policy = struct {
    required: Required = .ALLOW_INSECURE,
    warnings: Warnings = .DEFAULT,

    const Required = enum { YES, ALLOW_ONLY_DECRYPT, ALLOW_INSECURE };
    const Warnings = enum { DEFAULT, VERBOSE, SILENCE_I_KNOW_ITS_NOT_SAFE };

    fn fromEnvironment(c: *const console.Console, environment: *const std.process.Environ.Map) error{Reported}!Policy {
        var p: Policy = .{};
        const required = environment.get("AGE_PQC_REQUIRED") orelse "";
        if (required.len > 0) p.required = std.meta.stringToEnum(Required, required) orelse
            return c.failHint("invalid AGE_PQC_REQUIRED value {f}", .{quoted(required)}, &.{"the valid values are YES, ALLOW_ONLY_DECRYPT, and ALLOW_INSECURE"});
        const warnings = environment.get("AGE_PQC_WARNINGS") orelse "";
        if (warnings.len > 0) {
            p.warnings = std.meta.stringToEnum(Warnings, warnings) orelse .DEFAULT;
            if (p.warnings == .DEFAULT) return c.failHint("invalid AGE_PQC_WARNINGS value {f}", .{quoted(warnings)}, &.{"the valid values are VERBOSE and SILENCE_I_KNOW_ITS_NOT_SAFE"});
        }
        return p;
    }

    fn warn(p: Policy, c: *const console.Console, classic: []const []const u8) void {
        if (classic.len == 0 or p.warnings == .SILENCE_I_KNOW_ITS_NOT_SAFE) return;
        c.warning("the encrypted file could be decrypted by a future quantum computer, see https://age-encryption.org/pq-warning", .{});
        if (p.warnings == .VERBOSE) for (classic) |name| c.hint("    {s}", .{name});
    }
};

fn printable(text: []const u8) bool {
    var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
    while (it.nextCodepoint()) |c| switch (c) {
        '\n', '\r', '\t' => {},
        0...8, 11, 12, 14...31, 127...159 => return false,
        else => {},
    };
    return true;
}

test printable {
    const t = std.testing;
    try t.expect(printable("text\r\n\tü €"));
    for ([_][]const u8{ "\x1b[2J", "\x00", "\xff", "\u{9b}2J", "\x7f" }) |bad| try t.expect(!printable(bad));
}

test {
    _ = keys;
}
