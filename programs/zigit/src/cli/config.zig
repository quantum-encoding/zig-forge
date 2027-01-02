// `zigit config`
//
//   config [--global|--local] KEY               print the value (also --get, get)
//   config [--global|--local] KEY VALUE         set it (also set)
//   config [--global|--local] --unset KEY       remove it (also unset)
//   config [--global|--local] --list            print every setting (also -l, list)
//
// Reading sees ~/.gitconfig and then .git/config, whose settings win. Writing goes to
// .git/config unless --global is given, and leaves the rest of the file as it is.
//
// Exit status as git's: 1 for a key that is not set or not a key, 2 for half of one, 5 for one that cannot be
// changed because it has several values, or removed because it has none.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const zigit = @import("zigit");
const config = zigit.config;
const args_mod = @import("args.zig");

const Action = enum { get, set, unset, list };
const Scope = enum { any, global, local };

pub fn run(gpa: std.mem.Allocator, io: Io, environ: std.process.Environ, args: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var scope: Scope = .any;
    var action: ?Action = null;
    var words: std.ArrayListUnmanaged([]const u8) = .empty;
    var options = true;
    for (args) |a| {
        const eql = std.mem.eql;
        if (options and words.items.len == 0 and a.len > 1 and a[0] == '-') {
            if (eql(u8, a, "--")) options = false //
            else if (eql(u8, a, "--global")) scope = .global //
            else if (eql(u8, a, "--local")) scope = .local //
            else if (eql(u8, a, "--get")) action = .get //
            else if (eql(u8, a, "--unset")) action = .unset //
            else if (eql(u8, a, "--list") or eql(u8, a, "-l")) action = .list //
            else args_mod.refuse(io, "zigit config: option '{s}' is not supported", .{a});
            continue;
        }
        if (action == null and words.items.len == 0) {
            // The names of actions have no dot, which every key has.
            if (std.meta.stringToEnum(Action, a)) |named| {
                action = named;
                continue;
            }
        }
        try words.append(arena, a);
    }
    const w = words.items;
    const what = action orelse @as(Action, switch (w.len) {
        1 => .get,
        2 => .set,
        else => args_mod.refuse(io, "usage: zigit config [--global|--local] KEY [VALUE] | --unset KEY | --list", .{}),
    });
    const wanted: usize = switch (what) {
        .list => 0,
        .get, .unset => 1,
        .set => 2,
    };
    if (w.len != wanted) args_mod.refuse(io, "zigit config: {s} takes {d} argument(s), not {d}", .{ @tagName(what), wanted, w.len });

    var repo_opt: ?zigit.Repository = if (scope == .global) null else zigit.Repository.discover(gpa, io) catch |e| switch (e) {
        error.NotARepository => null,
        else => return e,
    };
    defer if (repo_opt) |*r| r.deinit();
    const changes = what == .set or what == .unset;
    if (repo_opt == null and (scope == .local or (changes and scope == .any))) {
        args_mod.say(io, "fatal: not in a git directory", .{});
        std.process.exit(128);
    }

    if (changes) {
        const key = config.Key.parse(arena, w[0]) catch |e| {
            args_mod.say(io, "error: {s}: {s}", .{ switch (e) {
                error.NoSection => "key does not contain a section",
                error.NoName => "key does not contain variable name",
                error.InvalidConfigKey => "invalid key",
                error.OutOfMemory => return error.OutOfMemory,
            }, w[0] });
            std.process.exit(if (e == error.InvalidConfigKey) 1 else 2);
        };
        const value: ?[]const u8 = if (what == .set) w[1] else null;
        const done = if (repo_opt) |*r|
            config.change(arena, io, r.git_dir, "config", key, value)
        else
            config.change(arena, io, .cwd(), try globalPath(arena, io, environ), key, value);
        done catch |e| switch (e) {
            error.SeveralValues => {
                args_mod.say(io, "warning: {s} has multiple values", .{w[0]});
                std.process.exit(5);
            },
            error.NotSet => std.process.exit(5),
            error.PathAlreadyExists => {
                args_mod.say(io, "error: could not lock config file: a .lock file is next to it", .{});
                std.process.exit(255);
            },
            else => return e,
        };
        return;
    }

    var cfg: config.Config = .{ .arena = .init(gpa) };
    defer cfg.deinit();
    if (scope != .local) if (environ.getPosix("HOME")) |home| {
        try config.readFile(&cfg, io, .cwd(), try std.fs.path.join(arena, &.{ home, ".gitconfig" }));
    };
    if (repo_opt) |*r| try config.readFile(&cfg, io, r.git_dir, "config");

    var out: Io.Writer.Allocating = .init(arena);
    if (what == .list) {
        for (cfg.entries.items) |e| {
            try out.writer.writeAll(e.section);
            if (e.subsection) |s| try out.writer.print(".{s}", .{s});
            try out.writer.print(".{s}", .{e.key});
            try out.writer.print("{s}{s}\n", if (e.bare) .{ "", "" } else .{ "=", e.value });
        }
    } else {
        const key = config.Key.parse(arena, w[0]) catch {
            args_mod.say(io, "error: invalid key: {s}", .{w[0]});
            std.process.exit(1);
        };
        const e = cfg.find(key) orelse std.process.exit(1);
        try out.writer.print("{s}\n", .{if (e.bare) "" else e.value});
    }
    try File.stdout().writeStreamingAll(io, out.written());
}

/// ~/.gitconfig, or the file it is a link to: the file is replaced, and the link should stay.
fn globalPath(arena: std.mem.Allocator, io: Io, environ: std.process.Environ) ![]const u8 {
    const home = environ.getPosix("HOME") orelse {
        args_mod.say(io, "fatal: $HOME not set", .{});
        std.process.exit(128);
    };
    var path: []const u8 = try std.fs.path.join(arena, &.{ home, ".gitconfig" });
    for (0..8) |_| {
        var buf: [Dir.max_path_bytes]u8 = undefined;
        const n = Dir.cwd().readLink(io, path, &buf) catch return path;
        path = try std.fs.path.resolve(arena, &.{ std.fs.path.dirname(path) orelse "/", buf[0..n] });
    }
    return error.SymLinkLoop;
}
