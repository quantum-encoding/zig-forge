//! zdircolors - commands that set LS_COLORS, as GNU dircolors prints them.

const std = @import("std");
const core = @import("core");

pub const std_options = core.std_options;

const help =
    \\Usage: zdircolors [OPTION]... [FILE]
    \\Print commands that set the LS_COLORS environment variable, from the colours in
    \\FILE, or from built-in ones.
    \\
    \\  -b, --sh, --bourne-shell  commands for the Bourne shell
    \\  -c, --csh, --c-shell      commands for the C shell
    \\  -p, --print-database      print the built-in colours, in the form of a FILE
    \\      --print-ls-colors     print the colours, each shown in itself
    \\      --help                display this help and exit
    \\      --version             output version information and exit
    \\
    \\Without -b or -c the SHELL environment variable decides.
    \\
;

/// The colours of GNU coreutils 9.7 and 9.10.
const default_database =
    \\# Configuration file for zdircolors, a utility to help you set the
    \\# LS_COLORS environment variable used by GNU ls with the --color option.
    \\# The keywords COLOR, OPTIONS, and EIGHTBIT are recognized but ignored.
    \\# Global config options can be specified before TERM or COLORTERM entries.
    \\
    \\# Below, there should be one TERM entry for each termtype that is colorizable
    \\COLORTERM ?*
    \\TERM Eterm
    \\TERM ansi
    \\TERM *color*
    \\TERM con[0-9]*x[0-9]*
    \\TERM cons25
    \\TERM console
    \\TERM cygwin
    \\TERM *direct*
    \\TERM dtterm
    \\TERM gnome
    \\TERM hurd
    \\TERM jfbterm
    \\TERM konsole
    \\TERM kterm
    \\TERM linux
    \\TERM linux-c
    \\TERM mlterm
    \\TERM putty
    \\TERM rxvt*
    \\TERM screen*
    \\TERM st
    \\TERM terminator
    \\TERM tmux*
    \\TERM vt100
    \\TERM vt220
    \\TERM xterm*
    \\
    \\# Below are the color init strings for the basic file types.
    \\RESET 0
    \\DIR 01;34
    \\LINK 01;36
    \\MULTIHARDLINK 00
    \\FIFO 40;33
    \\SOCK 01;35
    \\DOOR 01;35
    \\BLK 40;33;01
    \\CHR 40;33;01
    \\ORPHAN 40;31;01
    \\MISSING 00
    \\SETUID 37;41
    \\SETGID 30;43
    \\CAPABILITY 00
    \\STICKY_OTHER_WRITABLE 30;42
    \\OTHER_WRITABLE 34;42
    \\STICKY 37;44
    \\EXEC 01;32
    \\
    \\# List any file extensions like '.gz' or '.tar' that you would like ls
    \\# to color below. Put the extension, a space, and the color init string.
    \\# Archives or compressed (bright red)
    \\.7z 01;31
    \\.ace 01;31
    \\.alz 01;31
    \\.apk 01;31
    \\.arc 01;31
    \\.arj 01;31
    \\.bz 01;31
    \\.bz2 01;31
    \\.cab 01;31
    \\.cpio 01;31
    \\.crate 01;31
    \\.deb 01;31
    \\.drpm 01;31
    \\.dwm 01;31
    \\.dz 01;31
    \\.ear 01;31
    \\.egg 01;31
    \\.esd 01;31
    \\.gz 01;31
    \\.jar 01;31
    \\.lha 01;31
    \\.lrz 01;31
    \\.lz 01;31
    \\.lz4 01;31
    \\.lzh 01;31
    \\.lzma 01;31
    \\.lzo 01;31
    \\.pyz 01;31
    \\.rar 01;31
    \\.rpm 01;31
    \\.rz 01;31
    \\.sar 01;31
    \\.swm 01;31
    \\.t7z 01;31
    \\.tar 01;31
    \\.taz 01;31
    \\.tbz 01;31
    \\.tbz2 01;31
    \\.tgz 01;31
    \\.tlz 01;31
    \\.txz 01;31
    \\.tz 01;31
    \\.tzo 01;31
    \\.tzst 01;31
    \\.udeb 01;31
    \\.war 01;31
    \\.whl 01;31
    \\.wim 01;31
    \\.xz 01;31
    \\.z 01;31
    \\.zip 01;31
    \\.zoo 01;31
    \\.zst 01;31
    \\
    \\# Image formats (bright magenta)
    \\.avif 01;35
    \\.jpg 01;35
    \\.jpeg 01;35
    \\.jxl 01;35
    \\.mjpg 01;35
    \\.mjpeg 01;35
    \\.gif 01;35
    \\.bmp 01;35
    \\.pbm 01;35
    \\.pgm 01;35
    \\.ppm 01;35
    \\.tga 01;35
    \\.xbm 01;35
    \\.xpm 01;35
    \\.tif 01;35
    \\.tiff 01;35
    \\.png 01;35
    \\.svg 01;35
    \\.svgz 01;35
    \\.mng 01;35
    \\.pcx 01;35
    \\.mov 01;35
    \\.mpg 01;35
    \\.mpeg 01;35
    \\.m2v 01;35
    \\.mkv 01;35
    \\.webm 01;35
    \\.webp 01;35
    \\.ogm 01;35
    \\.mp4 01;35
    \\.m4v 01;35
    \\.mp4v 01;35
    \\.vob 01;35
    \\.qt 01;35
    \\.nuv 01;35
    \\.wmv 01;35
    \\.asf 01;35
    \\.rm 01;35
    \\.rmvb 01;35
    \\.flc 01;35
    \\.avi 01;35
    \\.fli 01;35
    \\.flv 01;35
    \\.gl 01;35
    \\.dl 01;35
    \\.xcf 01;35
    \\.xwd 01;35
    \\.yuv 01;35
    \\.cgm 01;35
    \\.emf 01;35
    \\.ogv 01;35
    \\.ogx 01;35
    \\
    \\# Audio formats (cyan)
    \\.aac 00;36
    \\.au 00;36
    \\.flac 00;36
    \\.m4a 00;36
    \\.mid 00;36
    \\.midi 00;36
    \\.mka 00;36
    \\.mp3 00;36
    \\.mpc 00;36
    \\.ogg 00;36
    \\.ra 00;36
    \\.wav 00;36
    \\.oga 00;36
    \\.opus 00;36
    \\.spx 00;36
    \\.xspf 00;36
    \\
    \\# Backup and temporary files (bright black / gray)
    \\*~ 00;90
    \\*# 00;90
    \\.bak 00;90
    \\.crdownload 00;90
    \\.dpkg-dist 00;90
    \\.dpkg-new 00;90
    \\.dpkg-old 00;90
    \\.dpkg-tmp 00;90
    \\.old 00;90
    \\.orig 00;90
    \\.part 00;90
    \\.rej 00;90
    \\.rpmnew 00;90
    \\.rpmorig 00;90
    \\.rpmsave 00;90
    \\.swp 00;90
    \\.tmp 00;90
    \\.ucf-dist 00;90
    \\.ucf-new 00;90
    \\.ucf-old 00;90
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zdircolors", help, run);
}

const O = enum { sh, csh, database, colors, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .sh, .s = 'b', .l = "sh" },
    .{ .id = .sh, .l = "bourne-shell" },
    .{ .id = .csh, .s = 'c', .l = "csh" },
    .{ .id = .csh, .l = "c-shell" },
    .{ .id = .database, .s = 'p', .l = "print-database" },
    .{ .id = .colors, .l = "print-ls-colors" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

var csh: ?bool = null;
var show = false;
var result: std.ArrayListUnmanaged(u8) = .empty;

fn run(args: []const []const u8) u8 {
    var database = false;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .sh => csh = false,
        .csh => csh = true,
        .database => database = true,
        .colors => show = true,
        .help => core.help(),
        .version => core.version(),
    };
    const files = p.operands.items;
    if ((database or show) and csh != null)
        core.usageErr(1, "the options to output non shell syntax,\nand to select a shell syntax are mutually exclusive", .{});
    if (database and show)
        core.usageErr(1, "options --print-database and --print-ls-colors are mutually exclusive", .{});
    if (files.len > @intFromBool(!database)) {
        core.warn("extra operand {f}", .{core.q(files[@intFromBool(!database)])});
        if (database) core.errOut().write("file operands cannot be combined with --print-database (-p)\n");
        core.usage(1);
    }
    if (database) {
        core.out.write(default_database);
        return 0;
    }
    if (csh == null and !show) {
        const shell = core.getenv("SHELL") orelse "";
        if (shell.len == 0) core.die(1, "no SHELL environment variable, and no shell type option given", .{});
        const base = if (std.mem.lastIndexOfScalar(u8, shell, '/')) |k| shell[k + 1 ..] else shell;
        csh = std.mem.eql(u8, base, "csh") or std.mem.eql(u8, base, "tcsh");
    }
    const ok = if (files.len == 0) parse(default_database, "<internal>") else ok: {
        const stdin = std.mem.eql(u8, files[0], "-");
        const text = (if (stdin) core.input.readAll(0) else core.input.readFile(files[0])) catch |e| {
            core.fail(e, "{f}", .{core.qf(files[0])});
            return 1;
        };
        break :ok parse(text, files[0]);
    };
    if (!ok) return 1;
    if (show) {
        core.out.write(result.items);
    } else if (csh.?) {
        core.out.print("setenv LS_COLORS '{s}'\n", .{result.items});
    } else core.out.print("LS_COLORS='{s}';\nexport LS_COLORS\n", .{result.items});
    return 0;
}

const Code = struct { []const u8, []const u8 };
const codes = [_]Code{
    .{ "NORMAL", "no" }, .{ "NORM", "no" }, .{ "FILE", "fi" }, .{ "RESET", "rs" }, .{ "DIR", "di" }, .{ "LNK", "ln" }, .{ "LINK", "ln" },
    .{ "SYMLINK", "ln" }, .{ "ORPHAN", "or" }, .{ "MISSING", "mi" }, .{ "FIFO", "pi" }, .{ "PIPE", "pi" }, .{ "SOCK", "so" }, .{ "BLK", "bd" },
    .{ "BLOCK", "bd" }, .{ "CHR", "cd" }, .{ "CHAR", "cd" }, .{ "DOOR", "do" }, .{ "EXEC", "ex" }, .{ "LEFT", "lc" }, .{ "LEFTCODE", "lc" },
    .{ "RIGHT", "rc" }, .{ "RIGHTCODE", "rc" }, .{ "END", "ec" }, .{ "ENDCODE", "ec" }, .{ "SUID", "su" }, .{ "SETUID", "su" }, .{ "SGID", "sg" },
    .{ "SETGID", "sg" }, .{ "STICKY", "st" }, .{ "OTHER_WRITABLE", "ow" }, .{ "OWR", "ow" }, .{ "STICKY_OTHER_WRITABLE", "tw" }, .{ "OWT", "tw" },
    .{ "CAPABILITY", "ca" }, .{ "MULTIHARDLINK", "mh" }, .{ "CLRTOEOL", "cl" },
};

/// Turn a colour file into the value of LS_COLORS. TERM and COLORTERM lines say for
/// which terminals the lines that follow them hold. False if any line is wrong.
fn parse(text: []const u8, name: []const u8) bool {
    const term = env("TERM");
    const colorterm = env("COLORTERM");
    // Terminal lines that follow each other belong together: any of them will do. The
    // first definition after them closes the block.
    var state: enum { global, no, matched, defining } = .global;
    var ok = true;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        n += 1;
        const line = std.mem.trimStart(u8, raw, " \t\r\x0b\x0c");
        if (line.len == 0 or line[0] == '#') continue;
        const e = std.mem.indexOfAny(u8, line, " \t\r\x0b\x0c") orelse line.len;
        const key = line[0..e];
        var arg = std.mem.trimStart(u8, line[e..], " \t\r\x0b\x0c");
        if (std.mem.indexOfScalar(u8, arg, '#')) |k| arg = arg[0..k];
        arg = std.mem.trimEnd(u8, arg, " \t\r\x0b\x0c");
        if (arg.len == 0) {
            core.warn("{f}:{d}: invalid line;  missing second token", .{ core.qf(name), n });
            ok = false;
            continue;
        }
        if (is(key, "TERM") or is(key, "COLORTERM")) {
            if (state != .matched) state = if (core.glob.match(arg, if (is(key, "TERM")) term else colorterm, .{})) .matched else .no;
            continue;
        }
        if (state == .matched) state = .defining;
        if (state == .no) continue;
        if (key[0] == '.') {
            add("*", key, arg);
        } else if (key[0] == '*') {
            add("", key, arg);
        } else if (is(key, "OPTIONS") or is(key, "COLOR") or is(key, "EIGHTBIT")) {
            // Kept for old files.
        } else if (for (codes) |c| {
            if (is(key, c[0])) break c[1];
        } else null) |code| {
            add("", code, arg);
        } else if (state != .global) {
            core.warn("{f}:{d}: unrecognized keyword {s}", .{ core.qf(name), n, key });
            ok = false;
        }
    }
    return ok;
}

fn env(name: []const u8) []const u8 {
    const v = core.getenv(name) orelse "";
    return if (v.len > 0) v else if (std.mem.eql(u8, name, "TERM")) "none" else "";
}

fn is(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn put(s: []const u8) void {
    result.appendSlice(core.arena, s) catch core.oom();
}

fn add(before: []const u8, key: []const u8, color: []const u8) void {
    if (show) {
        put("\x1b[");
        put(color);
        put("m");
        put(before);
        put(key);
        put("\t");
        put(color);
        put("\x1b[0m\n");
        return;
    }
    put(before);
    quoted(key);
    put("=");
    quoted(color);
    put(":");
}

/// Text inside the single quotes of a shell command, where it also must not end the
/// entry of LS_COLORS that it is in.
fn quoted(s: []const u8) void {
    var plain = true;
    for (s) |c| {
        switch (c) {
            '\'' => {
                put("'\\'");
                plain = true;
            },
            '\\', '^' => plain = !plain,
            ':', '=' => {
                if (plain) put("\\");
                plain = true;
            },
            else => plain = true,
        }
        put(&.{c});
    }
}
