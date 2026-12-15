//! zig-agent-selftest: replay a handful of the conformance scenarios with
//! nothing but this binary. No arguments; nothing leaves loopback.
//!
//! The scenarios are embedded; they are written under $TMPDIR (else /tmp),
//! the scripted provider serves them on 127.0.0.1:0, and the runtime runs in
//! a forked copy of this process through the CLI's own `run` (no exec), so
//! one thread per process is enough. One line per scenario, then
//! `SELFTEST PASS` (exit 0) or `SELFTEST FAIL` (exit 1).

const std = @import("std");
const replay = @import("replay");
const data = @import("selftest_data");
const cli = @import("zig_agent_cli");
const os = @import("zig_agent").os;
const Allocator = std.mem.Allocator;

fn runCli(ar: Allocator, argv: []const []const u8, env: []const [2][]const u8) u8 {
    return cli.run(ar, argv, env, 1) catch 1;
}

fn say(s: []const u8) void {
    os.writeAll(1, s) catch {};
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    const ar = arena.allocator();
    var tmp: []const u8 = "/tmp";
    if (init.environ.createMap(ar)) |m| {
        if (m.get("TMPDIR")) |t| if (t.len > 0) {
            tmp = std.mem.trimEnd(u8, t, "/");
        };
    } else |_| {}
    var rnd: [8]u8 = undefined;
    os.randomBytes(&rnd);
    const root = std.fmt.allocPrint(ar, "{s}/zig-agent-selftest-{s}", .{ tmp, std.fmt.bytesToHex(rnd, .lower) }) catch return 1;
    const scen = std.fmt.allocPrint(ar, "{s}/scenarios", .{root}) catch return 1;
    for (data.files) |f| {
        const p = std.fmt.allocPrint(ar, "{s}/{s}", .{ scen, f.path }) catch return 1;
        const dir = p[0 .. std.mem.lastIndexOfScalar(u8, p, '/') orelse p.len];
        replay.mkdirP(ar, dir) catch {
            say("SELFTEST FAIL: cannot write the scenarios under $TMPDIR\n");
            return 1;
        };
        os.writeFile(ar.dupeSentinel(u8, p, 0) catch return 1, f.bytes, false) catch {
            say("SELFTEST FAIL: cannot write the scenarios under $TMPDIR\n");
            return 1;
        };
    }
    const opts: replay.Opts = .{
        .scenarios = scen,
        .cli = "zig-agent",
        .ffi_driver = null,
        .keep = false,
        .tmp = root,
        .verbose = false,
        .in_process = runCli,
        .run_timeout_s = 15,
    };
    var failed: usize = 0;
    for (data.names) |name| {
        const start = os.monotonicNs();
        const o = replay.runScenario(std.heap.smp_allocator, opts, name) catch |e| blk: {
            var x: replay.Outcome = .{ .pass = false };
            x.notes.append(ar, @errorName(e)) catch {};
            break :blk x;
        };
        const ms = (os.monotonicNs() - start) / std.time.ns_per_ms;
        say(std.fmt.allocPrint(ar, "{s} {s} ({d} ms)\n", .{ if (o.pass) "PASS" else "FAIL", name, ms }) catch "?\n");
        if (!o.pass) {
            failed += 1;
            for (o.notes.items) |n| say(std.fmt.allocPrint(ar, "    {s}\n", .{n[0..@min(n.len, 600)]}) catch "");
        }
    }
    if (failed == 0) replay.removeTree(ar, root);
    say(if (failed == 0) "SELFTEST PASS\n" else "SELFTEST FAIL\n");
    return if (failed == 0) 0 else 1;
}
