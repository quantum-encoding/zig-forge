//! The builtin tools (spec 11): read_file, write_file, edit_file, glob,
//! grep, list_dir, outline, todo_write here; run_command in exec.zig, web_page
//! in webpage.zig. Every result has the two
//! views; every error is `{"error": …}`.

const std = @import("std");
const json = @import("json.zig");
const tools = @import("tools.zig");
const os = @import("agent_os");
const ws = @import("workspace.zig");
const permissions = @import("permissions.zig");
const regex = @import("zig_regex");
const exec = @import("exec.zig");
const lens = @import("zig_lens_outline");
const webpage = @import("webpage.zig");
const Transport = @import("transport.zig").Transport;
const Allocator = std.mem.Allocator;
const Value = json.Value;

pub const Context = struct {
    w: ws.Workspace,
    random_ctx: ?*anyopaque = null,
    random: *const fn (?*anyopaque, []u8) void,
    mono_ns: *const fn (?*anyopaque) u64,
    clock_ctx: ?*anyopaque = null,
    /// Reads pages for web_page, which is offered only with it.
    web: ?*Transport = null,
};

fn ctxOf(t: *const tools.Tool) *Context {
    return @ptrCast(@alignCast(t.ctx.?));
}

const load_bound: usize = 4_194_304;

pub const specs = struct {
    pub const read_file =
        \\{"name":"read_file","description":"Read a text file inside the working directory. Returns up to 1500 lines (or your offset/limit window); output past the cap is truncated with a marker saying how to page. Binary files are refused by name rather than dumped, and a directory is refused with list_dir named — this reads files, not folders.","input_schema":{"type":"object","properties":{"path":{"type":"string","description":"file path, relative to the working directory"},"offset":{"type":"integer","minimum":1,"description":"1-based first line"},"limit":{"type":"integer","minimum":1,"description":"line count (default 1500)"}},"required":["path"],"additionalProperties":false}}
    ;
    pub const write_file =
        \\{"name":"write_file","description":"Write (create or fully replace) a text file inside the working directory. Parent directories are created. For a partial change use edit_file — it proves exactly one place changed.","input_schema":{"type":"object","properties":{"path":{"type":"string","description":"file path, relative to the working directory"},"content":{"type":"string"}},"required":["path","content"],"additionalProperties":false}}
    ;
    pub const edit_file =
        \\{"name":"edit_file","description":"Replace an exact string in a file inside the working directory. old_string must match EXACTLY ONCE (including whitespace) unless replace_all is set — zero matches is an error, several without replace_all is an error naming the count. This is the precise alternative to sed: it proves exactly what changed.","input_schema":{"type":"object","properties":{"path":{"type":"string"},"old_string":{"type":"string"},"new_string":{"type":"string"},"replace_all":{"type":"boolean","default":false}},"required":["path","old_string","new_string"],"additionalProperties":false}}
    ;
    pub const glob =
        \\{"name":"glob","description":"Find paths in the working directory matching a glob pattern. Wildcards: * (any chars WITHIN one path segment), ** (any number of path segments, zero included — a/**/b matches a/b), ? (exactly one char). Bracket classes like [ab] are not supported and match literally; matching is case-sensitive. Returns SORTED workdir-relative paths, capped at 500 with a marker when more remain. .git, target, node_modules, and hidden directories are skipped unless the pattern explicitly names them.","input_schema":{"type":"object","properties":{"pattern":{"type":"string","description":"glob pattern, e.g. src/**/*.rs"},"path":{"type":"string","description":"optional directory to search under (default: the working directory root)"}},"required":["pattern"],"additionalProperties":false}}
    ;
    pub const grep =
        \\{"name":"grep","description":"Search file CONTENTS in the working directory for a literal substring, or with regex set for a regular expression (RE2 syntax, matched line by line). Returns path:line: text, capped at 200 matches with a marker when more remain; lines over 500 chars are clipped. Binary files and files over the load bound are skipped; .git, target, node_modules, and hidden directories are skipped unless the path input is rooted there. Case-sensitive unless ignore_case is set.","input_schema":{"type":"object","properties":{"pattern":{"type":"string","description":"literal substring to find"},"regex":{"type":"boolean","default":false,"description":"read pattern as a regular expression, e.g. fn \\w+\\("},"path":{"type":"string","description":"optional file or directory to search (default: the working directory root)"},"ignore_case":{"type":"boolean","default":false}},"required":["pattern"],"additionalProperties":false}}
    ;
    pub const outline =
        \\{"name":"outline","description":"Show what source code declares, without its bodies, each with its first-last line: functions, types, methods, constants. For a file: every declaration with its signature. For a directory: each source file with the names of its public declarations. With name: only where that is declared, with its signature, searched in the file or directory (Type.method narrows it). Use it to find what to read, then read_file with offset and limit for just those lines; use grep to find where a name is USED. Zig, Rust, C, Python, JavaScript, TypeScript, Svelte and Go.","input_schema":{"type":"object","properties":{"path":{"type":"string","description":"file or directory (default: the working directory root)"},"name":{"type":"string","description":"optional name to look up, e.g. parseFile or Parser.next"}},"additionalProperties":false}}
    ;
    pub const todo_write =
        \\{"name":"todo_write","description":"Create or REPLACE the visible task list for multi-step work; update it as steps finish so the user sees where things stand. Every call carries the ENTIRE list, unchanged items included. Keep exactly one task in_progress.","input_schema":{"type":"object","properties":{"todos":{"type":"array","description":"The complete todo list — this call replaces the whole list.","items":{"type":"object","properties":{"content":{"type":"string","description":"One task, phrased as a short actionable step"},"status":{"type":"string","enum":["pending","in_progress","completed"],"description":"pending | in_progress | completed"}},"required":["content","status"],"additionalProperties":false}}},"required":["todos"],"additionalProperties":false}}
    ;
    pub const list_dir =
        \\{"name":"list_dir","description":"List one directory of the working directory: directories first (name/), then files (name (N bytes)), sorted by name, capped at 300 entries per call. When more remain the marker says how many and gives the offset to pass for the next page. Use glob to search deeper than one level.","input_schema":{"type":"object","properties":{"path":{"type":"string","description":"directory to list (default: the working directory root)"},"offset":{"type":"integer","minimum":0,"description":"how many entries to skip — page 2 of a capped listing is offset 300"}},"additionalProperties":false}}
    ;
};

/// Register the v1 builtins in the CLI's order.
pub fn register(registry: *tools.Registry, ar: Allocator, ctx: *Context) !void {
    try registry.add(ar, try exec.tool(ar, ctx));
    const list = [_]struct { []const u8, tools.Class, bool, *const tools.VTable }{
        .{ specs.read_file, .auto, true, &read_vt },
        .{ specs.write_file, .confirm, false, &write_vt },
        .{ specs.edit_file, .confirm, false, &edit_vt },
        .{ specs.glob, .auto, true, &glob_vt },
        .{ specs.grep, .auto, true, &grep_vt },
        .{ specs.list_dir, .auto, true, &list_vt },
        .{ specs.outline, .auto, true, &outline_vt },
        .{ specs.todo_write, .auto, false, &todo_vt },
    };
    for (list) |item| {
        const v = try json.parse(ar, item[0]);
        try registry.add(ar, .{
            .name = json.getStr(v, "name").?,
            .description = json.getStr(v, "description").?,
            .schema = json.get(v, "input_schema").?,
            .class = item[1],
            .parallel_safe = item[2],
            .primary_arg = if (json.get(json.get(json.get(v, "input_schema").?, "properties").?, "path") != null) "path" else null,
            .ctx = ctx,
            .vtable = item[3],
        });
    }
    if (ctx.web) |web| {
        const v = try json.parse(ar, webpage.spec);
        try registry.add(ar, .{
            .name = json.getStr(v, "name").?,
            .description = json.getStr(v, "description").?,
            .schema = json.get(v, "input_schema").?,
            // An address can carry out what the model has read: like a program, it is for a person, a
            // rule or the tier to allow.
            .class = .confirm,
            .primary_arg = "url",
            .ctx = web,
            .vtable = &webpage.vtable,
        });
    }
}

// ------------------------------------------------------------------ helpers

fn errOut(ar: Allocator, comptime fmt: []const u8, args: anytype) !tools.Output {
    return tools.errorOutput(ar, try std.fmt.allocPrint(ar, fmt, args));
}

/// Lines split at `\n` / `\r\n`; a trailing terminator starts no line.
fn splitLines(ar: Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    while (start < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, start, '\n');
        var line = text[start .. nl orelse text.len];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        try out.append(ar, line);
        start = if (nl) |n| n + 1 else text.len;
    }
    return out.toOwnedSlice(ar);
}

fn loadFile(ar: Allocator, real: []const u8) ![]u8 {
    const z = try ar.dupeSentinel(u8, real, 0);
    const fd = try os.openat(os.AT_FDCWD, z, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, 0);
    defer os.close(fd);
    const st = try os.fstat(fd);
    if (st.kind == .dir) return error.ISDIR;
    if (st.kind != .file) return error.NotRegular;
    if (st.size > load_bound) return error.FileTooBig;
    return os.readFd(ar, fd, load_bound);
}

fn sizeOf(real: []const u8, ar: Allocator) u64 {
    const z = ar.dupeSentinel(u8, real, 0) catch return 0;
    const st = os.fstatat(os.AT_FDCWD, z, true) catch return 0;
    return st.size;
}

// ------------------------------------------------------------------ read_file

const read_vt: tools.VTable = .{ .execute = readExec };

fn readExec(t: *const tools.Tool, ex: *const tools.Exec, input: Value) anyerror!tools.Output {
    const c = ctxOf(t);
    const ar = ex.arena;
    const path = json.getStr(input, "path") orelse return tools.errorOutput(ar, "read_file needs a path");
    const offset: u64 = if (json.get(input, "offset")) |o| json.asU64(o) orelse 1 else 1;
    const limit: u64 = if (json.get(input, "limit")) |o| json.asU64(o) orelse 1500 else 1500;
    const real = switch (try ws.resolveRead(ar, &c.w, path)) {
        .ok => |r| r,
        .err => |e| return tools.errorOutput(ar, e),
    };
    const data = loadFile(ar, real) catch |e| return switch (e) {
        error.ISDIR => errOut(ar, "{s} is a directory, not a file — use list_dir to see what is in it", .{path}),
        error.NotRegular => errOut(ar, "{s}: not a regular file", .{path}),
        error.FileTooBig => errOut(ar, "{s}: {d} bytes exceeds the 4194304-byte load bound — use run_command (sed/head/tail) to slice it", .{ path, sizeOf(real, ar) }),
        else => errOut(ar, "{s}: {s}", .{ path, ws.osErr(ar, e) }),
    };
    if (!std.unicode.utf8ValidateSlice(data)) return errOut(ar, "{s} is not valid UTF-8 (a binary?) — use run_command's `file` to identify it", .{path});
    const lines = try splitLines(ar, data);
    var client = json.obj(ar);
    try json.put(&client, ar, "path", .{ .string = path });
    try json.put(&client, ar, "lines", .{ .integer = @intCast(lines.len) });
    try json.put(&client, ar, "offset", .{ .integer = @intCast(offset) });
    if (lines.len == 0 or offset > lines.len) {
        try json.put(&client, ar, "shown", .{ .integer = 0 });
        return .{ .for_model = "", .for_client = .{ .object = client } };
    }
    const first: usize = @intCast(offset - 1);
    const last_wanted: usize = @intCast(@min(lines.len, offset - 1 + limit));
    var body: std.ArrayList(u8) = .empty;
    var budget: usize = 0;
    var shown: usize = 0;
    var notes: std.ArrayList([]const u8) = .empty;
    var i = first;
    while (i < last_wanted) : (i += 1) {
        const n = json.charCount(lines[i]) + 1;
        if (shown > 0 and budget + n > 48_000) break;
        if (shown == 0 and n - 1 > 48_000) {
            try body.appendSlice(ar, json.prefixChars(lines[i], 48_000));
            try notes.append(ar, try std.fmt.allocPrint(ar, "line {d} cut at 48000 chars", .{offset}));
            shown = 1;
            budget = 48_000;
            i += 1;
            break;
        }
        if (shown > 0) try body.append(ar, '\n');
        try body.appendSlice(ar, lines[i]);
        budget += n;
        shown += 1;
    }
    if (notes.items.len == 0 and shown < last_wanted - first) try notes.append(ar, "stopped at 48000 chars — narrow with offset/limit");
    const end = first + shown;
    if (end < lines.len) try notes.append(ar, try std.fmt.allocPrint(ar, "showing lines {d}-{d} of {d} — continue with offset {d}", .{ offset, end, lines.len, end + 1 }));
    if (notes.items.len > 0) try body.print(ar, "\n[{s}]", .{try std.mem.join(ar, "; ", notes.items)});
    try json.put(&client, ar, "shown", .{ .integer = @intCast(shown) });
    return .{ .for_model = body.items, .for_client = .{ .object = client } };
}

// ------------------------------------------------------------------ write_file

const write_vt: tools.VTable = .{ .execute = writeExec, .describe = writeDescribe };

fn writeDescribe(_: *const tools.Tool, ar: Allocator, input: Value) anyerror![]const u8 {
    const content: []const u8 = json.getStr(input, "content") orelse "";
    return std.fmt.allocPrint(ar, "write {s} ({d} bytes)", .{ json.getStr(input, "path") orelse "?", content.len });
}

fn writeExec(t: *const tools.Tool, ex: *const tools.Exec, input: Value) anyerror!tools.Output {
    const c = ctxOf(t);
    const ar = ex.arena;
    const path = json.getStr(input, "path") orelse return tools.errorOutput(ar, "write_file needs path and content");
    const content = json.getStr(input, "content") orelse return tools.errorOutput(ar, "write_file needs path and content");
    if (content.len > 1_048_576) return errOut(ar, "{s}: {d} bytes exceeds the 1048576-byte cap — refused whole (half a file is worse than none); write it in parts to separate files or reduce the content", .{ path, content.len });
    const real = switch (try ws.resolveWrite(ar, &c.w, path)) {
        .ok => |r| r,
        .err => |e| return tools.errorOutput(ar, e),
    };
    ws.makeParents(ar, real) catch |e| return errOut(ar, "creating {s}: {s}", .{ real[0 .. std.mem.lastIndexOfScalar(u8, real, '/') orelse 0], ws.osErr(ar, e) });
    var rnd: [16]u8 = undefined;
    c.random(c.random_ctx, &rnd);
    ws.atomicWrite(ar, real, content, rnd) catch |e| return errOut(ar, "{s}: {s}", .{ path, ws.osErr(ar, e) });
    var o = json.obj(ar);
    try json.put(&o, ar, "wrote", .{ .string = path });
    try json.put(&o, ar, "bytes", .{ .integer = @intCast(content.len) });
    return tools.jsonOutput(ar, .{ .object = o });
}

// ------------------------------------------------------------------ edit_file

const edit_vt: tools.VTable = .{ .execute = editExec, .describe = editDescribe };

fn editDescribe(_: *const tools.Tool, ar: Allocator, input: Value) anyerror![]const u8 {
    const old: []const u8 = json.getStr(input, "old_string") orelse "";
    const new: []const u8 = json.getStr(input, "new_string") orelse "";
    return std.fmt.allocPrint(ar, "edit {s} (replace {d} chars with {d})", .{ json.getStr(input, "path") orelse "?", old.len, new.len });
}

fn lineOf(text: []const u8, byte: usize) usize {
    return std.mem.count(u8, text[0..byte], "\n") + 1;
}

fn snippet(ar: Allocator, s: []const u8) ![]const u8 {
    if (json.charCount(s) > 60) return std.fmt.allocPrint(ar, "{s}…", .{json.prefixChars(s, 60)});
    return s;
}

fn firstLine(s: []const u8) []const u8 {
    const l = s[0 .. std.mem.indexOfScalar(u8, s, '\n') orelse s.len];
    return std.mem.trimEnd(u8, l, "\r");
}

fn diagnose(ar: Allocator, file: []const u8, old: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, file, "\r\n") != null and std.mem.indexOf(u8, old, "\r\n") == null and std.mem.indexOfScalar(u8, old, '\n') != null) {
        const crlf = try std.mem.replaceOwned(u8, ar, old, "\n", "\r\n");
        if (std.mem.indexOf(u8, file, crlf) != null) return "the file uses CRLF line endings and your old_string uses LF — the same text, but not the same bytes";
    }
    if ((try tolerantWindows(ar, file, old, .trailing)).len == 1) return "it matches once trailing whitespace is ignored — your old_string and the file disagree about spaces or tabs at the end of a line";
    const fl = firstLine(old);
    if (fl.len == 0 or std.mem.indexOf(u8, file, fl) == null) return std.fmt.allocPrint(ar, "nothing in the file matches even the first line of your old_string («{s}»)", .{try snippet(ar, fl)});
    var best: usize = 0;
    var best_at: usize = 0;
    var pos: usize = 0;
    var tries: usize = 0;
    while (std.mem.indexOfPos(u8, file, pos, fl)) |at| : (tries += 1) {
        if (tries >= 32) break;
        var n: usize = 0;
        while (n < old.len and at + n < file.len and file[at + n] == old[n]) n += 1;
        if (n > best) {
            best = n;
            best_at = at;
        }
        pos = at + 1;
    }
    const k = lineOf(old, best);
    const file_rest = file[best_at + best ..];
    const old_rest = old[best..];
    return std.fmt.allocPrint(ar, "it matched for {d} chars — through line {d} of your old_string — then diverged: the file has «{s}» where you wrote «{s}»", .{ best, k, try snippet(ar, file_rest), try snippet(ar, old_rest) });
}

const Mode = enum { trailing, indent };

const Window = struct { start: usize, end: usize, delta_add: []const u8 = "", delta_remove: usize = 0 };

/// Whole-line windows that match `old` tolerantly.
fn tolerantWindows(ar: Allocator, file: []const u8, old: []const u8, mode: Mode) ![]Window {
    var out: std.ArrayList(Window) = .empty;
    var want = try splitLines(ar, std.mem.trimEnd(u8, old, "\n"));
    if (want.len == 0) return out.toOwnedSlice(ar);
    var blank = true;
    for (want) |l| if (std.mem.trim(u8, l, " \t").len > 0) {
        blank = false;
    };
    if (blank) return out.toOwnedSlice(ar);
    _ = &want;
    // line starts in the file
    var starts: std.ArrayList(usize) = .empty;
    var ends: std.ArrayList(usize) = .empty; // content end (before \r\n)
    var p: usize = 0;
    while (p < file.len) {
        const nl = std.mem.indexOfScalarPos(u8, file, p, '\n');
        var e = nl orelse file.len;
        if (e > p and file[e - 1] == '\r') e -= 1;
        try starts.append(ar, p);
        try ends.append(ar, e);
        p = if (nl) |n| n + 1 else file.len;
    }
    const n = starts.items.len;
    if (want.len > n) return out.toOwnedSlice(ar);
    var i: usize = 0;
    while (i + want.len <= n) : (i += 1) {
        var ok = true;
        var delta: ?[]const u8 = null;
        for (want, 0..) |wl, k| {
            const fl = file[starts.items[i + k]..ends.items[i + k]];
            const a = std.mem.trimEnd(u8, fl, " \t");
            const b = std.mem.trimEnd(u8, wl, " \t");
            if (mode == .trailing) {
                if (!std.mem.eql(u8, a, b)) ok = false;
            } else {
                if (std.mem.trim(u8, b, " \t").len == 0 and std.mem.trim(u8, a, " \t").len == 0) continue;
                const ai = a.len - std.mem.trimStart(u8, a, " \t").len;
                const bi = b.len - std.mem.trimStart(u8, b, " \t").len;
                if (!std.mem.eql(u8, a[ai..], b[bi..])) {
                    ok = false;
                } else {
                    const d = if (ai >= bi and std.mem.endsWith(u8, a[0..ai], b[0..bi])) a[0 .. ai - bi] else "\x00";
                    if (delta) |x| {
                        if (!std.mem.eql(u8, x, d)) ok = false;
                    } else delta = d;
                }
            }
            if (!ok) break;
        }
        if (ok and !(mode == .indent and (delta == null or std.mem.eql(u8, delta.?, "\x00")))) {
            try out.append(ar, .{ .start = starts.items[i], .end = ends.items[i + want.len - 1], .delta_add = if (delta) |d| d else "" });
        }
    }
    return out.toOwnedSlice(ar);
}

fn editExec(t: *const tools.Tool, ex: *const tools.Exec, input: Value) anyerror!tools.Output {
    const c = ctxOf(t);
    const ar = ex.arena;
    const path = json.getStr(input, "path") orelse return tools.errorOutput(ar, "edit_file needs path, old_string, new_string");
    const old = json.getStr(input, "old_string") orelse return tools.errorOutput(ar, "edit_file needs path, old_string, new_string");
    const new = json.getStr(input, "new_string") orelse return tools.errorOutput(ar, "edit_file needs path, old_string, new_string");
    const all = json.getBool(input, "replace_all") orelse false;
    if (old.len == 0) return tools.errorOutput(ar, "old_string must not be empty");
    if (std.mem.eql(u8, old, new)) return tools.errorOutput(ar, "old_string and new_string are identical — nothing to do");
    const real = switch (try ws.resolveRead(ar, &c.w, path)) {
        .ok => |r| switch (try ws.resolveWrite(ar, &c.w, r)) {
            .ok => r,
            .err => |e| return tools.errorOutput(ar, try std.mem.replaceOwned(u8, ar, e, r, path)),
        },
        .err => |e| return tools.errorOutput(ar, e),
    };
    const file = loadFile(ar, real) catch |e| return switch (e) {
        error.ISDIR => errOut(ar, "{s} is a directory, not a file — use list_dir to see what is in it", .{path}),
        error.FileTooBig => errOut(ar, "{s}: {d} bytes exceeds the 4194304-byte load bound — use run_command (sed/head/tail) to slice it", .{ path, sizeOf(real, ar) }),
        else => errOut(ar, "{s}: {s}", .{ path, ws.osErr(ar, e) }),
    };
    if (!std.unicode.utf8ValidateSlice(file)) return errOut(ar, "{s}: stream did not contain valid UTF-8", .{path});
    const n = std.mem.count(u8, file, old);
    var updated: []const u8 = undefined;
    var first_change: usize = 0;
    var change_len: usize = 0;
    var replacements: usize = 0;
    var how: ?[]const u8 = null;
    if (n == 1 or (n >= 1 and all)) {
        first_change = std.mem.indexOf(u8, file, old).?;
        change_len = new.len;
        replacements = if (all) n else 1;
        updated = if (all) try std.mem.replaceOwned(u8, ar, file, old, new) else try std.mem.concat(ar, u8, &.{ file[0..first_change], new, file[first_change + old.len ..] });
        if (all) {
            // the span of the last replacement in the new text
            const last_old = std.mem.lastIndexOf(u8, file, old).?;
            change_len = last_old + (n - 1) * new.len + new.len - (n - 1) * old.len - first_change;
        }
    } else if (n > 1) {
        var lines: std.ArrayList(u8) = .empty;
        var pos: usize = 0;
        var k: usize = 0;
        while (std.mem.indexOfPos(u8, file, pos, old)) |at| : (k += 1) {
            if (k >= 10) break;
            if (k > 0) try lines.appendSlice(ar, ", ");
            try lines.print(ar, "{d}", .{lineOf(file, at)});
            pos = at + old.len;
        }
        return errOut(ar, "{s}: old_string matches {d} places (starting on lines {s}) — add surrounding lines until it is unique, or set replace_all", .{ path, n, lines.items });
    } else {
        const crlf = std.mem.indexOf(u8, file, "\r\n") != null;
        var win: ?Window = null;
        if (!all) {
            const tw = try tolerantWindows(ar, file, old, .trailing);
            if (tw.len == 1) {
                win = tw[0];
                how = "ignoring line endings and trailing whitespace";
            } else if (tw.len == 0) {
                const iw = try tolerantWindows(ar, file, old, .indent);
                if (iw.len == 1) {
                    win = iw[0];
                    how = "with the indentation adjusted to the file's";
                }
            }
        }
        const wnd = win orelse return errOut(ar, "{s}: old_string not found — it must match the file EXACTLY, including whitespace. {s}", .{ path, try diagnose(ar, file, old) });
        var repl: []const u8 = new;
        if (wnd.delta_add.len > 0) {
            var o: std.ArrayList(u8) = .empty;
            var it = std.mem.splitScalar(u8, new, '\n');
            var firstl = true;
            while (it.next()) |l| {
                if (!firstl) try o.append(ar, '\n');
                firstl = false;
                if (l.len > 0) try o.appendSlice(ar, wnd.delta_add);
                try o.appendSlice(ar, l);
            }
            repl = o.items;
        }
        if (crlf) repl = try std.mem.replaceOwned(u8, ar, try std.mem.replaceOwned(u8, ar, repl, "\r\n", "\n"), "\n", "\r\n");
        var end = wnd.end;
        if (old.len > 0 and old[old.len - 1] == '\n') {
            if (end < file.len and file[end] == '\r') end += 1;
            if (end < file.len and file[end] == '\n') end += 1;
        }
        updated = try std.mem.concat(ar, u8, &.{ file[0..wnd.start], repl, file[end..] });
        first_change = wnd.start;
        change_len = repl.len;
        replacements = 1;
    }
    var rnd: [16]u8 = undefined;
    c.random(c.random_ctx, &rnd);
    ws.atomicWrite(ar, real, updated, rnd) catch |e| return errOut(ar, "{s}: {s}", .{ path, ws.osErr(ar, e) });
    const head = if (how) |h|
        try std.fmt.allocPrint(ar, "Edited {s}: old_string did not match exactly, but matched one place {s}.", .{ path, h })
    else if (replacements > 1)
        try std.fmt.allocPrint(ar, "Edited {s}: {d} replacements.", .{ path, replacements })
    else
        try std.fmt.allocPrint(ar, "Edited {s}.", .{path});
    const where = if (replacements > 1) "First change" else "Now";
    const view = try editedView(ar, updated, first_change, change_len);
    var client = json.obj(ar);
    try json.put(&client, ar, "edited", .{ .string = path });
    try json.put(&client, ar, "replacements", .{ .integer = @intCast(replacements) });
    try json.put(&client, ar, "matched", .{ .string = how orelse "exact" });
    return .{ .for_model = try std.fmt.allocPrint(ar, "{s} {s}:\n{s}", .{ head, where, view }), .for_client = .{ .object = client } };
}

fn editedView(ar: Allocator, text: []const u8, start: usize, len: usize) ![]const u8 {
    const lines = try splitLines(ar, text);
    const first_line = lineOf(text, start);
    var last_byte = start + len;
    if (len > 0) last_byte -= 1;
    if (last_byte > text.len) last_byte = text.len;
    var last_line = lineOf(text, last_byte);
    if (last_line > lines.len) last_line = lines.len;
    const from = if (first_line > 3) first_line - 3 else 1;
    const to = @min(lines.len, last_line + 3);
    var o: std.ArrayList(u8) = .empty;
    var n: usize = from;
    var shown: usize = 0;
    while (n <= to) : (n += 1) {
        if (shown == 40) {
            try o.print(ar, "\n   ... ({d} more lines; read_file to see them)", .{to - n + 1});
            break;
        }
        if (shown > 0) try o.append(ar, '\n');
        try o.print(ar, "{d: >6}\t{s}", .{ n, lines[n - 1] });
        shown += 1;
    }
    return o.items;
}

// ------------------------------------------------------------------ walking

const skip_dirs = [_][]const u8{ ".git", "target", "node_modules" };

const Found = struct { rel: []const u8, kind: os.Kind };

fn skipped(name: []const u8) bool {
    for (skip_dirs) |s| if (std.mem.eql(u8, name, s)) return true;
    return name.len > 0 and name[0] == '.';
}

fn hiddenByRules(ar: Allocator, c: *Context, rel: []const u8) bool {
    if (c.w.rules.deny.len == 0) return false;
    const d = permissions.decide(ar, .{ .deny = c.w.rules.deny }, "read_file", .{ .kind = .path, .value = rel, .workdir = c.w.root }) catch return false;
    return d == .deny;
}

/// Depth-first, entries sorted by name, symlinks never followed. `enter`
/// decides whether a skipped directory may be entered.
fn walk(ar: Allocator, c: *Context, abs: []const u8, rel: []const u8, out: *std.ArrayList(Found), ctx: anytype, comptime enter: fn (@TypeOf(ctx), []const u8, []const u8) bool) !void {
    const z = try ar.dupeSentinel(u8, abs, 0);
    const entries = os.listDir(ar, z) catch return;
    std.mem.sort(os.DirEntry, entries, {}, struct {
        fn lt(_: void, x: os.DirEntry, y: os.DirEntry) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);
    for (entries) |e| {
        const child_rel = if (rel.len == 0) e.name else try std.fmt.allocPrint(ar, "{s}/{s}", .{ rel, e.name });
        const child_abs = try std.fmt.allocPrint(ar, "{s}/{s}", .{ abs, e.name });
        if (ws.protectedRoot(ar, &c.w, child_abs) != null) continue;
        switch (e.kind) {
            .dir => {
                if (skipped(e.name) and !enter(ctx, child_rel, e.name)) continue;
                try out.append(ar, .{ .rel = child_rel, .kind = .dir });
                try walk(ar, c, child_abs, child_rel, out, ctx, enter);
            },
            .file, .symlink => try out.append(ar, .{ .rel = child_rel, .kind = e.kind }),
            .other => {},
        }
    }
}

// ------------------------------------------------------------------ glob

const glob_vt: tools.VTable = .{ .execute = globExec };

fn segMatch(p: []const u8, s: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (si < s.len) {
        if (pi < p.len and (p[pi] == '?' or p[pi] == s[si])) {
            pi += 1;
            si += 1;
        } else if (pi < p.len and p[pi] == '*') {
            star = pi;
            pi += 1;
            mark = si;
        } else if (star) |st| {
            pi = st + 1;
            mark += 1;
            si = mark;
        } else return false;
    }
    while (pi < p.len and p[pi] == '*') pi += 1;
    return pi == p.len;
}

fn globMatch(pat: []const []const u8, segs: []const []const u8) bool {
    if (pat.len == 0) return segs.len == 0;
    if (std.mem.eql(u8, pat[0], "**")) {
        var k: usize = 0;
        while (k <= segs.len) : (k += 1) if (globMatch(pat[1..], segs[k..])) return true;
        return false;
    }
    if (segs.len == 0) return false;
    return segMatch(pat[0], segs[0]) and globMatch(pat[1..], segs[1..]);
}

fn segments(ar: Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '/');
    while (it.next()) |x| if (x.len > 0) try out.append(ar, x);
    return out.toOwnedSlice(ar);
}

const GlobEnter = struct {
    pat: []const []const u8,
    fn f(self: *const GlobEnter, _: []const u8, name: []const u8) bool {
        for (self.pat) |p| if (!std.mem.eql(u8, p, "**") and segMatch(p, name)) return true;
        return false;
    }
};

fn globExec(t: *const tools.Tool, ex: *const tools.Exec, input: Value) anyerror!tools.Output {
    const c = ctxOf(t);
    const ar = ex.arena;
    const pattern = json.getStr(input, "pattern") orelse return tools.errorOutput(ar, "glob needs a pattern");
    if (std.mem.trim(u8, pattern, " \t").len == 0) return tools.errorOutput(ar, "glob needs a non-empty pattern");
    const path_in = json.getStr(input, "path");
    var root_abs = c.w.root;
    var root_rel: []const u8 = "";
    if (path_in) |p| {
        root_abs = switch (try ws.resolveRead(ar, &c.w, p)) {
            .ok => |r| r,
            .err => |e| return tools.errorOutput(ar, e),
        };
        root_rel = if (root_abs.len > c.w.root.len) root_abs[c.w.root.len + 1 ..] else "";
    }
    const pat = try segments(ar, pattern);
    var found: std.ArrayList(Found) = .empty;
    const enter: GlobEnter = .{ .pat = pat };
    try walk(ar, c, root_abs, root_rel, &found, &enter, GlobEnter.f);
    var matches: std.ArrayList([]const u8) = .empty;
    for (found.items) |f| {
        if (!globMatch(pat, try segments(ar, f.rel))) continue;
        if (hiddenByRules(ar, c, f.rel)) continue;
        try matches.append(ar, f.rel);
    }
    std.mem.sort([]const u8, matches.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    var client = json.obj(ar);
    try json.put(&client, ar, "pattern", .{ .string = pattern });
    try json.put(&client, ar, "path", .{ .string = path_in orelse "." });
    try json.put(&client, ar, "matches", .{ .integer = @intCast(matches.items.len) });
    const shown = @min(500, matches.items.len);
    try json.put(&client, ar, "returned", .{ .integer = @intCast(shown) });
    if (matches.items.len == 0) return .{ .for_model = try std.fmt.allocPrint(ar, "No paths matched {s}", .{pattern}), .for_client = .{ .object = client } };
    var body = try std.mem.join(ar, "\n", matches.items[0..shown]);
    if (matches.items.len > shown) body = try std.fmt.allocPrint(ar, "{s}\n…[{d} more — narrow the pattern or path]", .{ body, matches.items.len - shown });
    return .{ .for_model = body, .for_client = .{ .object = client } };
}

// ------------------------------------------------------------------ grep

const grep_vt: tools.VTable = .{ .execute = grepExec };

fn noEnter(_: void, _: []const u8, _: []const u8) bool {
    return false;
}

fn lowerUnicode(ar: Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const l = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (l == 1) {
            try o.append(ar, std.ascii.toLower(s[i]));
        } else try o.appendSlice(ar, s[i..@min(s.len, i + l)]);
        i += l;
    }
    return o.items;
}

const Targets = struct {
    files: []const Found,
    /// The path named one file, not a directory.
    explicit: ?[]const u8,
};

/// The files that a search of `path_in` covers: what rules or posture hide from
/// a walk is left out.
fn targetsOf(ar: Allocator, c: *Context, path_in: ?[]const u8) !union(enum) { ok: Targets, err: tools.Output } {
    var abs = c.w.root;
    if (path_in) |p| abs = switch (try ws.resolveRead(ar, &c.w, p)) {
        .ok => |r| r,
        .err => |e| return .{ .err = try tools.errorOutput(ar, e) },
    };
    const rel = if (abs.len > c.w.root.len) abs[c.w.root.len + 1 ..] else "";
    const st = try os.fstatat(os.AT_FDCWD, try ar.dupeSentinel(u8, abs, 0), false);
    var found: std.ArrayList(Found) = .empty;
    switch (st.kind) {
        .file => {
            try found.append(ar, .{ .rel = rel, .kind = .file });
            return .{ .ok = .{ .files = found.items, .explicit = rel } };
        },
        .dir => try walk(ar, c, abs, rel, &found, {}, noEnter),
        else => return .{ .err = try errOut(ar, "{s}: not a file or a directory", .{path_in orelse "."}) },
    }
    var n: usize = 0;
    for (found.items) |f| {
        if (f.kind != .file) continue;
        if (ws.isPosture(try std.fmt.allocPrint(ar, "{s}/{s}", .{ c.w.root, f.rel })) or hiddenByRules(ar, c, f.rel)) continue;
        found.items[n] = f;
        n += 1;
    }
    return .{ .ok = .{ .files = found.items[0..n], .explicit = null } };
}

fn grepExec(t: *const tools.Tool, ex: *const tools.Exec, input: Value) anyerror!tools.Output {
    const c = ctxOf(t);
    const ar = ex.arena;
    const pattern = json.getStr(input, "pattern") orelse return tools.errorOutput(ar, "grep needs a pattern");
    if (pattern.len == 0) return tools.errorOutput(ar, "grep needs a non-empty pattern");
    const icase = json.getBool(input, "ignore_case") orelse false;
    const needle = if (icase) try lowerUnicode(ar, pattern) else pattern;
    const by_regex = json.getBool(input, "regex") orelse false;
    var re: regex.Regex = undefined;
    var scratch: regex.Scratch = undefined;
    if (by_regex) {
        re = regex.compile(ar, pattern, .{ .case_insensitive = icase }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return errOut(ar, "grep: `{s}` is no regular expression that can be used: {s}", .{ pattern, regex.describe(e) }),
        };
        scratch = try .init(ar, &re);
    }
    const path_in = json.getStr(input, "path");
    var skipped_n: usize = 0;
    const targets = switch (try targetsOf(ar, c, path_in)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    const files = targets.files;
    const explicit_file = targets.explicit;
    const Hit = struct { rel: []const u8, line: usize, text: []const u8 };
    var hits: std.ArrayList(Hit) = .empty;
    for (files) |f| {
        const abs = try std.fmt.allocPrint(ar, "{s}/{s}", .{ c.w.root, f.rel });
        const data = loadFile(ar, abs) catch |e| {
            if (explicit_file != null) {
                if (e == error.FileTooBig) return errOut(ar, "{s}: {d} bytes exceeds the 4194304-byte load bound — use run_command (grep) to search it", .{ f.rel, sizeOf(abs, ar) });
                return errOut(ar, "{s}: {s}", .{ f.rel, ws.osErr(ar, e) });
            }
            skipped_n += 1;
            continue;
        };
        if (!std.unicode.utf8ValidateSlice(data)) {
            if (explicit_file != null) return errOut(ar, "{s} is not valid UTF-8 (a binary?) — use run_command's `file` to identify it", .{f.rel});
            skipped_n += 1;
            continue;
        }
        for (try splitLines(ar, data), 1..) |line, n| {
            if (by_regex) {
                if (!re.isMatch(&scratch, line)) continue;
            } else {
                const hay = if (icase) try lowerUnicode(ar, line) else line;
                if (std.mem.indexOf(u8, hay, needle) == null) continue;
            }
            const text = if (json.charCount(line) > 500) try std.fmt.allocPrint(ar, "{s}…", .{json.prefixChars(line, 500)}) else line;
            try hits.append(ar, .{ .rel = f.rel, .line = n, .text = text });
        }
    }
    std.mem.sort(Hit, hits.items, {}, struct {
        fn lt(_: void, x: Hit, y: Hit) bool {
            const o = std.mem.order(u8, x.rel, y.rel);
            if (o != .eq) return o == .lt;
            return x.line < y.line;
        }
    }.lt);
    var client = json.obj(ar);
    try json.put(&client, ar, "pattern", .{ .string = pattern });
    try json.put(&client, ar, "path", .{ .string = path_in orelse "." });
    try json.put(&client, ar, "matches", .{ .integer = @intCast(hits.items.len) });
    const shown = @min(200, hits.items.len);
    try json.put(&client, ar, "returned", .{ .integer = @intCast(shown) });
    if (hits.items.len == 0) {
        try json.put(&client, ar, "skipped", .{ .integer = @intCast(skipped_n) });
        var msg: std.ArrayList(u8) = .empty;
        try msg.print(ar, "No matches for \"{s}\"", .{pattern});
        if (skipped_n > 0) try msg.print(ar, " — but {d} file(s) were SKIPPED and never searched (binary, unreadable, or over the 4194304-byte load bound), so this is not proof of absence. Use run_command (`grep -rn {s}`) to search them.", .{ skipped_n, pattern });
        if (!by_regex) for ([_][]const u8{ "|", "\\s", "\\d", "\\w", ".*", ".+", "^", "(?" }) |m| if (std.mem.indexOf(u8, pattern, m) != null) {
            try msg.print(ar, " Note: this search was LITERAL, so `{s}` was searched for as ordinary text. Set regex to true to search by regular expression.", .{m});
            break;
        };
        return .{ .for_model = msg.items, .for_client = .{ .object = client } };
    }
    var body: std.ArrayList(u8) = .empty;
    for (hits.items[0..shown], 0..) |h, i| {
        if (i > 0) try body.append(ar, '\n');
        try body.print(ar, "{s}:{d}: {s}", .{ h.rel, h.line, h.text });
    }
    if (hits.items.len > shown) try body.print(ar, "\n…[{d} more matches — narrow the pattern or path]", .{hits.items.len - shown});
    return .{ .for_model = body.items, .for_client = .{ .object = client } };
}

// ------------------------------------------------------------------ outline

const outline_vt: tools.VTable = .{ .execute = outlineExec };

const outline_bound = 24_000;

/// `Type.method`, `Type::method` or a bare name.
const Wanted = struct {
    name: []const u8,
    parent: ?[]const u8,

    /// The start of the name, by which one that is not quite right is found.
    fn stem(w: Wanted) []const u8 {
        return w.name[0..@max(@min(4, w.name.len), w.name.len * 3 / 4)];
    }

    fn of(s: []const u8) Wanted {
        const at = std.mem.lastIndexOfAny(u8, s, ".:") orelse return .{ .name = s, .parent = null };
        const before = std.mem.trimEnd(u8, s[0..at], ":");
        const parent = before[if (std.mem.lastIndexOfAny(u8, before, ".:")) |k| k + 1 else 0..];
        return .{ .name = s[at + 1 ..], .parent = if (parent.len > 0) parent else null };
    }
};

fn outlineExec(t: *const tools.Tool, ex: *const tools.Exec, input: Value) anyerror!tools.Output {
    const c = ctxOf(t);
    const ar = ex.arena;
    const path_in = json.getStr(input, "path");
    const wanted: ?Wanted = if (json.getStr(input, "name")) |s| .of(std.mem.trim(u8, s, " \t()")) else null;
    if (wanted) |w| if (w.name.len == 0) return tools.errorOutput(ar, "outline needs a non-empty name");
    const targets = switch (try targetsOf(ar, c, path_in)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    // One file at a time: a large tree is not held in memory.
    var scratch_state = std.heap.ArenaAllocator.init(ar);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var body: std.ArrayList(u8) = .empty;
    var near: std.ArrayList(u8) = .empty;
    var sources: usize = 0;
    var declared: usize = 0;
    var left_out: usize = 0;
    var unread: usize = 0;
    for (targets.files) |f| {
        if (ex.cancelled.load(.acquire)) return tools.errorOutput(ar, "cancelled");
        const base = std.fs.path.basename(f.rel);
        if (lens.language(base) == null) {
            if (targets.explicit == null) continue;
            return errOut(ar, "{s}: outline has no reader for this kind of file — use read_file or grep", .{f.rel});
        }
        sources += 1;
        _ = scratch_state.reset(.retain_capacity);
        const abs = try std.fmt.allocPrint(scratch, "{s}/{s}", .{ c.w.root, f.rel });
        const data = loadFile(scratch, abs) catch |e| {
            if (targets.explicit != null) return errOut(ar, "{s}: {s}", .{ f.rel, if (e == error.FileTooBig) "larger than the 4194304-byte load bound" else ws.osErr(ar, e) });
            unread += 1;
            continue;
        };
        if (wanted) |w| if (std.ascii.findIgnoreCase(data, w.stem()) == null) continue;
        const items = if (!std.unicode.utf8ValidateSlice(data)) null else lens.outline(scratch, base, data) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NestingTooDeep, error.UnknownLanguage => null,
        };
        const list = items orelse {
            if (targets.explicit != null) return errOut(ar, "{s} could not be read as source code", .{f.rel});
            unread += 1;
            continue;
        };
        if (wanted) |w| {
            for (list) |i| {
                const exact = std.mem.eql(u8, i.name, w.name) and i.kind != .@"test" and (w.parent == null or std.mem.eql(u8, i.parent, w.parent.?));
                const out = if (exact) &body else &near;
                if (!exact and std.ascii.findIgnoreCase(i.name, w.stem()) == null) continue;
                if (exact) declared += 1;
                if (out.items.len > outline_bound) {
                    if (exact) left_out += 1;
                    continue;
                }
                try out.print(ar, "{s}:{d}-{d}: ", .{ f.rel, i.line, i.end_line });
                if (i.parent.len > 0) try out.print(ar, "(in {s}) ", .{i.parent});
                try out.print(ar, "{s}\n", .{i.head});
            }
        } else if (targets.explicit != null) {
            try body.print(ar, "{s}: {d} lines\n", .{ f.rel, lineOf(data, data.len) - @intFromBool(std.mem.endsWith(u8, data, "\n")) });
            for (list) |i| {
                declared += 1;
                if (body.items.len > outline_bound) {
                    left_out += 1;
                    continue;
                }
                try body.print(ar, "{d}-{d}: ", .{ i.line, i.end_line });
                for (0..@min(i.depth, 12)) |_| try body.appendSlice(ar, "  ");
                try body.print(ar, "{s}\n", .{i.head});
            }
        } else {
            if (body.items.len > outline_bound) {
                left_out += 1;
                continue;
            }
            try body.print(ar, "{s} ({d} lines):", .{ f.rel, lineOf(data, data.len) - @intFromBool(std.mem.endsWith(u8, data, "\n")) });
            for (list) |i| {
                if (!i.is_pub or i.depth > 0 or i.kind == .@"test") continue;
                declared += 1;
                try body.print(ar, " {s}", .{i.name});
            }
            try body.append(ar, '\n');
        }
    }
    var client = json.obj(ar);
    try json.put(&client, ar, "path", .{ .string = path_in orelse "." });
    if (json.getStr(input, "name")) |s| try json.put(&client, ar, "name", .{ .string = s });
    try json.put(&client, ar, "files", .{ .integer = @intCast(sources) });
    try json.put(&client, ar, "declarations", .{ .integer = @intCast(declared) });
    if (sources == 0) {
        try body.print(ar, "No source files that outline can read under {s}", .{path_in orelse "."});
    } else if (wanted != null and declared == 0) {
        try body.print(ar, "No declaration is named {s}.", .{json.getStr(input, "name").?});
        if (near.items.len > 0) try body.print(ar, " Names like it:\n{s}", .{near.items});
    }
    if (left_out > 0) try body.print(ar, "…[{d} more {s} — narrow the path]\n", .{ left_out, if (wanted == null and targets.explicit == null) "files" else "declarations" });
    if (unread > 0) try body.print(ar, "[{d} source file(s) could not be read and are not in this answer]\n", .{unread});
    return .{ .for_model = std.mem.trimEnd(u8, body.items, "\n"), .for_client = .{ .object = client } };
}

// ------------------------------------------------------------------ todo_write

const todo_vt: tools.VTable = .{ .execute = todoExec };

fn todoExec(_: *const tools.Tool, ex: *const tools.Exec, input: Value) anyerror!tools.Output {
    const ar = ex.arena;
    const todos = json.getArr(input, "todos") orelse return tools.errorOutput(ar, "todo_write needs todos");
    if (todos.len > 50) return errOut(ar, "todo_write: {d} items; the most is 50", .{todos.len});
    var list = std.array_list.Managed(Value).init(ar);
    var completed: usize = 0;
    var in_progress: usize = 0;
    for (todos, 1..) |item, n| {
        const content = std.mem.trim(u8, json.getStr(item, "content") orelse "", " \t\r\n");
        const status = json.getStr(item, "status") orelse "";
        if (content.len == 0) return errOut(ar, "todo_write: item {d} has no content", .{n});
        if (json.charCount(content) > 500) return errOut(ar, "todo_write: item {d} is over 500 characters", .{n});
        if (std.mem.eql(u8, status, "completed")) completed += 1;
        if (std.mem.eql(u8, status, "in_progress")) in_progress += 1;
        var o = json.obj(ar);
        try json.put(&o, ar, "content", .{ .string = content });
        try json.put(&o, ar, "status", .{ .string = status });
        try list.append(.{ .object = o });
    }
    var client = json.obj(ar);
    try json.put(&client, ar, "todos", .{ .array = list });
    return .{
        .for_model = try std.fmt.allocPrint(ar, "Updated todo list: {d} item(s) ({d} completed, {d} in progress)", .{ todos.len, completed, in_progress }),
        .for_client = .{ .object = client },
    };
}

// ------------------------------------------------------------------ list_dir

const list_vt: tools.VTable = .{ .execute = listExec };

fn listExec(t: *const tools.Tool, ex: *const tools.Exec, input: Value) anyerror!tools.Output {
    const c = ctxOf(t);
    const ar = ex.arena;
    const shown_path = json.getStr(input, "path") orelse ".";
    const offset: usize = @intCast(if (json.get(input, "offset")) |o| json.asU64(o) orelse 0 else 0);
    const real = switch (try ws.resolveRead(ar, &c.w, shown_path)) {
        .ok => |r| r,
        .err => |e| return tools.errorOutput(ar, e),
    };
    const z = try ar.dupeSentinel(u8, real, 0);
    const st = os.fstatat(os.AT_FDCWD, z, true) catch |e| return errOut(ar, "{s}: {s}", .{ shown_path, ws.osErr(ar, e) });
    if (st.kind != .dir) return errOut(ar, "{s}: list_dir needs a directory (that path is a file)", .{shown_path});
    const entries = os.listDir(ar, z) catch |e| return errOut(ar, "{s}: {s}", .{ shown_path, ws.osErr(ar, e) });
    const Item = struct { name: []const u8, dir: bool, size: u64 };
    var dirs: std.ArrayList(Item) = .empty;
    var filesl: std.ArrayList(Item) = .empty;
    for (entries) |e| {
        const abs = try std.fmt.allocPrint(ar, "{s}/{s}", .{ real, e.name });
        if (ws.protectedRoot(ar, &c.w, abs) != null) continue;
        if (e.kind == .dir) {
            try dirs.append(ar, .{ .name = e.name, .dir = true, .size = 0 });
        } else {
            const s = os.fstatat(os.AT_FDCWD, try ar.dupeSentinel(u8, abs, 0), false) catch continue;
            try filesl.append(ar, .{ .name = e.name, .dir = false, .size = s.size });
        }
    }
    const lt = struct {
        fn f(_: void, x: Item, y: Item) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.f;
    std.mem.sort(Item, dirs.items, {}, lt);
    std.mem.sort(Item, filesl.items, {}, lt);
    try dirs.appendSlice(ar, filesl.items);
    const all = dirs.items;
    var client = json.obj(ar);
    try json.put(&client, ar, "path", .{ .string = shown_path });
    try json.put(&client, ar, "entries", .{ .integer = @intCast(all.len) });
    if (all.len == 0) {
        try json.put(&client, ar, "returned", .{ .integer = 0 });
        try json.put(&client, ar, "offset", .{ .integer = @intCast(offset) });
        return .{ .for_model = try std.fmt.allocPrint(ar, "{s}: (empty)", .{shown_path}), .for_client = .{ .object = client } };
    }
    if (offset >= all.len) {
        try json.put(&client, ar, "returned", .{ .integer = 0 });
        try json.put(&client, ar, "offset", .{ .integer = @intCast(offset) });
        return .{ .for_model = try std.fmt.allocPrint(ar, "{s}: offset {d} is past the end — the directory has {d} entries", .{ shown_path, offset, all.len }), .for_client = .{ .object = client } };
    }
    const end = @min(all.len, offset + 300);
    var body: std.ArrayList(u8) = .empty;
    for (all[offset..end], 0..) |it, i| {
        if (i > 0) try body.append(ar, '\n');
        if (it.dir) try body.print(ar, "{s}/", .{it.name}) else try body.print(ar, "{s} ({d} bytes)", .{ it.name, it.size });
    }
    if (end < all.len) {
        const rem = all.len - end;
        try body.print(ar, "\n…[{d} more entries — call list_dir again with offset {d} for the next {d}]", .{ rem, end, @min(300, rem) });
    }
    try json.put(&client, ar, "returned", .{ .integer = @intCast(end - offset) });
    try json.put(&client, ar, "offset", .{ .integer = @intCast(offset) });
    return .{ .for_model = body.items, .for_client = .{ .object = client } };
}

fn noRandom(_: ?*anyopaque, b: []u8) void {
    @memset(b, 7);
}
fn noClock(_: ?*anyopaque) u64 {
    return 0;
}

test "grep finds text, or a regular expression; git is found under Zigix's name for it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const dir = try std.fmt.allocPrintSentinel(ar, "/tmp/zig-agent-test-{x}", .{std.testing.random_seed}, 0);
    try os.mkdirat(os.AT_FDCWD, dir, 0o700);
    const a = try std.fmt.allocPrintSentinel(ar, "{s}/a.zig", .{dir}, 0);
    const zigit = try std.fmt.allocPrintSentinel(ar, "{s}/zigit", .{dir}, 0);
    defer {
        os.unlinkat(os.AT_FDCWD, a, false) catch {};
        os.unlinkat(os.AT_FDCWD, zigit, false) catch {};
        os.unlinkat(os.AT_FDCWD, dir, true) catch {};
    }
    try os.writeFile(a, "pub fn add(a: u32) u32 {\nconst x = add(1);\nfn\\w+ is text\nPUB FN Other() void {}\n", false);
    try os.writeFile(zigit, "#!/bin/sh\n", false);
    const root = try ws.canonical(ar, dir);
    var c: Context = .{ .w = .{ .root = root, .env = &.{.{ "PATH", root }} }, .random = noRandom, .mono_ns = noClock };
    var registry: tools.Registry = .{};
    try register(&registry, ar, &c);
    const grep = registry.get("grep").?;
    const off: std.atomic.Value(bool) = .init(false);
    const ex: tools.Exec = .{ .arena = ar, .ctx = null, .cancelled = &off };
    const first = "a.zig:1: pub fn add(a: u32) u32 {";
    const other = "a.zig:4: PUB FN Other() void {}";
    for ([_][2][]const u8{
        .{ "{\"pattern\":\"^pub fn \\\\w+\\\\(\",\"regex\":true}", first },
        .{ "{\"pattern\":\"^pub fn \\\\w+\\\\(\",\"regex\":true,\"ignore_case\":true}", first ++ "\n" ++ other },
        // Without regex the same signs are text.
        .{ "{\"pattern\":\"fn\\\\w+\"}", "a.zig:3: fn\\w+ is text" },
        .{ "{\"pattern\":\"PUB fn\",\"ignore_case\":true}", first ++ "\n" ++ other },
    }) |case| {
        const out = try grep.vtable.execute.?(grep, &ex, try json.parse(ar, case[0]));
        try std.testing.expectEqualStrings(case[1], out.for_model);
    }
    const bad = try grep.vtable.execute.?(grep, &ex, try json.parse(ar, "{\"pattern\":\"fn (\",\"regex\":true}"));
    try std.testing.expect(std.mem.indexOf(u8, bad.for_model, "is no regular expression that can be used") != null);

    const run = registry.get("run_command").?;
    var input = try json.parse(ar, "{\"argv\":[\"git\",\"status\"]}");
    const refused = (try run.vtable.vet.?(run, ar, &input)).?;
    try std.testing.expect(std.mem.indexOf(u8, refused, "not found on PATH: git") != null); // not executable
    const fd = try os.openat(os.AT_FDCWD, zigit, .{ .ACCMODE = .RDONLY }, 0);
    defer os.close(fd);
    try os.fchmod(fd, 0o700);
    try std.testing.expectEqual(null, try run.vtable.vet.?(run, ar, &input));
}

test "outline, todo_write, and a program of the working directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const dir = try std.fmt.allocPrintSentinel(ar, "/tmp/zig-agent-own-{x}", .{std.testing.random_seed}, 0);
    try os.mkdirat(os.AT_FDCWD, dir, 0o700);
    const src = try std.fmt.allocPrintSentinel(ar, "{s}/a.zig", .{dir}, 0);
    const app = try std.fmt.allocPrintSentinel(ar, "{s}/cat", .{dir}, 0);
    defer {
        os.unlinkat(os.AT_FDCWD, src, false) catch {};
        os.unlinkat(os.AT_FDCWD, app, false) catch {};
        os.unlinkat(os.AT_FDCWD, dir, true) catch {};
    }
    try os.writeFile(src, "pub const Box = struct {\n    pub fn sendWithRetries() void {}\n};\nfn hidden() void {}\n", false);
    try os.writeFile(app, "#!/bin/sh\n", false);
    const root = try ws.canonical(ar, dir);
    var c: Context = .{ .w = .{ .root = root, .env = &.{.{ "PATH", "/usr/bin:/bin" }} }, .random = noRandom, .mono_ns = noClock };
    var registry: tools.Registry = .{};
    try register(&registry, ar, &c);
    try std.testing.expectEqual(null, registry.get("web_page")); // nothing to read pages with
    const off: std.atomic.Value(bool) = .init(false);
    const ex: tools.Exec = .{ .arena = ar, .ctx = null, .cancelled = &off };
    for ([_][3][]const u8{
        .{ "outline", "{}", "a.zig (4 lines): Box" },
        .{ "outline", "{\"path\":\"a.zig\"}", "a.zig: 4 lines\n1-3: pub const Box = struct\n2-2:   pub fn sendWithRetries() void\n4-4: fn hidden() void" },
        .{ "outline", "{\"name\":\"Box.sendWithRetries\"}", "a.zig:2-2: (in Box) pub fn sendWithRetries() void" },
        .{ "outline", "{\"name\":\"sendWithRetry\"}", "No declaration is named sendWithRetry. Names like it:\na.zig:2-2: (in Box) pub fn sendWithRetries() void" },
        .{ "todo_write", "{\"todos\":[{\"content\":\" a \",\"status\":\"completed\"},{\"content\":\"b\",\"status\":\"in_progress\"}]}", "Updated todo list: 2 item(s) (1 completed, 1 in progress)" },
        .{ "todo_write", "{\"todos\":[{\"content\":\" \",\"status\":\"pending\"}]}", "{\"error\":\"todo_write: item 1 has no content\"}" },
    }) |case| {
        const t = registry.get(case[0]).?;
        try std.testing.expectEqualStrings(case[2], (try t.vtable.execute.?(t, &ex, try json.parse(ar, case[1]))).for_model);
    }

    const run = registry.get("run_command").?;
    var input = try json.parse(ar, "{\"argv\":[\"./cat\"]}");
    try std.testing.expect(try run.vtable.vet.?(run, ar, &input) != null); // not executable
    const fd = try os.openat(os.AT_FDCWD, app, .{ .ACCMODE = .RDONLY }, 0);
    defer os.close(fd);
    try os.fchmod(fd, 0o700);
    try std.testing.expectEqual(null, try run.vtable.vet.?(run, ar, &input));
    var outside = try json.parse(ar, "{\"argv\":[\"../../bin/sh\"]}");
    try std.testing.expect(try run.vtable.vet.?(run, ar, &outside) != null);
    // Its name does not make it read-only.
    const guard = @import("guard.zig");
    try std.testing.expect(!try guard.autoSafe(ar, &.{&.{"./cat"}}, "./cat", null, c.w.guard_rules, .{}));
    try std.testing.expect(try guard.autoSafe(ar, &.{&.{"cat"}}, "cat", null, c.w.guard_rules, .{}));
}
