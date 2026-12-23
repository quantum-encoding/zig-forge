//! zsys - show memory, processor, load and system names in one place.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const out = core.out;
const info = core.digest.sysinfo;

pub const std_options = core.std_options;

const help =
    \\zsys - System Information Tool
    \\
    \\USAGE:
    \\    zsys [COMMAND]
    \\
    \\COMMANDS:
    \\    all      Show all system information (default)
    \\    memory   Show memory usage (like 'free')
    \\    cpu      Show CPU information (like 'lscpu')
    \\    uptime   Show system uptime (like 'uptime')
    \\    load     Show load averages
    \\    uname    Show system identification (like 'uname -a')
    \\    help     Show this help message
    \\
    \\EXAMPLES:
    \\    zsys             # Show all info
    \\    zsys memory      # Show memory only
    \\    zsys cpu         # Show CPU only
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zsys", help, run);
}

const Command = enum { all, memory, cpu, uptime, load, uname, help, version };
const names = [_]struct { []const u8, Command }{
    .{ "all", .all },   .{ "memory", .memory }, .{ "mem", .memory },    .{ "free", .memory },
    .{ "cpu", .cpu },   .{ "lscpu", .cpu },     .{ "uptime", .uptime }, .{ "up", .uptime },
    .{ "load", .load }, .{ "loadavg", .load },  .{ "uname", .uname },   .{ "sys", .uname },
    .{ "help", .help }, .{ "-h", .help },       .{ "--help", .help },   .{ "--version", .version },
};

var status: u8 = 0;

fn run(args: []const []const u8) u8 {
    if (args.len > 1) core.usageErr(1, "extra operand {f}", .{core.q(args[1])});
    const c: Command = if (args.len == 0) .all else for (names) |n| {
        if (std.mem.eql(u8, n[0], args[0])) break n[1];
    } else core.usageErr(1, "unknown command {f}", .{core.q(args[0])});
    switch (c) {
        .help => core.help(),
        .version => core.version(),
        else => {},
    }
    if (c == .all or c == .uname) identification();
    if (c == .all or c == .cpu) attempt("/proc/cpuinfo", processor());
    if (c == .all or c == .memory) attempt("/proc/meminfo", memory());
    if (c == .all or c == .uptime) attempt("/proc/uptime", uptime());
    if (c == .load) attempt("/proc/loadavg", load());
    return status;
}

/// What cannot be read is reported and the rest still shown.
fn attempt(file: []const u8, r: sys.Error!void) void {
    r catch |e| {
        core.fail(e, "cannot read {s}", .{file});
        status = 1;
    };
}

fn identification() void {
    const u = sys.uname() catch |e| core.dieErr(1, e, "cannot get system name", .{});
    out.write("=== System Identification ===\n");
    out.print("Kernel:          {s}\n", .{u.sysname()});
    out.print("Hostname:        {s}\n", .{u.nodename()});
    out.print("Release:         {s}\n", .{u.release()});
    out.print("Version:         {s}\n", .{u.version()});
    out.print("Architecture:    {s}\n\n", .{u.machine()});
}

fn processor() sys.Error!void {
    const c = try info.Cpu.read();
    out.write("=== CPU Information ===\n");
    out.print("Model:           {s}\n", .{c.model});
    out.print("Vendor:          {s}\n", .{c.vendor});
    out.print("Frequency:       {d:.0} MHz\n", .{c.mhz});
    out.print("Cache:           {d} KB\n", .{c.cache_kb});
    out.print("Physical CPUs:   {d}\n", .{c.packages});
    out.print("Logical CPUs:    {d}\n\n", .{c.processors});
}

fn memory() sys.Error!void {
    const m = try info.Memory.read();
    out.write("=== Memory Information ===\n");
    out.write("               total        used        free      shared  buff/cache   available\n");
    out.write("Mem:   ");
    for ([_]u64{ m.total, m.used(), m.free, m.shared, m.buffers + m.cache, m.available }) |v| size(v);
    out.byte('\n');
    if (m.swap_total > 0) {
        out.write("Swap:  ");
        for ([_]u64{ m.swap_total, m.swap_total -| m.swap_free, m.swap_free }) |v| size(v);
        out.byte('\n');
    }
    out.byte('\n');
}

/// "1.5 Gi", in a column.
fn size(kb: u64) void {
    const units = [_][]const u8{ "B", "Ki", "Mi", "Gi", "Ti" };
    var v: f64 = @as(f64, @floatFromInt(kb)) * 1024;
    var n: usize = 0;
    while (v >= 1024 and n + 1 < units.len) : (n += 1) v /= 1024;
    var b: [40]u8 = undefined;
    out.byte(' ');
    out.right(std.fmt.bufPrint(&b, "{d:.1} {s}", .{ v, units[n] }) catch unreachable, 11);
}

fn uptime() sys.Error!void {
    const s = (core.procfs.uptime() orelse return error.ENOENT) / core.procfs.hz;
    const l = try info.Load.read();
    out.write("=== System Uptime ===\nUptime:          ");
    if (s >= 86400) out.print("{d} days, ", .{s / 86400});
    out.print("{d}:{d:0>2}\n", .{ s % 86400 / 3600, s % 3600 / 60 });
    out.print("Load average:    {s}, {s}, {s}\n", .{ l.average[0], l.average[1], l.average[2] });
    out.print("Processes:       {d} running, {d} total\n\n", .{ l.running, l.total });
}

fn load() sys.Error!void {
    const l = try info.Load.read();
    out.write("=== Load Averages ===\n");
    out.print("1 min:           {s}\n", .{l.average[0]});
    out.print("5 min:           {s}\n", .{l.average[1]});
    out.print("15 min:          {s}\n", .{l.average[2]});
    out.print("Running:         {d}\n", .{l.running});
    out.print("Total:           {d}\n\n", .{l.total});
}
