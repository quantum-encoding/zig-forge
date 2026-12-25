//! zless - look through files and pipes of any size on a terminal, as less does.

const std = @import("std");
const core = @import("core");
const pager = @import("zless");
const sys = core.sys;
const out = core.out;
const host = core.digest.host;
const gpa = std.heap.page_allocator;

pub const std_options = core.std_options;

const help =
    \\Usage: zless [OPTION]... [FILE]...
    \\Show each FILE on the terminal, a screen at a time, forwards and backwards.
    \\
    \\Without FILE, or if FILE is -, read standard input. When the output does not go to a
    \\terminal, everything is copied as it is. zless never runs another program.
    \\
    \\  -N, --LINE-NUMBERS        number the lines
    \\  -S, --chop-long-lines     cut long lines instead of folding them
    \\  -R, --RAW-CONTROL-CHARS   let sequences through that only set colors
    \\  -i, --ignore-case         ignore case in patterns without capitals
    \\  -I, --IGNORE-CASE         ignore case in all patterns
    \\  -s, --squeeze-blank-lines  show several empty lines as one
    \\  -x, --tabs=NUM            tab stops every NUM columns (default 8)
    \\  -p, --pattern=PATTERN     start at the first line that matches PATTERN
    \\  -G, --HILITE-SEARCH       do not mark what a search found
    \\  -F, --quit-if-one-screen  end at once if everything fits on the screen
    \\  -e, --quit-at-eof         end when going on at the end for the second time
    \\  -E, --QUIT-AT-EOF         end on reaching the end
    \\  -K, --quit-on-intr        end on an interrupt
    \\  -X, --no-init             do not switch to the terminal's other screen
    \\  -m, --long-prompt         show how far the text is read
    \\  -M, --LONG-PROMPT         show lines and percent as well
    \\  -f, --force               do not ask before showing a binary file
    \\  -~, --tilde               do not show ~ for lines after the end
    \\  -n, --line-numbers        never count lines, which can take long
    \\  -c -q -Q -L               accepted and ignored
    \\  +KEYS                     type KEYS for each file: +G, +F, +/PATTERN; +NUM for a line
    \\      --help                display this help and exit
    \\  -V, --version             output version information and exit
    \\
    \\Options are also taken from the environment variable LESS.
    \\
    \\Keys, some with a number N typed before them; with * it becomes the usual one:
    \\
    \\  space f ^F PgDn   N rows forward [a screen]      b ^B PgUp   back
    \\  j e return down   N rows forward [1]             k y up      back
    \\  d ^D              N rows forward [half]*         u ^U        back
    \\  z                 N rows forward [a screen]*     w           back
    \\  J                 as j, also past the end
    \\  g < Home          to line N [1]                  G > End     to line N [the end]
    \\  p %               N percent into the text
    \\  right left        N columns to the side [half a screen]*
    \\  /PATTERN ?PATTERN  to the Nth line that matches, forward or backward;
    \\                      ! before the pattern: that does not match; ^R: plain text
    \\  n N               again, and in the other direction
    \\  ESC-u             marks of the last search off or on
    \\  mLETTER 'LETTER   remember the place, go back there; '' to before the last jump
    \\  F                 wait at the end for more, until ^C
    \\  = ^G              name, lines and bytes
    \\  -N -S -R -i -I -s  change that option
    \\  :n :p :x          Nth next, Nth previous, Nth file [1]
    \\  r ^L              draw the screen again             R           and read the file again
    \\  q :q ZZ           quit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zless", help, run);
}

const O = enum { numbers, no_numbers, chop, colour, smart, ignore, squeeze, tabs, pattern, no_highlight, highlight, one_screen, at_eof, at_first_eof, on_intr, no_init, medium, long, force, tilde, ignored, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .numbers, .s = 'N', .l = "LINE-NUMBERS" },
    .{ .id = .no_numbers, .s = 'n', .l = "line-numbers" },
    .{ .id = .chop, .s = 'S', .l = "chop-long-lines" },
    .{ .id = .colour, .s = 'R', .l = "RAW-CONTROL-CHARS" },
    // The safe half of what less does with it.
    .{ .id = .colour, .s = 'r', .l = "raw-control-chars" },
    .{ .id = .smart, .s = 'i', .l = "ignore-case" },
    .{ .id = .ignore, .s = 'I', .l = "IGNORE-CASE" },
    .{ .id = .squeeze, .s = 's', .l = "squeeze-blank-lines" },
    .{ .id = .tabs, .s = 'x', .l = "tabs", .arg = .required },
    .{ .id = .pattern, .s = 'p', .l = "pattern", .arg = .required },
    .{ .id = .no_highlight, .s = 'G', .l = "HILITE-SEARCH" },
    .{ .id = .highlight, .s = 'g', .l = "hilite-search" },
    .{ .id = .one_screen, .s = 'F', .l = "quit-if-one-screen" },
    .{ .id = .at_eof, .s = 'e', .l = "quit-at-eof" },
    .{ .id = .at_first_eof, .s = 'E', .l = "QUIT-AT-EOF" },
    .{ .id = .on_intr, .s = 'K', .l = "quit-on-intr" },
    .{ .id = .no_init, .s = 'X', .l = "no-init" },
    .{ .id = .medium, .s = 'm', .l = "long-prompt" },
    .{ .id = .long, .s = 'M', .l = "LONG-PROMPT" },
    .{ .id = .force, .s = 'f', .l = "force" },
    .{ .id = .tilde, .s = '~', .l = "tilde" },
    .{ .id = .ignored, .s = 'c', .l = "clear-screen" },
    .{ .id = .ignored, .s = 'q', .l = "quiet" },
    .{ .id = .ignored, .s = 'Q', .l = "QUIET" },
    .{ .id = .ignored, .s = 'L', .l = "no-lessopen" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .s = 'V', .l = "version" },
};

// ── Settings ────────────────────────────────────────────────────────────────

var set: pager.Settings = .{ .columns = columns };
var squeeze = false;
var one_screen = false;
var quit_at_end: enum { no, second, first } = .no;
var quit_on_intr = false;
var other_screen = true;
var force = false;
/// Typed for each file when it is opened.
var first_keys: std.ArrayListUnmanaged([]const u8) = .empty;

fn columns(c: u21) i8 {
    if (c < 0x20 or (c >= 0x7f and c < 0xa0)) return -1;
    // Neither characters nor meant for exchange.
    if ((c >= 0xfdd0 and c <= 0xfdef) or c & 0xfffe == 0xfffe or (c >= 0xe000 and c <= 0xf8ff)) return -1;
    return core.text.width.of(c);
}

fn take(p: *P) void {
    while (p.next()) |o| switch (o.id) {
        .numbers => set.numbers = true,
        .no_numbers => {
            set.numbers = false;
            set.count = false;
        },
        .chop => set.chop = true,
        .colour => set.colour = true,
        .smart => set.case = .smart,
        .ignore => set.case = .ignore,
        .squeeze => squeeze = true,
        .tabs => {
            const n = std.fmt.parseInt(usize, o.value.?, 10) catch 0;
            if (n == 0 or n > 1000) core.die(1, "invalid number of columns {f}", .{core.q(o.value.?)});
            set.tab = n;
        },
        .pattern => first_keys.append(core.arena, std.mem.concat(core.arena, u8, &.{ "/", o.value.? }) catch core.oom()) catch core.oom(),
        .no_highlight => set.highlight = false,
        .highlight => set.highlight = true,
        .one_screen => one_screen = true,
        .at_eof => quit_at_end = .second,
        .at_first_eof => quit_at_end = .first,
        .on_intr => quit_on_intr = true,
        .no_init => other_screen = false,
        .medium => set.prompt = .medium,
        .long => set.prompt = .long,
        .force => force = true,
        .tilde => set.tildes = false,
        .ignored => {},
        .help => core.help(),
        .version => core.version(),
    };
}

fn run(args: []const []const u8) u8 {
    if (core.getenv("LESS")) |s| fromEnvironment(s);
    var rest: std.ArrayListUnmanaged([]const u8) = .empty;
    var only_files = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--")) only_files = true;
        if (!only_files and a.len > 1 and a[0] == '+') {
            first_keys.append(core.arena, a[1..]) catch core.oom();
        } else rest.append(core.arena, a) catch core.oom();
    }
    var p: P = .init(rest.items, &options);
    take(&p);
    files = p.operands.items;
    if (files.len == 0) {
        if (sys.isatty(0)) core.usageErr(1, "missing filename", .{});
        files = &.{"-"};
    }
    const term = core.getenv("TERM") orelse "dumb";
    if (!sys.isatty(1) or term.len == 0 or std.mem.eql(u8, term, "dumb")) return copyAll();
    return show();
}

/// Options in LESS, with or without their dashes. Those that less has and zless has not
/// are passed over: the variable is there for both.
fn fromEnvironment(s: []const u8) void {
    var it = std.mem.tokenizeAny(u8, s, " \t$");
    while (it.next()) |word| {
        if (word[0] == '+') {
            first_keys.append(core.arena, word[1..]) catch core.oom();
            continue;
        }
        if (std.mem.startsWith(u8, word, "--")) {
            const name = word[2 .. std.mem.indexOfScalar(u8, word, '=') orelse word.len];
            for (options) |o| if (name.len > 0 and std.mem.eql(u8, o.l, name)) {
                if ((o.arg == .required) != (std.mem.indexOfScalar(u8, word, '=') != null)) continue;
                var p: P = .init(core.arena.dupe([]const u8, &.{word}) catch core.oom(), &options);
                take(&p);
            };
            continue;
        }
        const letters = std.mem.trimStart(u8, word, "-");
        for (letters, 0..) |c, i| {
            const o = for (options) |o| {
                if (o.s == c) break o;
            } else {
                // One that takes a value takes the rest of the word.
                if (std.mem.indexOfScalar(u8, "bhjkoOPtTuyzD\"#", c) != null) break;
                continue;
            };
            const word_left = if (o.arg == .required) letters[i..] else letters[i .. i + 1];
            if (o.arg == .required and word_left.len < 2) break;
            const text = std.mem.concat(core.arena, u8, &.{ "-", word_left }) catch core.oom();
            var p: P = .init(core.arena.dupe([]const u8, &.{text}) catch core.oom(), &options);
            take(&p);
            if (o.arg == .required) break;
        }
    }
}

/// No terminal to show things on: do as cat does.
fn copyAll() u8 {
    var status: u8 = 0;
    const buf = core.alloc(u8, 1 << 16);
    for (files) |name| {
        const input = std.mem.eql(u8, name, "-");
        const fd = if (input) 0 else sys.open(name, .{}) catch |e| {
            core.fail(e, "{f}", .{core.qf(name)});
            status = 1;
            continue;
        };
        defer if (!input) sys.close(fd);
        while (!out.failed()) {
            const n = sys.read(fd, buf) catch |e| {
                core.fail(e, "{f}", .{core.qf(name)});
                status = 1;
                break;
            };
            if (n == 0) break;
            out.write(buf[0..n]);
            if (!input) continue;
            out.flush();
        }
    }
    return status;
}

// ── Where the text comes from ───────────────────────────────────────────────

/// A file, or a pipe with what was read of it kept in a file without a name, so that
/// memory does not grow and one can go back.
const Input = struct {
    /// The file, or the copy of what came through the pipe.
    fd: sys.fd_t,
    pipe: ?sys.fd_t = null,
    have: u64 = 0,
    ended: bool = false,

    fn source(s: *Input) pager.Source {
        return .{ .ctx = s, .read = read, .size = size };
    }

    fn size(ctx: *anyopaque) ?u64 {
        const s: *Input = @ptrCast(@alignCast(ctx));
        if (s.pipe != null) return if (s.ended) s.have else null;
        return (sys.fstat(s.fd) catch return s.have).size;
    }

    fn read(ctx: *anyopaque, offset: u64, buf: []u8, need: usize) pager.Error!usize {
        const s: *Input = @ptrCast(@alignCast(ctx));
        if (s.pipe != null) while (!s.ended and s.have < offset + need) try s.pull(null);
        const at = std.math.cast(i64, offset) orelse return 0;
        _ = sys.seek(s.fd, at, .set) catch return error.ReadFailed;
        return sys.readFull(s.fd, buf) catch error.ReadFailed;
    }

    /// Take what the pipe has. Waits so many milliseconds, or until something comes or
    /// the user interrupts.
    fn pull(s: *Input, wait: ?u32) pager.Error!void {
        const pipe = s.pipe.?;
        while (true) {
            if (interrupted) {
                interrupted = false;
                return error.Interrupted;
            }
            var fds = [_]sys.Poll{.{ .fd = pipe, .want = .{ .in = true } }};
            const n = sys.poll(&fds, wait orelse 250) catch 0;
            if (n > 0) break;
            if (wait != null) return;
        }
        var buf: [1 << 16]u8 = undefined;
        const n = sys.read(pipe, &buf) catch return error.ReadFailed;
        if (n == 0) {
            s.ended = true;
            return;
        }
        _ = sys.seek(s.fd, @intCast(s.have), .set) catch return error.ReadFailed;
        sys.writeAll(s.fd, buf[0..n]) catch return error.ReadFailed;
        s.have += n;
    }
};

var files: []const []const u8 = &.{};
/// Standard input can be read once only, so it stays open.
var standard: ?*Input = null;

const Opened = union(enum) { input: *Input, wrong: []const u8 };

fn open(name: []const u8) Opened {
    const text = struct {
        fn f(comptime fmt: []const u8, args: anytype) Opened {
            return .{ .wrong = std.fmt.allocPrint(core.arena, fmt, args) catch core.oom() };
        }
    }.f;
    const input = std.mem.eql(u8, name, "-");
    if (input) if (standard) |s| return .{ .input = s };
    const fd = if (input) 0 else sys.open(name, .{ .noctty = true }) catch |e|
        return text("{f}: {s}", .{ core.qf(name), core.errno.message(e) });
    const st = sys.fstat(fd) catch |e| return text("{f}: {s}", .{ core.qf(name), core.errno.message(e) });
    if (st.isDir()) {
        if (!input) sys.close(fd);
        return text("{f} is a directory", .{core.qf(name)});
    }
    const s = &(core.arena.alloc(Input, 1) catch core.oom())[0];
    // Files that say they are empty, as in /proc, are read like a pipe.
    if (st.isReg() and st.size > 0) {
        s.* = .{ .fd = fd };
    } else {
        const copy = core.text.tempFile() catch |e| return text("cannot keep what is read: {s}", .{core.errno.message(e)});
        s.* = .{ .fd = copy, .pipe = fd };
    }
    if (input) standard = s;
    return .{ .input = s };
}

// ── Patterns ────────────────────────────────────────────────────────────────

const Compiled = struct { regex: core.regex.Regex, arena: std.heap.ArenaAllocator };
var compiled: ?*Compiled = null;

fn compile(_: *anyopaque, pattern: []const u8, literal: bool, ignore_case: bool) CompileResult {
    const c = gpa.create(Compiled) catch core.oom();
    c.arena = .init(gpa);
    const a = c.arena.allocator();
    c.regex = core.regex.Regex.compile(a, a.dupe(u8, pattern) catch core.oom(), .{
        .syntax = if (literal) .fixed else .extended,
        .icase = ignore_case,
        .utf8 = core.utf8,
    }) catch |e| {
        c.arena.deinit();
        gpa.destroy(c);
        return .{ .wrong = core.regex.message(e) };
    };
    if (compiled) |old| {
        old.arena.deinit();
        gpa.destroy(old);
    }
    compiled = c;
    return .{ .matcher = .{ .ctx = c, .find = find } };
}
const CompileResult = @typeInfo(@typeInfo(@FieldType(pager.Host, "compile")).pointer.child).@"fn".return_type.?;

fn find(ctx: *anyopaque, text: []const u8, from: usize) ?pager.Span {
    const c: *Compiled = @ptrCast(@alignCast(ctx));
    var caps: [1]?core.regex.Span = undefined;
    if (!c.regex.search(text, from, &caps)) return null;
    return .{ .start = caps[0].?.start, .end = caps[0].?.end };
}

fn stop(_: *anyopaque) bool {
    if (!interrupted) return false;
    interrupted = false;
    return true;
}

// ── The screen ──────────────────────────────────────────────────────────────

const Kept = struct { pad: usize, top: @FieldType(pager.View, "top"), marks: @FieldType(pager.View, "marks") };
var nothing: u8 = 0;

fn show() u8 {
    set.utf8 = core.utf8;
    if (!terminalStart()) return copyAll();
    defer terminalEnd();
    var kept = core.alloc(?Kept, files.len);
    @memset(kept, null);

    var index: usize = 0;
    var doc: pager.Doc = undefined;
    var input: *Input = undefined;
    var view: ?pager.View = null;
    var direction: enum { up, down } = .up;
    var shown_any = false;
    var index_changed = false;
    while (true) {
        // Open the file, or the next one that can be opened.
        const next_input = while (true) {
            switch (open(files[index])) {
                .input => |s| if (view != null or force or !looksBinary(s) or agree(files[index])) break s,
                .wrong => |why| {
                    leaveScreen();
                    core.warn("{s}", .{why});
                },
            }
            if (direction == .up) {
                if (index + 1 == files.len) return if (shown_any) 0 else 1;
                index += 1;
            } else {
                if (index == 0) return if (shown_any) 0 else 1;
                index -= 1;
            }
        };
        shown_any = true;
        input = next_input;
        doc = .init(gpa, input.source());
        doc.squeeze = squeeze;
        const size = look();
        if (view) |*v| {
            v.d = &doc;
            v.forget();
            v.marks = @splat(null);
            v.before = null;
            v.message.clearRetainingCapacity();
        } else view = .init(gpa, &doc, .{ .ctx = &nothing, .compile = compile, .stop = stop }, set);
        const v = &view.?;
        v.height = size[0];
        v.width = size[1];
        v.name = if (std.mem.eql(u8, files[index], "-")) "" else files[index];
        v.file = index + 1;
        v.files = files.len;
        v.next_name = if (index + 1 < files.len) files[index + 1] else null;
        v.fresh = true;
        v.shift = 0;
        openView(v);
        if (index_changed) v.toHead();
        index_changed = true;
        if (kept[index]) |k| {
            v.top = k.top;
            v.marks = k.marks;
            v.pad = @min(k.pad, v.height - 1);
        }
        if (one_screen and files.len == 1 and first_keys.items.len == 0 and (v.atEnd() catch false)) {
            v.top = .{ .line = 0, .row = 0 };
            v.dump(&out.w) catch {};
            return 0;
        }
        enterScreen();
        var action: pager.Action = .none;
        for (first_keys.items) |keys| {
            const at_once = keys.len > 0 and std.ascii.isDigit(keys[keys.len - 1]);
            const line = keys.len > 0 and (keys[0] == '/' or keys[0] == '?');
            for (keys) |c| action = press(v, c);
            if (at_once and !line) action = press(v, 'g') else if (line) action = press(v, '\r');
        }
        while (true) {
            switch (action) {
                .none => {},
                .quit => return 0,
                .follow => follow(v, input),
                .repaint => openAgain(v),
                .go_file => |g| {
                    var to_none = false;
                    const to: ?usize = switch (g.by) {
                        .next => if (index + g.count < files.len) index + g.count else null,
                        .previous => if (g.count <= index) index - g.count else null,
                        .number => if (g.count >= 1 and g.count <= files.len) g.count - 1 else null,
                    };
                    if (to) |t| if (t == index) {
                        // Already there.
                        to_none = true;
                    } else {
                        kept[index] = .{ .pad = if (v.pad_blank) 0 else v.pad, .top = v.top, .marks = v.marks };
                        direction = if (t < index) .down else .up;
                        index = t;
                        doc.deinit();
                        if (input != standard) {
                            sys.close(input.fd);
                            if (input.pipe) |p| sys.close(p);
                        }
                        break;
                    };
                    if (!to_none) v.say("{s}", .{switch (g.by) {
                        .next => "No next file",
                        .previous => "No previous file",
                        .number => "No such file",
                    }}) catch core.oom();
                },
            }
            draw(v);
            const was_end = quit_at_end != .no and (v.atEnd() catch false);
            const c = getKey(v) orelse return 0;
            if (quit_on_intr and c == 3) return 0;
            action = press(v, c);
            if (quit_at_end != .no and action == .none and !v.midway() and (v.atEnd() catch false)) {
                const on = std.mem.indexOfScalar(u8, " fjdez\r\n\x04\x06\x0e\x05\x16", c) != null;
                if (quit_at_end == .first or (was_end and on)) return 0;
            }
        }
    }
}

fn openView(v: *pager.View) void {
    v.open() catch |e| switch (e) {
        error.OutOfMemory => core.oom(),
        error.ReadFailed => v.say("Read error", .{}) catch core.oom(),
        error.Interrupted => {},
    };
}

fn openAgain(v: *pager.View) void {
    // The place may be past the end of a file that got shorter.
    if (v.d.atEnd(v.top.line) catch false) openView(v);
    v.pad = 0;
}

fn press(v: *pager.View, c: u8) pager.Action {
    interrupted = false;
    return v.key(c) catch core.oom();
}

fn draw(v: *pager.View) void {
    v.draw(&out.w) catch |e| switch (e) {
        error.OutOfMemory => core.oom(),
        error.WriteFailed => {},
        // The rows that are missing come with the next key.
        error.ReadFailed, error.Interrupted => v.redraw(),
    };
    out.flush();
}

/// Show the end and wait there for more, until the user interrupts.
fn follow(v: *pager.View, input: *Input) void {
    v.following = true;
    defer v.following = false;
    interrupted = false;
    var size: u64 = std.math.maxInt(u64);
    while (true) {
        if (input.pipe != null and !input.ended) {
            // All there is, but no waiting: the keys have to work.
            for (0..64) |_| {
                const before = input.have;
                input.pull(0) catch break;
                if (input.have == before) break;
            }
        }
        const now = if (input.pipe != null) input.have else (pager.Source.length(input.source()) orelse 0);
        if (now != size) {
            // A file that got shorter was written anew.
            v.d.refresh(now < size and size != std.math.maxInt(u64));
            size = now;
            const saved = input.ended;
            // What has come so far is all there is for now.
            input.ended = true;
            v.forget();
            v.goEnd() catch {};
            draw(v);
            input.ended = saved;
            if (!saved) v.d.refresh(false);
        }
        var fds = [_]sys.Poll{ .{ .fd = tty, .want = .{ .in = true } }, .{ .fd = input.pipe orelse -1, .want = .{ .in = true } } };
        const n = sys.poll(fds[0..if (input.pipe != null and !input.ended) 2 else 1], 200) catch 0;
        if (interrupted) break;
        if (resized) {
            resize(v);
            size = std.math.maxInt(u64) - 1;
        }
        if (n > 0 and @as(u16, @bitCast(fds[0].got)) != 0) {
            var b: [1]u8 = undefined;
            const got = sys.read(tty, &b) catch 0;
            if (got == 0) {
                terminalEnd();
                sys.exit(0);
            }
            // Other keys wait until this ends, as in less.
            if (b[0] == 3 or b[0] == 24 or b[0] == 'q') break;
        }
    }
    interrupted = false;
}

/// Whether the first bytes are more than a few that no text has.
fn looksBinary(s: *Input) bool {
    if (s.pipe != null) return false;
    var buf: [256]u8 = undefined;
    const n = Input.read(s, 0, &buf, 1) catch return false;
    var odd: usize = 0;
    var cells: pager.layout.Cells = .{ .line = buf[0..n], .o = .{ .width = 80, .utf8 = core.utf8, .columns = columns, .colour = set.colour } };
    while (cells.next()) |c| {
        const b = buf[c.at];
        // A character that the end of the buffer cuts is no fault.
        if (c.mark.odd and b != '\n' and b != 12 and b != '\r' and c.at + 4 < n) odd += 1;
    }
    return odd > 5;
}

fn agree(name: []const u8) bool {
    enterScreen();
    const size = look();
    out.print("\x1b[{d};1H\x1b[K\"{f}\" may be a binary file.  See it anyway? ", .{ size[0] + 1, Safe{ .s = name } });
    out.flush();
    const c = getKey(null) orelse return false;
    return c == 'y' or c == 'Y';
}

const Safe = struct {
    s: []const u8,
    pub fn format(x: Safe, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var cells: pager.layout.Cells = .{ .line = x.s, .o = .{ .width = 80, .utf8 = core.utf8, .columns = columns } };
        while (cells.next()) |c| try w.writeAll(if (c.text.len == 0) " " else c.text);
    }
};

// ── The terminal ────────────────────────────────────────────────────────────

/// Where keys come from.
var tty: sys.fd_t = 2;
var before_us: host.Terminal = .{};
var ours: host.Terminal = .{};
var on_screen = false;

// Set by signals, looked at between steps.
var interrupted = false;
var resized = false;
var continued = false;

const icanon: u32 = if (sys.is_linux) 2 else 0x100;
const echo: u32 = 8;
const min_index = if (sys.is_linux) 6 else 16;
const time_index = if (sys.is_linux) 5 else 17;

/// The other screen, and cursor keys that send ESC O.
const enter_text = "\x1b[?1049h\x1b[?1h\x1b=";
const leave_text = "\x1b[?1l\x1b>\x1b[?1049l";

/// Prepare the terminal for single keys. False if there is none to read them from.
fn terminalStart() bool {
    tty = sys.open("/dev/tty", .{ .mode = .rw }) catch 2;
    before_us = host.getTerminal(tty) catch return false;
    ours = before_us;
    ours.local &= ~(icanon | echo);
    ours.cc[min_index] = 1;
    ours.cc[time_index] = 0;
    const sig = core.proc.sig;
    sys.onSignal(sig("INT"), .{ .call = &onInterrupt }) catch {};
    sys.onSignal(sig("QUIT"), .ignore) catch {};
    sys.onSignal(sig("WINCH"), .{ .call = &onResize }) catch {};
    sys.onSignal(sig("TERM"), .{ .call = &onEnd }) catch {};
    sys.onSignal(sig("HUP"), .{ .call = &onEnd }) catch {};
    sys.onSignal(sig("TSTP"), .{ .call = &onStop }) catch {};
    sys.onSignal(sig("CONT"), .{ .call = &onContinue }) catch {};
    host.setTerminal(tty, &ours, true) catch return false;
    core.at_exit = &terminalEnd;
    return true;
}

fn terminalEnd() void {
    leaveScreen();
    host.setTerminal(tty, &before_us, true) catch {};
}

fn enterScreen() void {
    if (on_screen) return;
    on_screen = true;
    if (other_screen) out.write(enter_text);
}

fn leaveScreen() void {
    if (on_screen) {
        if (look()[0] > 0) out.print("\x1b[m\x1b[{d};1H\x1b[K", .{look()[0] + 1});
        if (other_screen) out.write(leave_text);
    }
    on_screen = false;
    out.flush();
}

/// Rows for text and columns.
fn look() [2]usize {
    const s = sys.winsize(1) orelse sys.winsize(tty) orelse return .{ 23, 80 };
    return .{ if (s.rows > 1) s.rows - 1 else 23, if (s.cols > 0) s.cols else 80 };
}

fn resize(v: *pager.View) void {
    resized = false;
    const s = look();
    v.resize(s[0], s[1]) catch |e| if (e == error.OutOfMemory) core.oom();
}

// The handlers use system calls and single stores only.

fn onInterrupt(_: c_int) callconv(.c) void {
    @atomicStore(bool, &interrupted, true, .monotonic);
}

fn onResize(_: c_int) callconv(.c) void {
    @atomicStore(bool, &resized, true, .monotonic);
}

fn restoreNow() void {
    if (on_screen) sys.writeAll(1, if (other_screen) "\x1b[m" ++ leave_text else "\x1b[m\r\x1b[K") catch {};
    host.setTerminal(tty, &before_us, false) catch {};
}

fn onEnd(sig: c_int) callconv(.c) void {
    restoreNow();
    // End by the signal itself, once this returns, so that a waiting program sees it.
    sys.onSignal(@intCast(sig), .default) catch {};
    sys.kill(sys.getpid(), @intCast(sig)) catch sys.exit(@intCast(128 + sig));
}

/// Give the terminal back, then stop as the signal wants once this returns.
fn onStop(sig: c_int) callconv(.c) void {
    restoreNow();
    sys.onSignal(@intCast(sig), .default) catch {};
    sys.kill(sys.getpid(), @intCast(sig)) catch {};
}

fn onContinue(_: c_int) callconv(.c) void {
    sys.onSignal(core.proc.sig("TSTP"), .{ .call = &onStop }) catch {};
    host.setTerminal(tty, &ours, false) catch {};
    if (on_screen and other_screen) sys.writeAll(1, enter_text) catch {};
    @atomicStore(bool, &continued, true, .monotonic);
}

/// The next key, or null when there will be none. An interrupt is ^C.
fn getKey(view: ?*pager.View) ?u8 {
    while (true) {
        if (@atomicLoad(bool, &interrupted, .monotonic)) {
            interrupted = false;
            if (view) |v| {
                if (v.midway() or quit_on_intr) return 3;
            } else return 3;
        }
        if (view) |v| {
            if (@atomicLoad(bool, &resized, .monotonic)) {
                resize(v);
                draw(v);
            }
            if (@atomicLoad(bool, &continued, .monotonic)) {
                continued = false;
                v.redraw();
                draw(v);
            }
        }
        var fds = [_]sys.Poll{.{ .fd = tty, .want = .{ .in = true } }};
        // A signal between the checks and the wait is seen after this time.
        const n = sys.poll(&fds, 500) catch 0;
        if (n == 0) continue;
        var b: [1]u8 = undefined;
        const got = sys.read(tty, &b) catch return null;
        return if (got == 1) b[0] else null;
    }
}
