//! zprotoc: .proto files to Zig source, or to a FileDescriptorSet as protoc writes it.

const std = @import("std");
const Io = std.Io;
const compiler = @import("compiler/root.zig");
const protobuf = @import("root.zig");
const descriptor = protobuf.google.descriptor;

const usage =
    \\usage: zprotoc [options] FILE.proto...
    \\
    \\  -I DIR, --proto_path=DIR     where imports are looked for (more than one; default ".")
    \\  --zig_out=DIR                write DIR/<path>.pb.zig for each file and what it imports
    \\  --zig_index=NAME             also write DIR/NAME, which imports them all
    \\  --descriptor_set_out=FILE    write a google.protobuf.FileDescriptorSet
    \\  --include_imports            with the imported files in it
    \\  --dependency_out=FILE        write the paths of all files read, as a rule for make
    \\
    \\FILE is a path below one of the directories. google/protobuf/*.proto need not be there.
    \\
;

const max_file = 64 << 20;

const App = struct {
    io: Io,
    roots: []const []const u8,
    /// The files read, where they were found.
    found: std.ArrayList([]const u8) = .empty,

    fn read(context: *anyopaque, arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]const u8 {
        const app: *App = @ptrCast(@alignCast(context));
        for (app.roots) |root| {
            const full = try std.fs.path.join(arena, &.{ root, path });
            const text = Io.Dir.cwd().readFileAlloc(app.io, full, arena, .limited(max_file)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileNotFound, error.NotDir => continue,
                else => {
                    std.debug.print("zprotoc: {s}: {s}\n", .{ full, @errorName(err) });
                    return null;
                },
            };
            try app.found.append(arena, full);
            return text;
        }
        return compiler.bundledSource(path);
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var roots: std.ArrayList([]const u8) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    var zig_out: ?[]const u8 = null;
    var zig_index: ?[]const u8 = null;
    var set_out: ?[]const u8 = null;
    var deps_out: ?[]const u8 = null;
    var include_imports = false;
    var inside_library = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (std.mem.eql(u8, a, "-I") and i + 1 < args.len) {
            i += 1;
            try roots.append(arena, args[i]);
        } else if (std.mem.startsWith(u8, a, "-I") and a.len > 2) {
            try roots.append(arena, a[2..]);
        } else if (after(a, "--proto_path=")) |v| {
            try roots.append(arena, v);
        } else if (after(a, "--zig_out=")) |v| {
            zig_out = v;
        } else if (after(a, "--zig_index=")) |v| {
            zig_index = v;
        } else if (after(a, "--descriptor_set_out=")) |v| {
            set_out = v;
        } else if (after(a, "--dependency_out=")) |v| {
            deps_out = v;
        } else if (std.mem.eql(u8, a, "--include_imports")) {
            include_imports = true;
        } else if (std.mem.eql(u8, a, "--inside_library")) {
            inside_library = true; // tools/regenerate.sh
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            var buf: [256]u8 = undefined;
            var out = Io.File.stdout().writerStreaming(init.io, &buf);
            try out.interface.writeAll(usage);
            try out.interface.flush();
            return 0;
        } else if (a.len > 0 and a[0] == '-') {
            std.debug.print("zprotoc: unknown option {s}\n{s}", .{ a, usage });
            return 2;
        } else try files.append(arena, a);
    }
    if (files.items.len == 0 or (zig_index != null and zig_out == null)) {
        std.debug.print("{s}", .{usage});
        return 2;
    }
    if (roots.items.len == 0) try roots.append(arena, ".");

    var app: App = .{ .io = init.io, .roots = roots.items };
    var l: compiler.Linker = .init(arena, .{ .context = &app, .readFn = App.read });
    for (files.items) |f| _ = l.add(f) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Invalid => {
            const p = l.problem;
            if (p.line > 0) {
                std.debug.print("{s}:{d}:{d}: {s}\n", .{ p.file, p.line, p.column, p.message });
            } else if (p.file.len > 0) {
                std.debug.print("{s}: {s}\n", .{ p.file, p.message });
            } else std.debug.print("zprotoc: {s}\n", .{p.message});
            return 1;
        },
    };

    // The files that were asked for, and all that they import: each after its imports, in the
    // order they are written.
    var order: std.ArrayList(*compiler.link.File) = .empty;
    const seen = try arena.alloc(bool, l.files.items.len);
    @memset(seen, false);
    for (files.items) |f| try visit(arena, &l, l.by_name.get(f).?, seen, &order);

    if (set_out) |path| {
        var list: std.ArrayList(descriptor.FileDescriptorProto) = .empty;
        for (order.items) |f| if (include_imports or asked(files.items, f.proto.name.?)) {
            try list.append(arena, compiler.strip.file(&l, f.proto) catch |err| return report(&l, err));
        };
        const bytes = try protobuf.encodeAlloc(arena, descriptor.FileDescriptorSet{ .file = list.items });
        try write(init.io, path, bytes);
    }
    if (zig_out) |dir| {
        var names: compiler.generate.Names = .{ .arena = arena };
        for (l.files.items) |f| try names.add(f);
        var paths: std.ArrayList([]const u8) = .empty;
        for (order.items) |f| {
            const path = f.proto.name.?;
            if (!inside_library and compiler.generate.bundledName(path) != null) continue;
            var out: Io.Writer.Allocating = .init(arena);
            try compiler.generate.file(&l, &names, f, &out.writer, .{ .inside_library = inside_library });
            const to = try std.fs.path.join(arena, &.{ dir, try compiler.generate.outputPath(arena, path) });
            if (std.fs.path.dirname(to)) |d| try Io.Dir.cwd().createDirPath(init.io, d);
            try write(init.io, to, out.written());
            try paths.append(arena, path);
        }
        if (zig_index) |name| {
            var out: Io.Writer.Allocating = .init(arena);
            try compiler.generate.index(arena, paths.items, &out.writer);
            try Io.Dir.cwd().createDirPath(init.io, dir);
            try write(init.io, try std.fs.path.join(arena, &.{ dir, name }), out.written());
        }
    }
    if (deps_out) |path| {
        var out: Io.Writer.Allocating = .init(arena);
        try makePath(&out.writer, zig_out orelse set_out orelse "out");
        try out.writer.writeByte(':');
        for (app.found.items) |f| {
            try out.writer.writeAll(" \\\n  ");
            try makePath(&out.writer, f);
        }
        try out.writer.writeByte('\n');
        try write(init.io, path, out.written());
    }
    return 0;
}

fn makePath(w: *Io.Writer, path: []const u8) !void {
    for (path) |c| switch (c) {
        ' ', '#', '\\' => try w.print("\\{c}", .{c}),
        '$' => try w.writeAll("$$"),
        else => try w.writeByte(c),
    };
}

fn visit(arena: std.mem.Allocator, l: *compiler.Linker, f: *compiler.link.File, seen: []bool, order: *std.ArrayList(*compiler.link.File)) !void {
    if (seen[f.index]) return;
    seen[f.index] = true;
    for (f.proto.dependency) |d| try visit(arena, l, l.by_name.get(d).?, seen, order);
    try order.append(arena, f);
}

fn asked(files: []const []const u8, path: []const u8) bool {
    for (files) |f| if (std.mem.eql(u8, f, path)) return true;
    return false;
}

fn report(l: *const compiler.Linker, err: compiler.link.Error) !u8 {
    if (err == error.OutOfMemory) return err;
    std.debug.print("{s}: {s}\n", .{ l.problem.file, l.problem.message });
    return 1;
}

fn after(arg: []const u8, prefix: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, arg, prefix)) arg[prefix.len..] else null;
}

fn write(io: Io, path: []const u8, bytes: []const u8) !void {
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}
