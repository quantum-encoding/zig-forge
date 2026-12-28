//! What a machine's tables want before their devices are used (ACPI 6.5, 6.5.1 and 6.5.4): \_INI and
//! \_SB._INI, _REG for each kind of region the embedder serves, then _STA and _INI from the outside in.
const std = @import("std");
const interpreter = @import("interpreter.zig");
const names = @import("namespace.zig");
const Value = @import("heap.zig").Value;
const host = @import("host.zig");
const Interpreter = interpreter.Interpreter;
const Node = names.Node;

pub const Status = packed struct(u64) {
    present: bool,
    decoding: bool,
    shown: bool,
    working: bool,
    battery: bool = false,
    rest: u59 = 0,
    /// Without a _STA.
    pub const all: Status = .{ .present = true, .decoding = true, .shown = true, .working = true };
};

/// Call `run` until it says `.done`.
pub const Start = struct {
    i: *Interpreter,
    touch: host.Touch = .all,
    /// The kinds of region that `host` serves. Memory and ports need no _REG.
    spaces: []const u8 = &.{2},
    phase: enum { root, system, regions, status, done } = .root,
    at: ?*Node = null,
    space: usize = 0,
    busy: enum { no, plain, status } = .no,
    /// Methods that failed. The others are run all the same.
    failed: usize = 0,
    ran: usize = 0,

    pub const Outcome = union(enum) { done, again: u64 };

    pub fn run(s: *Start) interpreter.Error!Outcome {
        while (true) {
            if (s.busy != .no) {
                const what = s.busy;
                var status: Status = .all;
                if (s.i.run()) |o| switch (o) {
                    .again => |t| return .{ .again = t },
                    .done => |v| {
                        if (what == .status) status = if (v == .integer) @bitCast(v.integer) else .{ .present = false, .decoding = false, .shown = false, .working = false };
                        s.i.drop(v);
                    },
                } else |e| {
                    if (e == error.OutOfMemory) return e;
                    s.failed += 1;
                    // It is left alone, but what is in it is asked.
                    if (what == .status) status.present = false;
                }
                s.busy = .no;
                if (what == .status) try s.told(status) else if (s.phase == .status) s.next(true);
                continue;
            }
            switch (s.phase) {
                .root => {
                    s.phase = .system;
                    if (s.i.space.child(s.i.space.root, "_INI".*)) |n| try s.call(n, &.{}, .plain);
                },
                .system => {
                    s.phase = .regions;
                    s.at = s.i.space.root;
                    const sb = s.i.space.child(s.i.space.root, "_SB_".*) orelse continue;
                    if (s.i.space.child(sb, "_INI".*)) |n| try s.call(n, &.{}, .plain);
                },
                .regions => {
                    const n = s.at orelse {
                        s.phase = .status;
                        s.at = s.i.space.root;
                        continue;
                    };
                    const found = s.regionCall(n);
                    if (found == null) {
                        s.space = 0;
                        s.next(true);
                    } else try s.call(found.?, &.{ .{ .integer = s.spaces[s.space - 1] }, .{ .integer = 1 } }, .plain);
                },
                .status => {
                    const n = s.at orelse {
                        s.phase = .done;
                        continue;
                    };
                    switch (n.object) {
                        .device, .processor, .thermal => {
                            if (s.i.space.child(n, "_STA".*)) |x| try s.call(x, &.{}, .status) else try s.told(.all);
                        },
                        .scope => s.next(true),
                        else => s.next(false),
                    }
                },
                .done => return .done,
            }
        }
    }
    /// The next _REG that this device needs, if any. `space` is then behind it.
    fn regionCall(s: *Start, n: *Node) ?*Node {
        const method = s.i.space.child(n, "_REG".*) orelse return null;
        while (s.space < s.spaces.len) {
            const wanted = s.spaces[s.space];
            s.space += 1;
            var c = n.first;
            while (c) |x| : (c = x.next) if (x.object == .region and x.object.region.space == wanted) return method;
        }
        return null;
    }
    fn told(s: *Start, status: Status) interpreter.Error!void {
        const n = s.at orelse return;
        if (!status.present) return s.next(status.working);
        const x = s.i.space.child(n, "_INI".*) orelse return s.next(true);
        return s.call(x, &.{}, .plain);
    }
    fn call(s: *Start, n: *Node, arguments: []const Value, what: @FieldType(Start, "busy")) interpreter.Error!void {
        s.ran += 1;
        if (s.i.begin(n.real(), arguments, s.touch)) {
            s.busy = what;
        } else |e| {
            if (e == error.OutOfMemory) return e;
            s.failed += 1;
            if (s.phase == .status) s.next(true);
        }
    }
    /// To the next in the tree; `inside`: also to what is in this one.
    fn next(s: *Start, inside: bool) void {
        var n = s.at orelse return;
        if (inside) if (n.first) |c| {
            s.at = c;
            return;
        };
        while (n.next == null) n = n.parent orelse {
            s.at = null;
            return;
        };
        s.at = n.next;
    }
};

pub const Pci = struct {
    segment: u16 = 0,
    /// Of the root bridge. A device behind bridges is on the bus that these say.
    bus: u8 = 0,
    /// Device and function (_ADR), from the root bridge inwards; the last is meant.
    path: [8]packed struct(u32) { function: u16, device: u16 } = undefined,
    len: u8 = 0,
};
/// The PCI device that a region of space 2 belongs to. Its host calls this from within an
/// evaluation, so nothing is evaluated here: _ADR, _BBN and _SEG have to be plain numbers.
pub fn pci(space: *names.Namespace, region: *Node) error{ NotFound, IsMethod, TooDeep }!Pci {
    var out: Pci = .{};
    var turned: [8]u32 = undefined;
    var n = region.parent;
    while (n) |x| : (n = x.parent) {
        if (x.object != .device) continue;
        const bus = try plain(space, x, "_BBN".*);
        const address = try plain(space, x, "_ADR".*);
        if (bus != null or isRoot(space, x)) {
            out.bus = @truncate(bus orelse 0);
            out.segment = @truncate((try plain(space, x, "_SEG".*)) orelse 0);
            // A region of the root bridge itself.
            if (out.len == 0) {
                turned[0] = @truncate(address orelse 0);
                out.len = 1;
            }
            for (0..out.len) |k| out.path[k] = @bitCast(turned[out.len - 1 - k]);
            return out;
        }
        const a = address orelse continue;
        if (out.len == turned.len) return error.TooDeep;
        turned[out.len] = @truncate(a);
        out.len += 1;
    }
    return error.NotFound;
}
fn plain(space: *names.Namespace, n: *Node, name: [4]u8) error{IsMethod}!?u64 {
    const x = (space.child(n, name) orelse return null).real();
    return switch (x.object) {
        .data => |v| if (v == .integer) v.integer else null,
        .method => error.IsMethod,
        else => null,
    };
}
/// PNP0A03 or PNP0A08, as the number that EISAID makes, or as text.
fn isRoot(space: *names.Namespace, n: *Node) bool {
    for ([_][4]u8{ "_HID".*, "_CID".* }) |name| {
        const x = (space.child(n, name) orelse continue).real();
        if (x.object != .data) continue;
        switch (x.object.data) {
            .integer => |v| if (v == 0x030A_D041 or v == 0x080A_D041) return true,
            .string => |t| if (std.mem.eql(u8, t.data, "PNP0A03") or std.mem.eql(u8, t.data, "PNP0A08")) return true,
            else => {},
        }
    }
    return false;
}
