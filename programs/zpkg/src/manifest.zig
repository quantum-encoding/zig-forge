//! What a package says about itself, in `.zpkg/manifest.json`.

const std = @import("std");
const json = @import("json.zig");
const tar = @import("tar.zig");
const limits = @import("limits.zig");
const version = @import("version.zig");
const Allocator = std.mem.Allocator;

pub const member = ".zpkg/manifest.json";
pub const reserved = ".zpkg";
/// The kernel of a `system` package.
pub const kernel_path = "boot/kernel";

pub const Error = json.Error || error{InvalidManifest};

pub const Depend = struct { name: []const u8, version: []const u8 };

/// Everything but the files; the signed targets metadata carries the same.
pub const Info = struct {
    name: []const u8,
    version: []const u8,
    arch: []const u8,
    description: []const u8 = "",
    /// Takes effect at the next boot, and is given up if that boot is not confirmed.
    system: bool = false,
    depends: []const Depend = &.{},

    pub fn parse(arena: Allocator, o: json.ObjectMap) Error!Info {
        const info = try read(arena, o);
        try info.check();
        return info;
    }

    /// Not checked yet.
    pub fn read(arena: Allocator, o: json.ObjectMap) Error!Info {
        return .{
            .name = try json.getString(o, "name"),
            .version = try json.getString(o, "version"),
            .arch = try json.getString(o, "arch"),
            .description = if (o.contains("description")) try json.getString(o, "description") else "",
            .system = try json.getBool(o, "system", false),
            .depends = if (o.contains("depends")) try parseDepends(arena, try json.getArray(o, "depends")) else &.{},
        };
    }

    /// The field for which `check` refuses it.
    pub fn refused(i: Info) enum { name, arch, version, description, depends } {
        if (!validName(i.name)) return .name;
        if (!validArch(i.arch)) return .arch;
        if (version.parse(i.version)) |_| {} else |_| return .version;
        var alone = i;
        alone.depends = &.{};
        return if (alone.check()) |_| .depends else |_| .description;
    }

    pub fn check(i: Info) Error!void {
        if (!validName(i.name) or !validArch(i.arch)) return error.InvalidManifest;
        _ = version.parse(i.version) catch return error.InvalidManifest;
        if (i.description.len > limits.max_description) return error.InvalidManifest;
        // It is printed on terminals.
        for (i.description) |c| if (c < 0x20 or c == 0x7f) return error.InvalidManifest;
        if (tar.hasHidden(i.description)) return error.InvalidManifest;
        if (i.depends.len > limits.max_depends) return error.InvalidManifest;
        for (i.depends, 0..) |d, n| {
            if (!validName(d.name) or std.mem.eql(u8, d.name, i.name)) return error.InvalidManifest;
            _ = version.Constraint.parse(d.version) catch return error.InvalidManifest;
            for (i.depends[0..n]) |e| if (std.mem.eql(u8, e.name, d.name)) return error.InvalidManifest;
        }
    }

    pub fn eql(a: Info, b: Info) bool {
        if (!std.mem.eql(u8, a.name, b.name) or !std.mem.eql(u8, a.version, b.version)) return false;
        if (!std.mem.eql(u8, a.arch, b.arch) or a.system != b.system) return false;
        if (!std.mem.eql(u8, a.description, b.description) or a.depends.len != b.depends.len) return false;
        for (a.depends, b.depends) |x, y|
            if (!std.mem.eql(u8, x.name, y.name) or !std.mem.eql(u8, x.version, y.version)) return false;
        return true;
    }

    pub fn fileName(i: Info, a: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}-{s}-{s}.zpk", .{ i.name, i.version, i.arch });
    }
};

fn parseDepends(arena: Allocator, list: []const json.Value) Error![]const Depend {
    if (list.len > limits.max_depends) return error.InvalidManifest;
    const out = try arena.alloc(Depend, list.len);
    for (list, out) |v, *d| {
        const o = try json.object(v);
        d.* = .{ .name = try json.getString(o, "name"), .version = try json.getString(o, "version") };
    }
    return out;
}

/// Lower-case letters, digits, "-", "_", "+" and ".", starting with a letter or digit.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > limits.max_name) return false;
    for (name, 0..) |c, i| switch (c) {
        'a'...'z', '0'...'9' => {},
        '-', '_', '+', '.' => if (i == 0) return false,
        else => return false,
    };
    return true;
}

pub fn validArch(arch: []const u8) bool {
    for ([_][]const u8{ "x86_64", "aarch64", "any" }) |a| if (std.mem.eql(u8, a, arch)) return true;
    return false;
}

pub const File = struct {
    path: []const u8,
    kind: tar.Kind,
    mode: u16,
    size: u64 = 0,
    sha256: ?[32]u8 = null,
    target: []const u8 = "",

    /// Regular files below etc/ are configuration: copied to /etc and left alone once edited.
    pub fn isConfig(f: File) bool {
        return f.kind == .file and std.mem.startsWith(u8, f.path, "etc/");
    }
};

pub const Manifest = struct {
    info: Info,
    /// In byte order of their paths, each path once, nothing below a file or link.
    files: []const File,

    pub fn parse(arena: Allocator, bytes: []const u8) Error!Manifest {
        if (bytes.len > limits.max_manifest) return error.InvalidManifest;
        const o = try json.object(try json.parse(arena, bytes));
        if (try json.getInt(o, "format", 1) != 1) return error.InvalidManifest;
        const list = try json.getArray(o, "files");
        if (list.len > limits.max_files) return error.InvalidManifest;
        const files = try arena.alloc(File, list.len);
        for (list, files) |v, *f| f.* = try parseFile(try json.object(v));
        const m: Manifest = .{ .info = try Info.parse(arena, o), .files = files };
        try m.check(arena);
        return m;
    }

    fn parseFile(o: json.ObjectMap) Error!File {
        const kind = std.meta.stringToEnum(tar.Kind, try json.getString(o, "type")) orelse return error.InvalidManifest;
        const mode_text = try json.getString(o, "mode");
        if (mode_text.len != 3) return error.InvalidManifest;
        for (mode_text) |c| if (c < '0' or c > '7') return error.InvalidManifest;
        return .{
            .path = try json.getString(o, "path"),
            .kind = kind,
            .mode = std.fmt.parseInt(u16, mode_text, 8) catch return error.InvalidManifest,
            .size = if (kind == .file) @intCast(try json.getInt(o, "size", 0)) else 0,
            .sha256 = if (kind == .file) try json.unhex(32, try json.getString(o, "sha256")) else null,
            .target = if (kind == .link) try json.getString(o, "target") else "",
        };
    }

    pub fn check(m: Manifest, scratch: Allocator) Error!void {
        try m.info.check();
        if (m.files.len > limits.max_files) return error.InvalidManifest;
        var kinds: std.array_hash_map.String(tar.Kind) = .empty;
        try kinds.ensureTotalCapacity(scratch, m.files.len);
        var total: u64 = 0;
        for (m.files, 0..) |f, i| {
            if (!tar.safePath(f.path) or !tar.fits(f.path, f.kind == .dir)) return error.InvalidManifest;
            if (std.mem.eql(u8, f.path, reserved) or std.mem.startsWith(u8, f.path, reserved ++ "/")) return error.InvalidManifest;
            if (f.kind == .link and !tar.safeLink(f.path, f.target)) return error.InvalidManifest;
            // zpkg itself has to be able to list a directory and to look into a file.
            if (f.kind == .file and f.mode & 0o400 == 0) return error.InvalidManifest;
            // What every directory gets when it is unpacked.
            if (f.kind == .dir and f.mode != 0o755) return error.InvalidManifest;
            if (f.isConfig() and f.size > limits.max_config) return error.InvalidManifest;
            if (i != 0 and std.mem.order(u8, m.files[i - 1].path, f.path) != .lt) return error.InvalidManifest;
            // Every directory is listed, before what is in it.
            if (std.mem.lastIndexOfScalar(u8, f.path, '/')) |s|
                if (kinds.get(f.path[0..s]) != .dir) return error.InvalidManifest;
            kinds.putAssumeCapacity(f.path, f.kind);
            total = std.math.add(u64, total, f.size) catch return error.InvalidManifest;
        }
        if (total > limits.max_package) return error.InvalidManifest;
    }

    pub fn encode(m: Manifest, arena: Allocator) Error![]u8 {
        try m.check(arena);
        const JsonFile = struct {
            path: []const u8,
            type: []const u8,
            mode: []const u8,
            size: ?u64 = null,
            sha256: ?[]const u8 = null,
            target: ?[]const u8 = null,
        };
        const files = try arena.alloc(JsonFile, m.files.len);
        for (m.files, files) |f, *j| j.* = .{
            .path = f.path,
            .type = @tagName(f.kind),
            .mode = try std.fmt.allocPrint(arena, "{o:0>3}", .{f.mode}),
            .size = if (f.kind == .file) f.size else null,
            .sha256 = if (f.sha256) |h| try arena.dupe(u8, &std.fmt.bytesToHex(h, .lower)) else null,
            .target = if (f.kind == .link) f.target else null,
        };
        return json.stringify(arena, .{
            .format = 1,
            .name = m.info.name,
            .version = m.info.version,
            .arch = m.info.arch,
            .description = m.info.description,
            .system = m.info.system,
            .depends = m.info.depends,
            .files = files,
        });
    }

    pub fn find(m: Manifest, path: []const u8) ?File {
        var lo: usize = 0;
        var hi = m.files.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            switch (std.mem.order(u8, m.files[mid].path, path)) {
                .eq => return m.files[mid],
                .lt => lo = mid + 1,
                .gt => hi = mid,
            }
        }
        return null;
    }
};
