//! Mutational fuzzer: hostile source, patterns and JSON under random limits.
//!     fuzz <list of seed files> <case file> <seconds> [seed]
//! Each case is written to <case file> before it runs, so a crash leaves its input there.
//! A run passes when every case ends in a value, an exception or a limit; panics, leaks
//! (`Runtime.destroy` checks) and safety-check failures abort the process.
const std = @import("std");
const js = @import("zig_js");
const Allocator = std.mem.Allocator;

const words = [_][]const u8{
    "function*",  "async ",      "await ",   "yield ",    "class A extends B{", "static{",  "#p",        "super",     "new.target", "=>",
    "...",        "?.",          "??=",      "**",        "`${",                "}`",       "/(?<=a)+/u", "\\u{",      "\\u0000",    "0x",
    "1n",         "1e999",       "-0",       "var ",      "let ",               "const ",   "for(;;){",   "for await(", "of ",        "in ",
    "with(a)",    "eval('",      "')",       "arguments", "this",               "return ",  "throw 1;",   "try{",       "}finally{",  "}catch(e){",
    "switch(a){", "case 1:",     "default:", "break;",    "continue ",          "label:",   "[",          "]",          "{",          "}",
    "(",          ")",           ";",        ",",         "=",                  "\n",       "\u{1f600}",  "import('",   "import.meta", "export ",
    "[...a]=b",   "({a=1}=b)",   "get x(){", "set x(v){", "Reflect.construct(", "new Proxy(", "JSON.parse('", "Symbol.iterator", ".then(", "Promise.all(",
    "2**53",      "new Array(4294967295)", "'a'.repeat(1e6)", ".replace(/(a*)*$/,", "Object.defineProperty(", ".length=", "delete ", "typeof ", "void ", "debugger",
};

fn mutate(a: Allocator, r: std.Random, seeds: []const []const u8) ![]u8 {
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, seeds[r.uintLessThan(usize, seeds.len)]);
    if (s.items.len > 6000) s.shrinkRetainingCapacity(6000);
    for (0..1 + r.uintLessThan(usize, 8)) |_| {
        const n = s.items.len;
        const at = r.uintAtMost(usize, n);
        const len = @min(r.uintLessThan(usize, 40), n - at);
        switch (r.uintLessThan(u8, 7)) {
            0 => if (n > at) {
                s.items[at] = r.int(u8);
            },
            1 => try s.replaceRange(a, at, len, ""),
            2, 3 => try s.insertSlice(a, at, words[r.uintLessThan(usize, words.len)]),
            4 => {
                const copy = try a.dupe(u8, s.items[at..][0..len]);
                for (0..1 + r.uintLessThan(usize, 20)) |_| try s.insertSlice(a, at, copy);
            },
            5 => {
                const o = seeds[r.uintLessThan(usize, seeds.len)];
                const from = r.uintAtMost(usize, o.len);
                try s.insertSlice(a, at, o[from..][0..@min(o.len - from, r.uintLessThan(usize, 200))]);
            },
            else => if (n > at and n - at > len) std.mem.reverse(u8, s.items[at..][0..len]),
        }
    }
    return s.items;
}

fn one(src: []const u8, r: std.Random, module: bool) !void {
    var poison: js.testing.Poison = .{ .child = std.heap.smp_allocator };
    defer poison.deinit();
    const rt = js.Runtime.create(poison.allocator(), .{
        // Small limits make every allocation and call a possible failure point.
        .memory_limit = (3 << 20) + r.uintLessThan(usize, 12 << 20),
        .instruction_limit = 1 + r.uintLessThan(u64, 400_000),
        .stack_values = 1024 + r.uintLessThan(usize, 32 << 10),
        .max_frames = 8 + r.uintLessThan(usize, 1000),
        .native_stack = 256 << 10,
        .gc_stress = r.uintLessThan(u8, 16) == 0,
    }) catch return;
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    if (module) {
        const m = js.module.compile(rt, js.string.fromUtf8(rt, src) catch return) catch return;
        js.module.link(rt, m) catch return;
        _ = js.module.evaluate(rt, m) catch return;
    } else {
        _ = js.evalScript(rt, src) catch |e| if (e != error.Throw) return;
        rt.exception = .undefined;
        // The same bytes as a pattern and as JSON.
        const g = rt.realm.global;
        const s = js.string.fromUtf8(rt, src[0..@min(src.len, 400)]) catch return;
        g.put(rt, .{ .string = rt.intern(.{ .latin1 = "S" }) catch return }, .{ .string = s }, .hidden) catch return;
        for ([_][]const u8{ "RegExp(S).exec(S)", "RegExp(S,'iu').exec(S)", "JSON.stringify(JSON.parse(S))", "decodeURI(S)", "Date.parse(S)", "Number(S)", "BigInt(S)" }) |x| {
            _ = js.evalScript(rt, x) catch |e| if (e != error.Throw) return;
            rt.exception = .undefined;
        }
    }
    rt.runJobs() catch return;
}

fn run(init: std.process.Init) void {
    work(init) catch |e| std.debug.panic("fuzz: {t}", .{e});
}

pub fn main(init: std.process.Init) !void {
    const t = try std.Thread.spawn(.{ .stack_size = 16 << 20 }, run, .{init});
    t.join();
}

fn work(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const cwd = std.Io.Dir.cwd();
    var seeds: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, try cwd.readFileAlloc(init.io, args[1], arena, .limited(1 << 20)), '\n');
    while (it.next()) |p| try seeds.append(arena, try cwd.readFileAlloc(init.io, p, arena, .limited(1 << 20)));
    const seconds = try std.fmt.parseInt(i64, args[3], 10);
    const seed = if (args.len > 4) try std.fmt.parseInt(u64, args[4], 10) else 1;
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    const start = std.Io.Clock.awake.now(init.io).toMilliseconds();
    var n: u64 = 0;
    while (std.Io.Clock.awake.now(init.io).toMilliseconds() - start < seconds * 1000) : (n += 1) {
        var a: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
        defer a.deinit();
        const src = try mutate(a.allocator(), r, seeds.items);
        try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = src });
        try one(src, r, r.uintLessThan(u8, 8) == 0);
    }
    std.debug.print("{d} cases, seed {d}, no crash\n", .{ n, seed });
}
