//! CO-RE: fits a program to the types of the kernel it is loaded into. The compiler records
//! which field, type or enumerator an instruction is about; here it is looked up by name in
//! the kernel's BTF, and the number in the instruction is replaced.
//! (Documentation/bpf/llvm_reloc.rst)

const std = @import("std");
const btf = @import("btf.zig");
const insn = @import("insn.zig");
const Btf = btf.Btf;
const Id = btf.Id;
const Insn = insn.Insn;
const Allocator = std.mem.Allocator;

pub const Kind = enum(u32) {
    field_byte_offset = 0,
    field_byte_size = 1,
    field_exists = 2,
    field_signed = 3,
    field_lshift_u64 = 4,
    field_rshift_u64 = 5,
    type_id_local = 6,
    type_id_target = 7,
    type_exists = 8,
    type_size = 9,
    enumval_exists = 10,
    enumval_value = 11,
    type_matches = 12,

    fn onType(k: Kind) bool {
        return switch (k) {
            .type_id_local, .type_id_target, .type_exists, .type_size, .type_matches => true,
            else => false,
        };
    }

    fn onEnum(k: Kind) bool {
        return k == .enumval_exists or k == .enumval_value;
    }
};

pub const Relocation = struct {
    /// Which instruction.
    at: usize,
    type: Id,
    /// "0:1:2": the way from the type to the field.
    access: []const u8,
    kind: Kind,
};

pub const Error = error{
    /// The record does not fit the program's own types.
    BadRelocation,
    /// `max_work` was not enough.
    TooComplex,
    /// The instruction has not the number that the compiler says it has.
    WrongInstruction,
    /// The kernel has several types of this name, and they give different answers.
    Ambiguous,
    /// `type_matches`, which this does not implement.
    Unsupported,
    OutOfMemory,
};

/// The call that replaces an instruction whose field the kernel does not have, or has in a size
/// that the instruction cannot be changed to. The verifier refuses it only if it can be
/// reached, so a program can test with `field_exists` first.
/// libbpf uses the same number.
pub const poison = 0xbad2310;

/// What happened to a relocation.
pub const Outcome = union(enum) { value: u64, poisoned };

/// Relocating a program with a thousand relocations to a whole kernel takes about a million.
pub const max_work = 1 << 28;
const max_steps = 64;
const max_depth = 32;

/// The part of a name before "___": what follows tells local variants apart.
pub fn essential(name: []const u8) []const u8 {
    const at = std.mem.lastIndexOf(u8, name, "___") orelse return name;
    return if (at == 0 or at + 3 == name.len) name else name[0..at];
}

const Step = struct {
    /// Null for a step into an array.
    name: ?[]const u8,
    /// Of the struct or union with that member.
    in: Id,
    index: u32,
};

const Spec = struct {
    btf: *const Btf,
    steps: [max_steps]Step = undefined,
    n: usize = 0,
    /// What the steps lead to, qualifiers and all.
    type: Id = 0,
    bits: u64 = 0,
    /// The last member, when it is one.
    member: ?btf.Member = null,

    fn push(s: *Spec, step: Step) error{TooDeep}!void {
        if (s.n == max_steps) return error.TooDeep;
        s.steps[s.n] = step;
        s.n += 1;
    }

    fn array(s: *Spec, element: Id, index: u32) error{ TooDeep, NoSize }!void {
        const size = s.btf.size(element) orelse return error.NoSize;
        try s.push(.{ .name = null, .in = element, .index = index });
        s.bits +|= @as(u64, index) *| size *| 8;
        s.type = element;
        s.member = null;
        // Far more than any type has; no sum below can overflow.
        if (s.bits >= 1 << 40) return error.NoSize;
    }

    /// The steps are few and offsets have 32 bits, so the sum stays far from overflowing.
    fn into(s: *Spec, in: Id, index: u32, m: btf.Member) error{TooDeep}!void {
        try s.push(.{ .name = m.name, .in = in, .index = index });
        s.bits += m.bit_offset;
        s.type = m.type;
        s.member = m;
    }

    /// An array at the end of its struct with no length, or 1, can be longer than it says.
    fn isOpen(s: *const Spec, a: btf.Array) bool {
        if (a.len > 1 or s.n == 0) return false;
        const last = s.steps[s.n - 1];
        // An array has no members, so this is never so for a step into one.
        const t = s.btf.get(last.in);
        return t.len != 0 and last.index == t.len - 1;
    }
};

pub const Relocator = struct {
    gpa: Allocator,
    local: *const Btf,
    target: *const Btf,
    /// Types of the target that have a name, by the hash of kind and essential name.
    names: std.AutoHashMapUnmanaged(u64, std.ArrayList(Id)) = .empty,
    /// Types and members that may still be looked at, and characters compared. Types can share
    /// parts in a way that has far more paths than types.
    work: usize = max_work,

    pub fn init(gpa: Allocator, local: *const Btf, target: *const Btf) Allocator.Error!Relocator {
        var r: Relocator = .{ .gpa = gpa, .local = local, .target = target };
        errdefer r.deinit();
        for (1..target.offsets.len) |i| {
            const t = target.get(@intCast(i));
            if (t.name.len == 0) continue;
            const g = try r.names.getOrPut(gpa, key(t));
            if (!g.found_existing) g.value_ptr.* = .empty;
            try g.value_ptr.append(gpa, @intCast(i));
        }
        return r;
    }

    pub fn deinit(r: *Relocator) void {
        var it = r.names.valueIterator();
        while (it.next()) |l| l.deinit(r.gpa);
        r.names.deinit(r.gpa);
        r.* = undefined;
    }

    fn key(t: btf.Type) u64 {
        const kind: btf.Kind = if (t.kind == .enum64) .@"enum" else t.kind;
        return std.hash.Wyhash.hash(@intFromEnum(kind), essential(t.name));
    }

    /// Types of the target with the kind and essential name of `t`.
    fn candidates(r: *const Relocator, t: btf.Type) []const Id {
        return if (r.names.get(key(t))) |l| l.items else &.{};
    }

    /// For one thing with a text of this length.
    fn spend(r: *Relocator, text: usize) error{TooComplex}!void {
        r.work = std.math.sub(usize, r.work, 1 + text) catch return error.TooComplex;
    }

    fn isCandidate(r: *const Relocator, t: btf.Type, id: Id) bool {
        const u = r.target.get(id);
        return sameKind(t.kind, u.kind) and std.mem.eql(u8, essential(t.name), essential(u.name));
    }

    /// Changes the instruction the relocation is about.
    pub fn apply(r: *Relocator, code: []Insn, relo: Relocation) Error!Outcome {
        if (relo.at >= code.len or !r.local.has(relo.type)) return error.BadRelocation;
        try r.spend(relo.access.len);
        const outcome = try r.compute(relo);
        if (outcome == .found and try patch(code, relo.at, outcome.found)) return .{ .value = outcome.found.value };
        if (code[relo.at].code == ld64_code) {
            if (relo.at + 1 >= code.len) return error.BadRelocation;
            code[relo.at + 1] = poison_call;
        }
        code[relo.at] = poison_call;
        return .poisoned;
    }

    const Found = struct {
        value: u64,
        /// What the compiler has put in the instruction, if that can be checked.
        before: ?u64,
        /// The size of the field here and there, when an access may have to change its size.
        size: ?u32 = null,
        new_size: ?u32 = null,
        /// Both are pointers or unsigned integers, so that another size is only another size.
        resizable: bool = false,
    };

    fn compute(r: *Relocator, relo: Relocation) Error!union(enum) { poisoned, found: Found } {
        const t = r.local.get(relo.type);
        if (relo.kind == .type_matches) return error.Unsupported;
        if (relo.kind == .type_id_local) return .{ .found = .{ .value = relo.type, .before = relo.type } };
        if (relo.kind.onType() and !std.mem.eql(u8, relo.access, "0")) return error.BadRelocation;

        var local: Spec = .{ .btf = r.local };
        var which: u32 = 0;
        if (relo.kind.onEnum()) {
            const e = r.local.get(r.local.resolve(relo.type) orelse return error.BadRelocation);
            which = std.fmt.parseInt(u32, relo.access, 10) catch return error.BadRelocation;
            if ((e.kind != .@"enum" and e.kind != .enum64) or which >= e.len) return error.BadRelocation;
        } else if (!relo.kind.onType()) {
            r.follow(&local, relo) catch return error.BadRelocation;
        }
        const before: ?u64 = switch (relo.kind) {
            .type_exists, .field_exists, .enumval_exists => 1,
            .type_id_target => relo.type,
            .type_size => r.local.size(relo.type) orelse return error.BadRelocation,
            .enumval_value => null,
            // The compiler leaves these to the loader in part.
            .field_lshift_u64, .field_rshift_u64, .field_signed => null,
            .field_byte_offset, .field_byte_size => (try field(&local, relo.kind)).before,
            .type_id_local, .type_matches => unreachable,
        };

        var best: ?Found = null;
        var place: ?u64 = null;
        // A type without a name matches nothing.
        if (t.name.len != 0) for (r.candidates(t)) |id| {
            try r.spend(t.name.len);
            if (!r.isCandidate(t, id)) continue;
            const f: Found, const at: ?u64 = switch (relo.kind) {
                .type_exists, .type_id_target, .type_size => f: {
                    if (!try r.compatible(relo.type, id, 0)) continue;
                    break :f .{ .{ .before = before, .value = switch (relo.kind) {
                        .type_exists => 1,
                        .type_id_target => id,
                        else => r.target.size(id) orelse continue,
                    } }, null };
                },
                .enumval_exists, .enumval_value => f: {
                    const e = r.local.get(r.local.resolve(relo.type).?);
                    const want = essential(r.local.enumerator(e, which).name);
                    const there = r.target.get(r.target.resolve(id) orelse continue);
                    if (there.kind != .@"enum" and there.kind != .enum64) continue;
                    for (0..there.len) |i| {
                        const v = r.target.enumerator(there, i);
                        try r.spend(v.name.len);
                        if (!std.mem.eql(u8, essential(v.name), want)) continue;
                        break :f .{ .{ .before = before, .value = if (relo.kind == .enumval_exists) 1 else v.value }, null };
                    } else continue;
                },
                else => f: {
                    var spec: Spec = .{ .btf = r.target };
                    const same = r.match(&local, &spec, id) catch |e| switch (e) {
                        error.TooComplex => return error.TooComplex,
                        error.TooDeep, error.NoSize => false,
                    };
                    if (!same) continue;
                    if (relo.kind == .field_exists) break :f .{ .{ .value = 1, .before = 1 }, spec.bits };
                    const there = try field(&spec, relo.kind);
                    var found: Found = .{ .value = there.before orelse there.value, .before = before };
                    if (relo.kind == .field_byte_offset) r.sizes(&local, &spec, &found);
                    break :f .{ found, spec.bits };
                },
            };
            if (best) |b| {
                if (b.value != f.value or place != at) return error.Ambiguous;
            } else {
                best = f;
                place = at;
            }
        };
        if (best) |b| return .{ .found = b };
        return switch (relo.kind) {
            .type_exists, .type_size, .type_id_target, .field_exists, .enumval_exists => .{ .found = .{ .value = 0, .before = before } },
            else => .poisoned,
        };
    }

    /// The compiler's way to the field, through the program's own types.
    fn follow(r: *const Relocator, s: *Spec, relo: Relocation) error{ TooDeep, NoSize, Bad }!void {
        var it = std.mem.splitScalar(u8, relo.access, ':');
        s.type = relo.type;
        var first = true;
        while (it.next()) |text| {
            const n = std.fmt.parseInt(u32, text, 10) catch return error.Bad;
            const id = r.local.resolve(s.type) orelse return error.Bad;
            const t = r.local.get(id);
            if (first) {
                first = false;
                try s.array(id, n);
                continue;
            }
            switch (t.kind) {
                .@"struct", .@"union" => {
                    if (n >= t.len) return error.Bad;
                    try s.into(id, n, r.local.member(t, n));
                },
                .array => {
                    const a = r.local.array(t);
                    if (n >= a.len and !s.isOpen(a)) return error.Bad;
                    try s.array(a.element, n);
                },
                else => return error.Bad,
            }
        }
    }

    /// Goes the same way by the names of the members, from a type of the target.
    fn match(r: *Relocator, local: *const Spec, s: *Spec, root: Id) error{ TooDeep, NoSize, TooComplex }!bool {
        s.type = root;
        for (local.steps[0..local.n], 0..) |step, i| {
            const id = r.target.resolve(s.type) orelse return false;
            const t = r.target.get(id);
            if (step.name) |name| {
                // The compiler steps through structs without a name; here they are searched.
                if (name.len == 0) continue;
                const m = r.local.member(r.local.get(step.in), step.index);
                if (!try r.findMember(s, id, name, m.type, 0)) return false;
            } else if (i == 0) {
                try s.array(id, step.index);
            } else {
                if (t.kind != .array) return false;
                const a = r.target.array(t);
                if (step.index >= a.len and !s.isOpen(a)) return false;
                try s.array(a.element, step.index);
            }
        }
        return true;
    }

    fn findMember(r: *Relocator, s: *Spec, in: Id, name: []const u8, like: Id, depth: usize) error{ TooDeep, NoSize, TooComplex }!bool {
        const t = r.target.get(in);
        if ((t.kind != .@"struct" and t.kind != .@"union") or depth == max_depth) return false;
        for (0..t.len) |i| {
            const m = r.target.member(t, i);
            try r.spend(m.name.len);
            if (m.name.len == 0) {
                const inner = r.target.resolve(m.type) orelse continue;
                const saved = s.*;
                try s.into(in, @intCast(i), m);
                if (try r.findMember(s, inner, name, like, depth + 1)) return true;
                s.* = saved;
            } else if (std.mem.eql(u8, m.name, name)) {
                if (!r.fieldsAlike(like, m.type)) return false;
                try s.into(in, @intCast(i), m);
                return true;
            }
        }
        return false;
    }

    /// Whether a member of one type can stand for one of the other. Sizes may differ.
    fn fieldsAlike(r: *const Relocator, here: Id, there: Id) bool {
        var x = here;
        var y = there;
        for (0..max_depth) |_| {
            x = r.local.resolve(x) orelse return false;
            y = r.target.resolve(y) orelse return false;
            const a = r.local.get(x);
            const b = r.target.get(y);
            if (isComposite(a.kind) and isComposite(b.kind)) return true;
            if (!sameKind(a.kind, b.kind)) return false;
            switch (a.kind) {
                .ptr, .float => return true,
                .fwd, .@"enum", .enum64 => {
                    const n = essential(a.name);
                    const m = essential(b.name);
                    return n.len == 0 or m.len == 0 or std.mem.eql(u8, n, m);
                },
                .int => return r.local.int(a).bit_offset == 0 and r.target.int(b).bit_offset == 0,
                .array => {
                    x = r.local.array(a).element;
                    y = r.target.array(b).element;
                },
                else => return false,
            }
        }
        return false;
    }

    /// Whether two types are the same as far as names and shape go, members aside.
    fn compatible(r: *Relocator, here: Id, there: Id, depth: usize) error{TooComplex}!bool {
        if (depth == max_depth) return false;
        var x = here;
        var y = there;
        for (0..max_depth) |_| {
            try r.spend(0);
            x = r.local.resolve(x) orelse return false;
            y = r.target.resolve(y) orelse return false;
            const a = r.local.get(x);
            const b = r.target.get(y);
            if (!sameKind(a.kind, b.kind)) return false;
            switch (a.kind) {
                .void, .@"struct", .@"union", .@"enum", .enum64, .fwd => return true,
                .int => return r.local.int(a).bit_offset == 0 and r.target.int(b).bit_offset == 0,
                .ptr => {
                    x = a.size_or_type;
                    y = b.size_or_type;
                },
                .array => {
                    x = r.local.array(a).element;
                    y = r.target.array(b).element;
                },
                .func_proto => {
                    if (a.len != b.len) return false;
                    for (0..a.len) |i| if (!try r.compatible(r.local.param(a, i).type, r.target.param(b, i).type, depth + 1)) return false;
                    x = a.size_or_type;
                    y = b.size_or_type;
                },
                else => return false,
            }
        }
        return false;
    }

    fn sizes(r: *const Relocator, here: *const Spec, there: *const Spec, f: *Found) void {
        const x = r.local.resolve(here.type) orelse return;
        const y = r.target.resolve(there.type) orelse return;
        f.size = r.local.size(x) orelse return;
        f.new_size = r.target.size(y) orelse return;
        const a = r.local.get(x);
        const b = r.target.get(y);
        f.resizable = (a.kind == .ptr and b.kind == .ptr) or
            (a.kind == .int and b.kind == .int and !r.local.int(a).signed and !r.target.int(b).signed);
    }
};

fn isComposite(k: btf.Kind) bool {
    return k == .@"struct" or k == .@"union";
}

fn sameKind(a: btf.Kind, b: btf.Kind) bool {
    const x = if (a == .enum64) .@"enum" else a;
    const y = if (b == .enum64) .@"enum" else b;
    return x == y;
}

const Field = struct { value: u64, before: ?u64 };

/// The number that a relocation about a field asks for.
fn field(s: *const Spec, kind: Kind) Error!Field {
    const m = s.member orelse {
        // An element of an array, or the thing itself: whole bytes.
        const v: u64 = switch (kind) {
            .field_byte_offset => s.bits / 8,
            .field_byte_size => s.btf.size(s.type) orelse return error.BadRelocation,
            else => return error.BadRelocation,
        };
        return .{ .value = v, .before = v };
    };
    const id = s.btf.resolve(m.type) orelse return error.BadRelocation;
    const t = s.btf.get(id);
    var bits: u64 = m.bit_size;
    var bytes: u64 = undefined;
    var from: u64 = s.bits / 8;
    if (bits != 0) {
        // The smallest aligned load that has all of the bit field.
        bytes = s.btf.size(id) orelse return error.BadRelocation;
        if (bytes == 0 or bytes > 8 or !std.math.isPowerOfTwo(bytes)) return error.BadRelocation;
        from = s.bits / 8 / bytes * bytes;
        while (s.bits + bits - from * 8 > bytes * 8) {
            if (bytes >= 8) return error.BadRelocation;
            bytes *= 2;
            from = s.bits / 8 / bytes * bytes;
        }
    } else {
        bytes = s.btf.size(m.type) orelse return error.BadRelocation;
        bits = bytes * 8;
    }
    const v: u64 = switch (kind) {
        .field_byte_offset => from,
        .field_byte_size => bytes,
        .field_signed => switch (t.kind) {
            .int => @intFromBool(s.btf.int(t).signed),
            .@"enum", .enum64 => @intFromBool(t.flag),
            else => 0,
        },
        // Little-endian: the bits above the field, then those below it.
        .field_lshift_u64 => std.math.sub(u64, 64, s.bits + bits - from * 8) catch return error.BadRelocation,
        .field_rshift_u64 => std.math.sub(u64, 64, bits) catch return error.BadRelocation,
        else => unreachable,
    };
    return .{ .value = v, .before = if (m.bit_size == 0) v else null };
}

const ld64_code = 0x18;
const poison_call: Insn = .{ .code = 0x85, .imm = poison };

/// False when the instruction cannot do it.
fn patch(code: []Insn, at: usize, f: Relocator.Found) Error!bool {
    const i = &code[at];
    const cls = i.code & 7;
    switch (cls) {
        4, 7 => {
            if (i.code & 8 != 0) return error.WrongInstruction;
            if (f.before) |b| if (@as(u32, @bitCast(i.imm)) != b) return error.WrongInstruction;
            // Enumerators can be negative.
            const v: i64 = @bitCast(f.value);
            if (v < std.math.minInt(i32) or v > std.math.maxInt(u32)) return error.WrongInstruction;
            i.imm = @bitCast(@as(u32, @truncate(f.value)));
        },
        1, 2, 3 => {
            if (f.before) |b| if (i.off < 0 or i.off != b) return error.WrongInstruction;
            const off = std.math.cast(i16, f.value) orelse return error.WrongInstruction;
            const old = f.size orelse 0;
            const new = f.new_size orelse old;
            if (old != new) {
                if (!f.resizable) return false;
                const size: insn.Size = @enumFromInt(@as(u2, @truncate(i.code >> 3)));
                if (size.bytes() != old) return error.WrongInstruction;
                const to: insn.Size = switch (new) {
                    1 => .b,
                    2 => .h,
                    4 => .w,
                    8 => .dw,
                    else => return false,
                };
                i.code = i.code & 0xe7 | @as(u8, @intFromEnum(to)) << 3;
            }
            i.off = off;
        },
        0 => {
            if (i.code != ld64_code or at + 1 >= code.len or i.src != .r0 or i.off != 0 or code[at + 1].code != 0) return error.WrongInstruction;
            const has = @as(u64, @as(u32, @bitCast(code[at + 1].imm))) << 32 | @as(u32, @bitCast(i.imm));
            if (f.before) |b| if (has != b) return error.WrongInstruction;
            i.imm = @bitCast(@as(u32, @truncate(f.value)));
            code[at + 1].imm = @bitCast(@as(u32, @truncate(f.value >> 32)));
        },
        else => return error.WrongInstruction,
    }
    return true;
}
