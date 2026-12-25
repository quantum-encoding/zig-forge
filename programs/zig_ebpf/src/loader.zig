//! Puts an object file into the kernel: types, maps, global data, programs.

const std = @import("std");
const attach = @import("attach.zig");
const btf = @import("btf.zig");
const l = @import("linux.zig");
const object = @import("object.zig");
const section = @import("section.zig");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

pub const Error = l.LoadError || error{ BadBtf, BadObject, UnknownSection };

pub const Options = struct {
    /// Gets what the verifier says about the program it refuses.
    log: ?*l.Log = null,
    /// What is wrong with a program's CO-RE relocations.
    report: ?*object.Report = null,
    /// The types to fit the programs to, if not those of the running kernel.
    btf: ?*const btf.Btf = null,
};

/// The types of the running kernel.
pub fn kernelTypes(gpa: Allocator) Error!struct { bytes: []u8, btf: btf.Btf } {
    const fd: l.Fd = @intCast(try l.sys(linux.open("/sys/kernel/btf/vmlinux", .{ .CLOEXEC = true }, 0)));
    defer l.close(fd);
    const most = 64 << 20;
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(gpa);
    while (true) {
        try bytes.ensureUnusedCapacity(gpa, 1 << 20);
        const to = bytes.unusedCapacitySlice();
        const n = try l.sys(linux.read(fd, to.ptr, to.len));
        if (n == 0) break;
        bytes.items.len += n;
        if (bytes.items.len > most) return error.TooBig;
    }
    const all = try bytes.toOwnedSlice(gpa);
    errdefer gpa.free(all);
    return .{ .bytes = all, .btf = try btf.Btf.parse(gpa, all) };
}

pub const Loaded = struct {
    object: *const object.Object,
    /// As in `object.maps`.
    maps: []l.Map,
    /// As in `object.programs`.
    programs: []l.Prog,
    btf: ?l.Fd,

    /// Changes `o`: relocates it. To set a constant of the program, change `o.maps[i].data`
    /// first.
    pub fn load(gpa: Allocator, o: *object.Object, options: Options) Error!Loaded {
        if (o.needsRelocation()) {
            var unused: object.Report = .{};
            const report = options.report orelse &unused;
            if (options.btf) |t| try o.relocate(gpa, t, report) else {
                var k = try kernelTypes(gpa);
                defer {
                    k.btf.deinit(gpa);
                    gpa.free(k.bytes);
                }
                try o.relocate(gpa, &k.btf, report);
            }
        }

        const types: ?l.Fd = if (o.btf) |b| try l.loadBtf(b.bytes) else null;
        errdefer if (types) |fd| l.close(fd);

        const maps = try gpa.alloc(l.Map, o.maps.len);
        errdefer gpa.free(maps);
        var made: usize = 0;
        errdefer for (maps[0..made]) |m| m.close();
        for (o.maps, maps) |m, *to| {
            to.* = try create(m, types);
            made += 1;
            if (m.global) {
                // Without data it is all zeros, as the kernel made it.
                if (m.data) |d| {
                    if (d.len != m.value_size) return error.Invalid;
                    try to.update(&.{ 0, 0, 0, 0 }, d, .any);
                }
                if (m.read_only) try to.freeze();
            }
        }

        const fds = try gpa.alloc(l.Fd, maps.len);
        defer gpa.free(fds);
        for (fds, maps) |*fd, m| fd.* = m.fd;
        const programs = try gpa.alloc(l.Prog, o.programs.len);
        errdefer gpa.free(programs);
        var loaded: usize = 0;
        errdefer for (programs[0..loaded]) |p| p.close();
        for (o.programs, programs) |p, *to| {
            const s = section.parse(p.section) orelse return error.UnknownSection;
            to.* = try .load(gpa, p.code, fds, .{
                .name = p.name,
                .type = @enumFromInt(@intFromEnum(s.type)),
                .attach_type = if (s.attach) |a| @intFromEnum(a) else 0,
                .license = o.license,
                .btf_fd = types orelse 0,
                .func_info = p.func_info,
                .line_info = p.line_info,
            }, options.log);
            loaded += 1;
        }
        return .{ .object = o, .maps = maps, .programs = programs, .btf = types };
    }

    pub fn close(k: *Loaded, gpa: Allocator) void {
        for (k.programs) |p| p.close();
        for (k.maps) |m| m.close();
        if (k.btf) |fd| l.close(fd);
        gpa.free(k.programs);
        gpa.free(k.maps);
        k.* = undefined;
    }

    fn create(m: object.Map, types: ?l.Fd) l.Error!l.Map {
        var spec: l.MapSpec = .{
            .name = m.name,
            .type = @enumFromInt(m.type),
            .key_size = m.key_size,
            .value_size = m.value_size,
            .max_entries = m.max_entries,
            .flags = m.flags,
            .extra = m.extra,
        };
        const per_cpu_event = 4;
        if (m.type == per_cpu_event and m.max_entries == 0) spec.max_entries = try l.possibleCpus();
        if (types != null and m.value_type != 0) {
            spec.btf_fd = types.?;
            spec.btf_key_type = m.key_type;
            spec.btf_value_type = m.value_type;
            // Many types of map take no BTF; without it only tools show less.
            return l.Map.create(spec) catch |e| {
                if (e != error.Invalid and e != error.NotSupported) return e;
                spec.btf_fd = 0;
                spec.btf_key_type = 0;
                spec.btf_value_type = 0;
                return l.Map.create(spec);
            };
        }
        return l.Map.create(spec);
    }

    pub fn map(k: *const Loaded, name: []const u8) ?l.Map {
        for (k.object.maps, k.maps) |m, x| if (std.mem.eql(u8, m.name, name)) return x;
        return null;
    }

    pub fn program(k: *const Loaded, name: []const u8) ?l.Prog {
        for (k.object.programs, k.programs) |p, x| if (std.mem.eql(u8, p.name, name)) return x;
        return null;
    }

    pub const Where = struct {
        /// The number of a network interface, for "xdp" and "tcx/...".
        interface: ?u32 = null,
        /// An open cgroup directory, for "cgroup..." and "sockops".
        cgroup: ?l.Fd = null,
    };

    /// Attaches a program where its section says. "socket" and "tc" do not say it: use
    /// SO_ATTACH_BPF and `attach.Classifier`.
    pub fn attachProgram(k: *const Loaded, name: []const u8, where: Where) Error!attach.Link {
        const i = for (k.object.programs, 0..) |p, i| {
            if (std.mem.eql(u8, p.name, name)) break i;
        } else return error.NotFound;
        const p = k.programs[i];
        const s = section.parse(k.object.programs[i].section) orelse return error.UnknownSection;
        switch (s.type) {
            .xdp => return attach.xdp(p, where.interface orelse return error.Invalid, .any),
            .sched_cls => {
                const at = s.attach orelse return error.NotSupported;
                return attach.tcx(p, where.interface orelse return error.Invalid, if (at == .tcx_ingress) .ingress else .egress);
            },
            .tracepoint => {
                const slash = std.mem.indexOfScalar(u8, s.target, '/') orelse return error.NotFound;
                return attach.tracepoint(p, s.target[0..slash], s.target[slash + 1 ..]);
            },
            .raw_tracepoint => return attach.rawTracepoint(p, s.target),
            .kprobe => return attach.kprobe(p, s.target, .{ .ret = s.ret }),
            .socket_filter => return error.NotSupported,
            else => return attach.cgroup(p, where.cgroup orelse return error.Invalid, s.attach.?),
        }
    }
};
