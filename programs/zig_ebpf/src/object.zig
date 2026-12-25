//! Object files as clang makes them (-target bpf -g): programs, maps, global data, BTF and
//! CO-RE relocations. Nothing here talks to the kernel; loader.zig does.

const std = @import("std");
const btf = @import("btf.zig");
const core = @import("core_relo.zig");
const elf = @import("elf.zig");
const insn = @import("insn.zig");
const max_insns = @import("asm.zig").max_insns;
const Btf = btf.Btf;
const Insn = insn.Insn;
const Allocator = std.mem.Allocator;

pub const Problem = enum {
    not_an_object,
    bad_btf,
    bad_btf_ext,
    no_btf_for_maps,
    old_maps,
    bad_map,
    inner_map,
    too_many_maps,
    bad_relocation,
    rela,
    external,
    bad_function,
    call_outside,
    too_many_insns,
    bad_core,
    core_wrong_insn,
    core_ambiguous,
    core_unsupported,
    core_complex,
    too_many_programs,
    too_many_records,

    pub fn text(p: Problem) []const u8 {
        return switch (p) {
            .not_an_object => "this is not a little-endian BPF object file, or a damaged one",
            .bad_btf => "the type information (.BTF) is damaged",
            .bad_btf_ext => "the line information or relocations (.BTF.ext) are damaged",
            .no_btf_for_maps => "maps are described by types; compile with -g",
            .old_maps => "maps in a section \"maps\" are the form that libbpf 1.0 gave up; use SEC(\".maps\")",
            .bad_map => "the definition of the map is not understood",
            .inner_map => "maps in maps are not supported",
            .too_many_maps => "there are more than 64 maps",
            .bad_relocation => "a relocation does not fit its instruction",
            .rela => "relocations with addends (SHT_RELA) are not what clang writes for BPF",
            .external => "this is not in the file; kernel symbols, kfuncs and Kconfig values are not supported",
            .bad_function => "the function's place or size makes no sense",
            .call_outside => "the call leads to the middle of a function or to none",
            .too_many_insns => "a program can have 1,000,000 instructions at most",
            .bad_core => "a CO-RE relocation is damaged",
            .core_wrong_insn => "a CO-RE relocation is about an instruction that has another number in it, or no room for the new one",
            .core_ambiguous => "the kernel has different types of this name",
            .core_complex => "the types are too entangled to compare",
            .too_many_programs => "there are more than 1024 programs",
            .too_many_records => "the programs have too many line numbers and relocations together",
            .core_unsupported => "this kind of CO-RE relocation (bpf_core_type_matches) is not supported",
        };
    }
};

/// Why `open` failed, and the name of the program, map or symbol.
pub const Report = struct {
    problem: Problem = .not_an_object,
    name: []const u8 = "",
};

pub const Error = error{ BadObject, OutOfMemory };

pub const max_maps = 64;
pub const max_programs = 1024;
/// Instructions in all programs of a file together. Functions that several programs call are
/// counted, and copied, for each.
pub const max_linked = 8 * max_insns;
/// Records about functions, lines and relocations in all programs together, counted the same way.
pub const max_records = 4 << 20;

pub const Map = struct {
    name: []const u8,
    /// As in the kernel's `enum bpf_map_type`.
    type: u32,
    key_size: u32 = 0,
    value_size: u32 = 0,
    max_entries: u32 = 0,
    flags: u32 = 0,
    extra: u64 = 0,
    key_type: btf.Id = 0,
    value_type: btf.Id = 0,
    /// LIBBPF_PIN_BY_NAME was asked for. The caller has to do it.
    pinned: bool = false,
    /// For a section of global variables, which is an array of one entry: its contents, or
    /// null for zeros.
    data: ?[]const u8 = null,
    /// Constants: to be frozen when `data` is in.
    read_only: bool = false,
    /// A section, not a map that the program declared.
    global: bool = false,
};

pub const Program = struct {
    name: []const u8,
    /// Such as "xdp" or "tracepoint/syscalls/sys_enter_openat".
    section: []const u8,
    /// All functions it needs, itself first. Maps are `map_idx`, in the order of
    /// `Object.maps`.
    code: []Insn,
    relocations: []core.Relocation,
    func_info: [][2]u32,
    line_info: [][4]u32,
};

pub const Object = struct {
    arena: std.heap.ArenaAllocator.State,
    license: [:0]const u8,
    maps: []Map,
    programs: []Program,
    btf: ?Btf,

    /// Keeps references to `bytes`.
    pub fn open(gpa: Allocator, bytes: []const u8, report: *Report) Error!Object {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        var o: Opener = .{ .gpa = arena.allocator(), .report = report, .elf = undefined };
        const license = try o.run(bytes);
        return .{ .arena = arena.state, .license = license, .maps = o.maps.items, .programs = o.programs.items, .btf = o.btf };
    }

    pub fn close(o: *Object, gpa: Allocator) void {
        o.arena.promote(gpa).deinit();
        o.* = undefined;
    }

    pub fn program(o: *const Object, name: []const u8) ?*Program {
        for (o.programs) |*p| if (std.mem.eql(u8, p.name, name)) return p;
        return null;
    }

    pub fn map(o: *const Object, name: []const u8) ?*Map {
        for (o.maps) |*m| if (std.mem.eql(u8, m.name, name)) return m;
        return null;
    }

    /// Fits all programs to the types of a kernel. After that there is nothing left to relocate,
    /// so a second call changes nothing. After an error the object is of no use.
    pub fn relocate(o: *Object, gpa: Allocator, target: *const Btf, report: *Report) Error!void {
        const local = if (o.btf) |*b| b else return;
        var r = try core.Relocator.init(gpa, local, target);
        defer r.deinit();
        for (o.programs) |*p| {
            for (p.relocations) |x| {
                _ = r.apply(p.code, x) catch |e| {
                    report.* = .{ .name = p.name, .problem = switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.BadRelocation => .bad_core,
                        error.WrongInstruction => .core_wrong_insn,
                        error.Ambiguous => .core_ambiguous,
                        error.Unsupported => .core_unsupported,
                        error.TooComplex => .core_complex,
                    } };
                    return error.BadObject;
                };
            }
            p.relocations = &.{};
        }
    }

    pub fn needsRelocation(o: *const Object) bool {
        for (o.programs) |p| if (p.relocations.len != 0) return true;
        return false;
    }
};

const Function = struct {
    name: []const u8,
    section: u16,
    /// In instructions from the start of the section.
    start: u32,
    len: u32,
    global: bool,
};

/// One instruction that refers to a symbol.
const Ref = struct { at: u32, type: u32, symbol: u32 };

const Code = struct { insns: []Insn = &.{}, refs: []Ref = &.{}, name: []const u8 = "" };

const Opener = struct {
    gpa: Allocator,
    report: *Report,
    elf: elf.Elf,
    btf: ?Btf = null,
    maps: std.ArrayList(Map) = .empty,
    programs: std.ArrayList(Program) = .empty,
    functions: std.ArrayList(Function) = .empty,
    /// For each section.
    code: []Code = &.{},
    /// The map that a section of global data became.
    data_map: []?u32 = &.{},
    /// Values by section and name.
    symbols: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    sections: std.StringHashMapUnmanaged(usize) = .empty,
    /// Where each function is in the program that is being linked; all null between programs.
    place: []?u32 = &.{},
    /// Instructions in all programs so far.
    linked: usize = 0,
    /// Records in all programs so far.
    records: usize = 0,
    maps_section: usize = 0,
    /// Offset in the maps section, for each map declared there.
    map_at: std.ArrayList(u64) = .empty,
    func_info: []Info(2) = &.{},
    line_info: []Info(4) = &.{},
    core_info: []Info(4) = &.{},

    /// Records of .BTF.ext. The first number is the byte in the section.
    fn Info(comptime n: usize) type {
        return struct { section: usize, words: [n]u32 };
    }

    fn fail(o: *Opener, p: Problem, name: []const u8) error{BadObject} {
        o.report.* = .{ .problem = p, .name = name };
        return error.BadObject;
    }

    fn section(o: *Opener, i: usize) Error!elf.Section {
        return o.elf.section(i) catch return o.fail(.not_an_object, "");
    }

    fn symbol(o: *Opener, i: usize) Error!elf.Symbol {
        return o.elf.symbol(i) catch return o.fail(.not_an_object, "");
    }

    fn run(o: *Opener, bytes: []const u8) Error![:0]const u8 {
        o.elf = elf.Elf.parse(bytes) catch return o.fail(.not_an_object, "");
        const n = o.elf.sectionCount();
        o.code = try o.gpa.alloc(Code, n);
        @memset(o.code, .{});
        o.data_map = try o.gpa.alloc(?u32, n);
        @memset(o.data_map, null);
        try o.readSymbols();
        for (1..n) |i| {
            const g = try o.sections.getOrPut(o.gpa, (try o.section(i)).name);
            if (!g.found_existing) g.value_ptr.* = i;
        }
        var license: [:0]const u8 = "";
        var ext: ?[]const u8 = null;
        for (1..n) |i| {
            const s = try o.section(i);
            if (std.mem.eql(u8, s.name, "license")) {
                license = try o.gpa.dupeSentinel(u8, std.mem.sliceTo(s.data, 0), 0);
            } else if (std.mem.eql(u8, s.name, ".BTF")) {
                try o.readBtf(s.data);
            } else if (std.mem.eql(u8, s.name, ".BTF.ext")) {
                ext = s.data;
            } else if (std.mem.eql(u8, s.name, ".maps")) {
                o.maps_section = i;
            } else if (std.mem.eql(u8, s.name, "maps")) {
                return o.fail(.old_maps, s.name);
            } else if (s.type == elf.Section.progbits and s.flags & elf.Section.flag_exec != 0) {
                if (s.data.len % 8 != 0 or s.data.len / 8 > max_insns) return o.fail(.bad_function, s.name);
                const insns = try o.gpa.alloc(Insn, s.data.len / 8);
                o.code[i] = .{ .insns = insn.fromBytes(s.data, insns).?, .name = s.name };
            }
        }
        if (ext) |e| try o.readExt(e);
        if (o.maps_section != 0) try o.readMaps();
        for (1..n) |i| try o.readData(i);
        for (1..n) |i| try o.readRelocations(i);
        try o.readFunctions();
        o.place = try o.gpa.alloc(?u32, o.functions.items.len);
        @memset(o.place, null);
        for (o.functions.items, 0..) |f, i| {
            if (f.global and !std.mem.eql(u8, o.code[f.section].name, ".text")) try o.link(i);
        }
        return license;
    }

    /// A copy, with the places of variables that only the linker knows.
    fn readBtf(o: *Opener, data: []const u8) Error!void {
        if (o.btf != null) return o.fail(.bad_btf, "");
        const copy = try o.gpa.dupe(u8, data);
        var b = Btf.parse(o.gpa, copy) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else o.fail(.bad_btf, "");
        // Names outlive this object in reports, so they come from the caller's bytes.
        b.strings = data[@intFromPtr(b.strings.ptr) - @intFromPtr(copy.ptr) ..][0..b.strings.len];
        o.btf = b;
        const types = copy[@intFromPtr(b.types.ptr) - @intFromPtr(copy.ptr) ..];
        for (1..b.offsets.len) |id| {
            const t = b.get(@intCast(id));
            if (t.kind != .datasec) continue;
            const i = o.sectionByName(t.name) orelse continue;
            const at = b.offsets[id];
            const s = try o.section(i);
            std.mem.writeInt(u32, types[at + 8 ..][0..4], std.math.cast(u32, s.size) orelse return o.fail(.bad_btf, t.name), .little);
            for (0..t.len) |v| {
                const name = b.get(b.variable(t, v).type).name;
                const place = o.symbolIn(i, name) orelse continue;
                std.mem.writeInt(u32, types[at + 12 + v * 12 + 4 ..][0..4], std.math.cast(u32, place) orelse return o.fail(.bad_btf, name), .little);
            }
        }
    }

    fn sectionByName(o: *const Opener, name: []const u8) ?usize {
        return o.sections.get(name);
    }

    fn symbolIn(o: *const Opener, sec: usize, name: []const u8) ?u64 {
        return o.symbols.get(symbolKey(sec, name));
    }

    fn symbolKey(sec: usize, name: []const u8) u64 {
        return std.hash.Wyhash.hash(sec, name);
    }

    fn readSymbols(o: *Opener) Error!void {
        for (0..o.elf.symbolCount()) |i| {
            const s = try o.symbol(i);
            if (s.section == 0 or s.type == 3) continue;
            const g = try o.symbols.getOrPut(o.gpa, symbolKey(s.section, s.name));
            if (!g.found_existing) g.value_ptr.* = s.value;
        }
    }

    fn readExt(o: *Opener, d: []const u8) Error!void {
        const bad = Problem.bad_btf_ext;
        if (d.len < 24 or std.mem.readInt(u16, d[0..2], .little) != 0xeb9f or d[2] != 1) return o.fail(bad, "");
        const head = std.mem.readInt(u32, d[4..8], .little);
        if (head < 24 or head > d.len) return o.fail(bad, "");
        o.func_info = try o.readInfo(2, d, head, 8);
        o.line_info = try o.readInfo(4, d, head, 16);
        if (head >= 32) o.core_info = try o.readInfo(4, d, head, 24);
    }

    fn readInfo(o: *Opener, comptime n: usize, d: []const u8, head: u32, field: usize) Error![]Info(n) {
        const bad = Problem.bad_btf_ext;
        const off = std.mem.readInt(u32, d[field..][0..4], .little);
        const len = std.mem.readInt(u32, d[field + 4 ..][0..4], .little);
        if (len == 0) return &.{};
        const b = o.btf orelse return o.fail(bad, "");
        const all = d[head..];
        if (off > all.len or len > all.len - off or len < 4) return o.fail(bad, "");
        var rest = all[off..][0..len];
        const size = std.mem.readInt(u32, rest[0..4], .little);
        if (size < n * 4 or size % 4 != 0) return o.fail(bad, "");
        rest = rest[4..];
        var out: std.ArrayList(Info(n)) = .empty;
        while (rest.len != 0) {
            if (rest.len < 8) return o.fail(bad, "");
            const name = b.string(std.mem.readInt(u32, rest[0..4], .little)) orelse return o.fail(bad, "");
            const count = std.mem.readInt(u32, rest[4..8], .little);
            rest = rest[8..];
            if (count > rest.len / size) return o.fail(bad, name);
            const sec = o.sectionByName(name) orelse return o.fail(bad, name);
            for (0..count) |_| {
                var r: Info(n) = .{ .section = sec, .words = undefined };
                for (&r.words, 0..) |*w, k| w.* = std.mem.readInt(u32, rest[k * 4 ..][0..4], .little);
                if (r.words[0] % 8 != 0) return o.fail(bad, name);
                try out.append(o.gpa, r);
                rest = rest[size..];
            }
        }
        std.mem.sort(Info(n), out.items, {}, struct {
            fn less(_: void, x: Info(n), y: Info(n)) bool {
                return if (x.section != y.section) x.section < y.section else x.words[0] < y.words[0];
            }
        }.less);
        return out.items;
    }

    fn addMap(o: *Opener, m: Map) Error!void {
        if (o.maps.items.len == max_maps) return o.fail(.too_many_maps, m.name);
        try o.maps.append(o.gpa, m);
    }

    /// Each variable in the section describes a map by the types of its members.
    fn readMaps(o: *Opener) Error!void {
        const b = &(o.btf orelse return o.fail(.no_btf_for_maps, ""));
        const sec = b.get(b.find(.datasec, ".maps") orelse return o.fail(.no_btf_for_maps, ""));
        for (0..sec.len) |i| {
            const v = b.variable(sec, i);
            const name = b.get(v.type).name;
            const at = o.symbolIn(o.maps_section, name) orelse return o.fail(.bad_map, name);
            const id = b.resolve(b.get(v.type).size_or_type) orelse return o.fail(.bad_map, name);
            const t = b.get(id);
            if (t.kind != .@"struct") return o.fail(.bad_map, name);
            var m: Map = .{ .name = name, .type = 0 };
            for (0..t.len) |k| try o.mapMember(b, &m, b.member(t, k));
            if (m.type == 0) return o.fail(.bad_map, name);
            try o.addMap(m);
            try o.map_at.append(o.gpa, at);
        }
    }

    fn mapMember(o: *Opener, b: *const Btf, m: *Map, x: btf.Member) Error!void {
        const Known = enum { type, key, value, key_size, value_size, max_entries, map_flags, map_extra, numa_node, pinning, values };
        const known = std.meta.stringToEnum(Known, x.name) orelse return o.fail(.bad_map, m.name);
        if (known == .values) return o.fail(.inner_map, m.name);
        // All are pointers: to the type itself, or to an array with the number as its length.
        const p = b.get(b.resolve(x.type) orelse return o.fail(.bad_map, m.name));
        if (p.kind != .ptr) return o.fail(.bad_map, m.name);
        switch (known) {
            .key, .value => {
                const size = b.size(p.size_or_type) orelse return o.fail(.bad_map, m.name);
                const to, const id = if (known == .key) .{ &m.key_size, &m.key_type } else .{ &m.value_size, &m.value_type };
                if (to.* != 0 and to.* != size) return o.fail(.bad_map, m.name);
                to.* = size;
                id.* = p.size_or_type;
                return;
            },
            else => {},
        }
        const a = b.get(b.resolve(p.size_or_type) orelse return o.fail(.bad_map, m.name));
        if (a.kind != .array) return o.fail(.bad_map, m.name);
        const n = b.array(a).len;
        switch (known) {
            .type => m.type = n,
            .key_size, .value_size => {
                const to = if (known == .key_size) &m.key_size else &m.value_size;
                if (to.* != 0 and to.* != n) return o.fail(.bad_map, m.name);
                to.* = n;
            },
            .max_entries => m.max_entries = n,
            .map_flags => m.flags = n,
            .map_extra => m.extra = n,
            .pinning => m.pinned = n == 1,
            // Where the memory is does not change what the program does.
            .numa_node => {},
            .key, .value, .values => unreachable,
        }
    }

    fn readData(o: *Opener, i: usize) Error!void {
        const s = try o.section(i);
        const constant = std.mem.startsWith(u8, s.name, ".rodata");
        if (!constant and !std.mem.startsWith(u8, s.name, ".data") and !std.mem.startsWith(u8, s.name, ".bss")) return;
        if (s.size == 0) return;
        const array = 2;
        const mmapable = 0x400;
        const read_only_for_programs = 0x80;
        o.data_map[i] = @intCast(o.maps.items.len);
        try o.addMap(.{
            .name = s.name,
            .type = array,
            .key_size = 4,
            .value_size = std.math.cast(u32, s.size) orelse return o.fail(.bad_map, s.name),
            .max_entries = 1,
            .flags = mmapable | @as(u32, if (constant) read_only_for_programs else 0),
            .data = if (s.type == elf.Section.nobits) null else s.data,
            .read_only = constant,
            .global = true,
        });
    }

    fn readRelocations(o: *Opener, i: usize) Error!void {
        const s = try o.section(i);
        if (s.type != elf.Section.rel and s.type != elf.Section.rela) return;
        if (s.info >= o.code.len) return o.fail(.not_an_object, "");
        const c = &o.code[s.info];
        // Those in debug information and in .maps say nothing that is not known.
        if (c.name.len == 0) return;
        if (s.type == elf.Section.rela) return o.fail(.rela, c.name);
        const refs = try o.gpa.alloc(Ref, elf.Elf.relCount(s));
        for (refs, 0..) |*r, k| {
            const x = elf.Elf.relocation(s, k);
            if (x.offset % 8 != 0 or x.offset / 8 >= c.insns.len) return o.fail(.bad_relocation, c.name);
            r.* = .{ .at = @intCast(x.offset / 8), .type = x.type, .symbol = x.symbol };
        }
        std.mem.sort(Ref, refs, {}, struct {
            fn less(_: void, a: Ref, b: Ref) bool {
                return a.at < b.at;
            }
        }.less);
        if (c.refs.len != 0) return o.fail(.bad_relocation, c.name);
        c.refs = refs;
    }

    fn readFunctions(o: *Opener) Error!void {
        for (0..o.elf.symbolCount()) |i| {
            const s = try o.symbol(i);
            if (s.type != 2 or s.section == 0) continue;
            if (s.section >= o.code.len) return o.fail(.bad_function, s.name);
            const n = o.code[s.section].insns.len;
            if (s.value % 8 != 0 or s.size % 8 != 0 or s.size == 0 or s.value / 8 > n or s.size / 8 > n - s.value / 8) return o.fail(.bad_function, s.name);
            try o.functions.append(o.gpa, .{
                .name = s.name,
                .section = s.section,
                .start = @intCast(s.value / 8),
                .len = @intCast(s.size / 8),
                .global = s.bind != 0,
            });
        }
        const all = o.functions.items;
        std.mem.sort(Function, all, {}, before);
        // Two names for one place, or one function inside another, is nothing that clang does.
        for (all[0..all.len -| 1], all[@min(1, all.len)..]) |a, b| {
            if (a.section == b.section and b.start < a.start + a.len) return o.fail(.bad_function, b.name);
        }
    }

    fn before(_: void, a: Function, b: Function) bool {
        return if (a.section != b.section) a.section < b.section else a.start < b.start;
    }

    /// The function that has this instruction. They are in order.
    fn functionWith(o: *const Opener, sec: usize, at: u32) ?usize {
        const all = o.functions.items;
        var lo: usize = 0;
        var hi: usize = all.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (all[mid].section < sec or (all[mid].section == sec and all[mid].start <= at)) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const f = all[lo - 1];
        return if (f.section == sec and at - f.start < f.len) lo - 1 else null;
    }

    fn functionAt(o: *const Opener, sec: usize, start: i64) ?usize {
        const at = std.math.cast(u32, start) orelse return null;
        const i = o.functionWith(sec, at) orelse return null;
        return if (o.functions.items[i].start == at) i else null;
    }

    /// Puts a program together: its function, then every function that is called, once each.
    fn link(o: *Opener, main: usize) Error!void {
        const all = o.functions.items;
        var code: std.ArrayList(Insn) = .empty;
        var list: std.ArrayList(usize) = .empty;
        if (o.programs.items.len == max_programs) return o.fail(.too_many_programs, all[main].name);
        const place = o.place;
        // Depth first, as libbpf does it, so that the results can be compared.
        const Cursor = struct { function: usize, at: u32 = 0, refs: []const Ref };
        var stack: std.ArrayList(Cursor) = .empty;
        var new: ?usize = main;
        while (true) {
            if (new) |g| {
                const f = all[g];
                if (code.items.len + f.len > max_insns or o.linked + f.len > max_linked) return o.fail(.too_many_insns, all[main].name);
                o.linked += f.len;
                place[g] = @intCast(code.items.len);
                try code.appendSlice(o.gpa, o.code[f.section].insns[f.start..][0..f.len]);
                try list.append(o.gpa, g);
                try stack.append(o.gpa, .{ .function = g, .refs = o.refsFrom(f.section, f.start) });
                new = null;
            }
            if (stack.items.len == 0) break;
            const c = &stack.items[stack.items.len - 1];
            const f = all[c.function];
            const here = f.start + c.at;
            // One for the second half of a 64-bit immediate, or a second one for an instruction,
            // would be left behind.
            if (c.refs.len != 0 and c.refs[0].at < here) return o.fail(.bad_relocation, f.name);
            if (c.at == f.len) {
                _ = stack.pop();
                continue;
            }
            const ref: ?Ref = if (c.refs.len != 0 and c.refs[0].at == here) c.refs[0] else null;
            if (ref != null) c.refs = c.refs[1..];
            const from = code.items[place[c.function].? + c.at ..][0 .. f.len - c.at];
            const i = &from[0];
            c.at += 1;
            if (i.code == 0x18) {
                c.at += 1;
                // Only a relocation may make the address of a function, or `place` below would
                // be asked for one that is none.
                // Nor may a file name a map by a descriptor of the process that loads it.
                if (from.len < 2 or i.src != .r0) return o.fail(.bad_relocation, f.name);
            }
            const to = if (ref) |r| try o.refer(f, from, r) else if (i.code == 0x85 and i.src == .r1)
                o.functionAt(f.section, @as(i64, here) + 1 + i.imm) orelse return o.fail(.call_outside, f.name)
            else
                continue;
            // The number of the function for now; its place comes below.
            const g = to orelse continue;
            i.imm = @intCast(g);
            if (place[g] == null) new = g;
        }
        var at: usize = 0;
        while (at < code.items.len) : (at += 1) {
            const i = &code.items[at];
            const call = i.code == 0x85 and i.src == .r1;
            const address = i.code == 0x18 and i.src == .r4;
            if (call or address) i.imm = @as(i32, @intCast(place[@intCast(i.imm)].?)) - @as(i32, @intCast(at)) - 1;
            if (i.code == 0x18) at += 1;
        }

        const lists = .{ o.func_info, o.line_info, o.core_info };
        var counts: [3]usize = @splat(0);
        for (list.items) |g| inline for (lists, &counts) |l, *n| {
            n.* += within(l, all[g]).len;
        };
        const records = counts[0] + counts[1] + counts[2];
        if (records > max_records - o.records) return o.fail(.too_many_records, all[main].name);
        o.records += records;
        var func_info: std.ArrayList([2]u32) = try .initCapacity(o.gpa, counts[0]);
        var line_info: std.ArrayList([4]u32) = try .initCapacity(o.gpa, counts[1]);
        var relocations: std.ArrayList(core.Relocation) = try .initCapacity(o.gpa, counts[2]);
        // The kernel wants them in order, which both the functions and their records are.
        for (list.items) |g| {
            const f = all[g];
            const to = place[g].?;
            for (within(o.func_info, f)) |x| {
                if (x.words[0] / 8 == f.start) try func_info.append(o.gpa, .{ to, x.words[1] });
            }
            for (within(o.line_info, f)) |x| {
                try line_info.append(o.gpa, .{ to + (x.words[0] / 8 - f.start), x.words[1], x.words[2], x.words[3] });
            }
            for (within(o.core_info, f)) |x| try relocations.append(o.gpa, .{
                .at = to + (x.words[0] / 8 - f.start),
                .type = x.words[1],
                .access = o.btf.?.string(x.words[2]) orelse return o.fail(.bad_core, all[main].name),
                .kind = std.enums.fromInt(core.Kind, x.words[3]) orelse return o.fail(.bad_core, all[main].name),
            });
        }
        // It wants one for every function or none.
        if (func_info.items.len != list.items.len) func_info.clearRetainingCapacity();
        for (list.items) |g| place[g] = null;
        try o.programs.append(o.gpa, .{
            .name = all[main].name,
            .section = o.code[all[main].section].name,
            .code = code.items,
            .relocations = relocations.items,
            .func_info = func_info.items,
            .line_info = line_info.items,
        });
    }

    /// The records about the instructions of a function, of a list that is in order.
    fn within(list: anytype, f: Function) @TypeOf(list) {
        const T = std.meta.Elem(@TypeOf(list));
        const from = lowerBound(T, list, f.section, f.start);
        return list[from..][0..lowerBound(T, list[from..], f.section, f.start + f.len)];
    }

    fn lowerBound(comptime T: type, list: []const T, sec: usize, at: u32) usize {
        var lo: usize = 0;
        var hi: usize = list.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const x = list[mid];
            if (x.section < sec or (x.section == sec and x.words[0] / 8 < at)) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    fn refsFrom(o: *const Opener, sec: usize, start: u32) []const Ref {
        const refs = o.code[sec].refs;
        var lo: usize = 0;
        var hi: usize = refs.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (refs[mid].at < start) lo = mid + 1 else hi = mid;
        }
        return refs[lo..];
    }

    /// What the first of these instructions means with its relocation. Returns the function,
    /// if it is one.
    fn refer(o: *Opener, f: Function, code: []Insn, r: Ref) Error!?usize {
        const i = &code[0];
        const wide = i.code == 0x18;
        const s = try o.symbol(r.symbol);
        const R_64_64 = 1;
        const R_64_32 = 10;
        if (s.section == 0) return o.fail(.external, s.name);
        if (s.section >= o.code.len) return o.fail(.bad_relocation, f.name);
        if (r.type == R_64_32) {
            if (i.code != 0x85 or i.src != .r1) return o.fail(.bad_relocation, f.name);
            const to = @as(i64, @intCast(s.value / 8)) + i.imm + 1;
            return o.functionAt(s.section, to) orelse o.fail(.call_outside, f.name);
        }
        if (r.type != R_64_64 or !wide) return o.fail(.bad_relocation, f.name);
        const addend: u32 = @bitCast(i.imm);
        const offset = std.math.add(u64, s.value, addend) catch return o.fail(.bad_relocation, f.name);
        const second = &code[1];
        if (o.code[s.section].name.len != 0) {
            i.src = .r4;
            second.imm = 0;
            if (offset % 8 != 0) return o.fail(.call_outside, f.name);
            return o.functionAt(s.section, @intCast(offset / 8)) orelse o.fail(.call_outside, f.name);
        }
        if (s.section == o.maps_section) {
            const n = std.mem.indexOfScalar(u64, o.map_at.items, offset) orelse return o.fail(.bad_relocation, s.name);
            i.src = .r5;
            i.imm = @intCast(n);
            second.imm = 0;
            return null;
        }
        const n = o.data_map[s.section] orelse return o.fail(.bad_relocation, s.name);
        if (offset >= o.maps.items[n].value_size) return o.fail(.bad_relocation, s.name);
        i.src = .r6;
        i.imm = @intCast(n);
        second.imm = @bitCast(@as(u32, @intCast(offset)));
        return null;
    }
};
