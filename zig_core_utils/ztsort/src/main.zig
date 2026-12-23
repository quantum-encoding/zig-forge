//! ztsort - write a total order that fits a partial one, as GNU tsort does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: ztsort [OPTION] [FILE]
    \\Write totally ordered list consistent with the partial ordering in FILE.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
    \\FILE holds pairs of names separated by blanks; the first of a pair comes before
    \\the second. A pair of equal names only says that the name exists.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "ztsort", help, run);
}

const O = enum { help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const none = std.math.maxInt(u32);

/// "This name comes before `to`"; a list, newest first.
const Edge = struct { to: u32, next: u32 };

const Name = struct {
    text: []const u8,
    /// Names that must still be printed before this one.
    waits: u64 = 0,
    edges: u32 = none,
    printed: bool = false,
    /// The next name on the path followed while looking for a loop.
    path: u32 = none,
};

/// The lists grow by large steps, so what they outgrow is given back at once.
const pages = std.heap.page_allocator;
var names: std.ArrayListUnmanaged(Name) = .empty;
var edges: std.ArrayListUnmanaged(Edge) = .empty;

fn run(args: []const []const u8) u8 {
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .help => core.help(),
        .version => core.version(),
    };
    const operands = p.operands.items;
    if (operands.len > 1) core.usageErr(1, "extra operand {f}", .{core.q(operands[1])});
    const file = if (operands.len > 0) operands[0] else "-";
    const fd = if (std.mem.eql(u8, file, "-")) 0 else sys.open(file, .{}) catch |e| core.dieErr(1, e, "{f}", .{core.qf(file)});
    readPairs(fd, file);

    // Names are taken in the order of their bytes wherever there is a choice.
    const order = core.alloc(u32, names.items.len);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    std.mem.sort(u32, order, {}, struct {
        fn less(_: void, a: u32, b: u32) bool {
            return std.mem.lessThan(u8, names.items[a].text, names.items[b].text);
        }
    }.less);

    var status: u8 = 0;
    const queue = core.alloc(u32, order.len);
    var head: usize = 0;
    var tail: usize = 0;
    while (true) {
        for (order) |i| if (names.items[i].waits == 0 and !names.items[i].printed) {
            queue[tail] = i;
            tail += 1;
        };
        while (head < tail) : (head += 1) {
            const n = &names.items[queue[head]];
            core.out.write(n.text);
            core.out.byte('\n');
            n.printed = true;
            var e = n.edges;
            while (e != none) : (e = edges.items[e].next) {
                const to = edges.items[e].to;
                names.items[to].waits -= 1;
                if (names.items[to].waits == 0) {
                    queue[tail] = to;
                    tail += 1;
                }
            }
        }
        if (tail == order.len) return status;
        core.warn("{f}: input contains a loop:", .{core.qf(file)});
        status = 1;
        breakLoop(order);
    }
}

fn readPairs(fd: sys.fd_t, file: []const u8) void {
    var index: std.StringHashMapUnmanaged(u32) = .empty;
    var first: ?u32 = null;
    const buf = core.alloc(u8, 65536);
    var word: std.ArrayListUnmanaged(u8) = .empty; // start of a name cut by the end of a block
    while (true) {
        const n = sys.read(fd, buf) catch |e| core.dieErr(1, e, "{f}: read error", .{core.qf(file)});
        var rest: []const u8 = buf[0..n];
        while (rest.len > 0 or (n == 0 and word.items.len > 0)) {
            const end = std.mem.indexOfAny(u8, rest, " \t\n") orelse rest.len;
            var name = rest[0..end];
            if (n > 0 and end == rest.len) {
                word.appendSlice(core.arena, name) catch core.oom();
                break;
            }
            if (word.items.len > 0) {
                word.appendSlice(core.arena, name) catch core.oom();
                name = word.items;
            }
            if (name.len > 0) {
                const id = lookUp(&index, name);
                if (first) |f| {
                    if (f != id) relate(f, id);
                    first = null;
                } else first = id;
            }
            word.clearRetainingCapacity();
            rest = rest[@min(end + 1, rest.len)..];
        }
        if (n == 0) break;
    }
    if (first != null) core.die(1, "{f}: input contains an odd number of tokens", .{core.qf(file)});
}

fn lookUp(index: *std.StringHashMapUnmanaged(u32), name: []const u8) u32 {
    const e = index.getOrPut(pages, name) catch core.oom();
    if (!e.found_existing) {
        e.key_ptr.* = core.dupe(name);
        if (names.items.len == none) core.oom();
        e.value_ptr.* = @intCast(names.items.len);
        names.append(pages, .{ .text = e.key_ptr.* }) catch core.oom();
    }
    return e.value_ptr.*;
}

fn relate(before: u32, after: u32) void {
    if (edges.items.len == none) core.oom();
    edges.append(pages, .{ .to = after, .next = names.items[before].edges }) catch core.oom();
    names.items[before].edges = @intCast(edges.items.len - 1);
    names.items[after].waits += 1;
}

/// Find a loop, print it and take out the pair that closes it. The path is followed
/// backwards: from a name to one that must come before it.
fn breakLoop(order: []const u32) void {
    var at: u32 = none;
    while (true) for (order) |k| {
        const n = &names.items[k];
        if (n.waits == 0) continue;
        if (at == none) {
            at = k;
            continue;
        }
        var link: *u32 = &n.edges;
        while (link.* != none) : (link = &edges.items[link.*].next) if (edges.items[link.*].to == at) break;
        if (link.* == none) continue;
        if (n.path == none) {
            n.path = at;
            at = k;
            continue;
        }
        // `k` was on the path already, so the loop is complete.
        while (at != none) {
            const next = names.items[at].path;
            core.warn("{s}", .{names.items[at].text});
            names.items[at].path = none;
            if (at == k) {
                const e = link.*;
                names.items[edges.items[e].to].waits -= 1;
                link.* = edges.items[e].next;
                at = next;
                break;
            }
            at = next;
        }
        while (at != none) {
            const next = names.items[at].path;
            names.items[at].path = none;
            at = next;
        }
        return;
    };
}
