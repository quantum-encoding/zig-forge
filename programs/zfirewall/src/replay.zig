//! Replays a file of packets with another firewall's verdicts (testdata/*.vec, written by
//! tools/oracle.py from the Linux kernel) and compares. The format, one item per line:
//!
//!     case NAME
//!     rule TEXT                       a line of the rule file
//!     pkt in|out NS HEX VERDICT [~CLASS]
//!
//! VERDICT is what the kernel did: accept/established, accept/related, drop/invalid,
//! accept/N or drop/N for rule N, accept/default or drop/default; `drop/none` when the
//! packet never reached the filter; `held` for a fragment kept until its datagram is whole,
//! `lost` when it never will be.
//! ~CLASS marks a packet this filter refuses on purpose though the kernel lets it through;
//! the class is the `Reason` it must give. tools/walk.py cannot tell beforehand: its ~tcp, ~quote
//! and ~octets only allow this filter to refuse what the kernel accepts, with a reason that is
//! counted. After such a TCP segment the two trackers differ, and the rest of the case is skipped.
//! So it is after a SYN or RST that only the kernel refuses: a SYN on a live connection is for
//! the receiver to answer (RFC 5961 section 4.2), one after the end is for the rules, and a RST
//! is judged before its acknowledgement (RFC 9293 section 3.10.7.4). `only_there` counts them.
//!
//!     reload                          new rules follow; connections stay
//!     forget                          connections and fragments are forgotten

const std = @import("std");
const zfw = @import("root.zig");

pub const Tally = struct {
    cases: usize = 0,
    packets: usize = 0,
    accepts: usize = 0,
    drops: usize = 0,
    /// Fragments the kernel was still collecting.
    held: usize = 0,
    /// Refused on purpose, marked ~CLASS.
    stricter: usize = 0,
    mismatches: usize = 0,
};

/// How often each reason was the only difference, for packets marked by tools/walk.py.
pub var only_here: [zfw.firewall.n_reasons]usize = @splat(0);
pub var only_there: usize = 0;

pub const Mem = zfw.Memory(.{ .connections = 4096 });

pub fn run(text: []const u8, mem: *Mem, log: ?*std.Io.Writer) !Tally {
    var tally: Tally = .{};
    var source: [16384]u8 = undefined;
    var n_source: usize = 0;
    var loaded = false;
    var refused_piece = false;
    var existing: zfw.Existing = .recheck;
    var parted = false;
    var name: []const u8 = "";
    var fw = zfw.Firewall.init(mem.storage(), .{ .hash_key = @splat(7) });
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_no: usize = 0;
    while (lines.next()) |line| {
        line_no += 1;
        if (line.len == 0 or line[0] == '#') continue;
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const kind = words.next().?;
        if (std.mem.eql(u8, kind, "case")) {
            name = words.rest();
            n_source = 0;
            loaded = false;
            refused_piece = false;
            existing = .recheck;
            parted = false;
            tally.cases += 1;
            fw = .init(mem.storage(), .{ .hash_key = @splat(7) });
        } else if (std.mem.eql(u8, kind, "rule")) {
            const r = words.rest();
            if (n_source + r.len + 1 > source.len) return error.BadVector;
            @memcpy(source[n_source..][0..r.len], r);
            source[n_source + r.len] = '\n';
            n_source += r.len + 1;
        } else if (std.mem.eql(u8, kind, "reload")) {
            n_source = 0;
            loaded = false;
            existing = .keep;
        } else if (std.mem.eql(u8, kind, "forget")) {
            fw.connections.clear();
            fw.fragments.clear();
        } else if (std.mem.eql(u8, kind, "pkt")) {
            if (parted) continue;
            const dir = std.meta.stringToEnum(zfw.Direction, words.next() orelse return error.BadVector) orelse return error.BadVector;
            const now = try std.fmt.parseInt(u64, words.next() orelse return error.BadVector, 10);
            const hex = words.next() orelse return error.BadVector;
            const want = words.next() orelse return error.BadVector;
            const class = words.next();
            if (!loaded) {
                var report: zfw.Report = .{};
                fw.load(source[0..n_source], &report, existing, now) catch {
                    if (log) |w| try w.print("{s}: rules: {d}:{d}: {s}\n", .{ name, report.line, report.column, report.problem.?.text() });
                    return error.BadVector;
                };
                loaded = true;
            }
            var buf: [65536]u8 = undefined;
            const data = try std.fmt.hexToBytes(&buf, hex);
            const meta: zfw.Meta = .{ .direction = dir, .iface = zfw.Iface.init(if (dir == .in) "t0" else "t1").?, .now = now };
            var trace: zfw.Trace = .{};
            const dry = fw.explain(data, meta, &trace);
            const got = fw.filter(data, meta);
            tally.packets += 1;
            var ok = std.meta.eql(dry, got);
            if (std.mem.eql(u8, want, "lost")) {
                tally.held += 1;
            } else if (std.mem.eql(u8, want, "held")) {
                // The kernel has not judged yet; one refused piece refuses the datagram.
                tally.held += 1;
                refused_piece = refused_piece or !got.accepted();
            } else {
                if (got.accepted()) tally.accepts += 1 else tally.drops += 1;
                if (class != null and isOneOf(class.?, &.{ "~tcp", "~quote", "~octets" })) {
                    if (std.mem.startsWith(u8, want, "accept") and !got.accepted() and got.rule == null and got.reason != .default_policy) {
                        tally.stricter += 1;
                        only_here[@intFromEnum(got.reason)] += 1;
                        parted = std.mem.eql(u8, class.?, "~tcp");
                    } else if (!agrees(got, want, refused_piece)) {
                        const control = std.mem.eql(u8, class.?, "~tcp") and trace.packet != null and trace.packet.?.l4 == .tcp and (trace.packet.?.l4.tcp.flags.syn or trace.packet.?.l4.tcp.flags.rst);
                        ok = ok and control;
                        only_there += @intFromBool(control);
                        parted = true;
                    }
                } else if (class) |c| {
                    tally.stricter += 1;
                    ok = ok and if (std.mem.eql(u8, c, "~datagram")) (refused_piece or !got.accepted()) else !got.accepted() and std.mem.eql(u8, @tagName(got.reason), c[1..]);
                } else ok = ok and agrees(got, want, refused_piece);
                refused_piece = false;
            }
            if (!ok) {
                tally.mismatches += 1;
                if (log) |w| try w.print("{s}: line {d}: kernel {s}, zfirewall {s}/{s} rule {?d} (dry run {s}/{s})\n", .{
                    name,                  line_no,                want,                      @tagName(got.verdict),
                    @tagName(got.reason),  got.rule,               @tagName(dry.verdict),     @tagName(dry.reason),
                });
            }
        } else return error.BadVector;
    }
    return tally;
}

fn isOneOf(s: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, s, x)) return true;
    return false;
}

fn agrees(got: zfw.Decision, want: []const u8, refused_piece: bool) bool {
    const slash = std.mem.indexOfScalar(u8, want, '/') orelse return false;
    const accept = std.mem.eql(u8, want[0..slash], "accept");
    const why = want[slash + 1 ..];
    if (accept != (got.accepted() and !refused_piece)) return false;
    // Same verdict; now the same cause, where both sides name one.
    if (refused_piece) return true;
    const rule: ?u16 = std.fmt.parseInt(u16, why, 10) catch null;
    return switch (got.reason) {
        .rule => rule != null and rule.? == got.rule.?,
        .default_policy => std.mem.eql(u8, why, "default"),
        .related_error => std.mem.eql(u8, why, "related"),
        // Until something comes back, the kernel puts each packet to the rules again.
        .connection => !std.mem.eql(u8, why, "related"),
        .fragment_of_accepted => true,
        // Both refuse; the kernel had already forgotten the connection and asked the rules.
        .tcp_state => !accept,
        else => !accept and (std.mem.eql(u8, why, "invalid") or std.mem.eql(u8, why, "none")),
    };
}
