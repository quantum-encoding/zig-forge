//! Turns what the daemon receives into entries: decides what is attested and what is only
//! claimed, applies the rate limits, and says so in the log when something was left out.
const std = @import("std");
const entry = @import("entry.zig");
const format = @import("format.zig");
const syslog = @import("syslog.zig");
const kmsg_mod = @import("kmsg.zig");
const ratelimit = @import("ratelimit.zig");
const reader = @import("reader.zig");
const Log = @import("log.zig").Log;
const Storage = @import("storage.zig").Storage;

pub const Now = struct {
    /// Nanoseconds since 1970.
    realtime: i64,
    /// Nanoseconds since boot; never goes back.
    monotonic: u64,
};

/// The sender as the kernel reports it.
pub const Credentials = struct {
    pid: u32,
    uid: u32,
    gid: u32,
    /// Another process had this number when its unit was registered, or may have had.
    reused: bool = false,
};

pub const Unit = struct {
    len: u8 = 0,
    bytes: [entry.max_unit]u8 = undefined,

    pub fn init(s: []const u8) ?Unit {
        if (!entry.validUnit(s)) return null;
        var u: Unit = .{ .len = @intCast(s.len) };
        @memcpy(u.bytes[0..s.len], s);
        return u;
    }
    pub fn name(u: *const Unit) []const u8 {
        return u.bytes[0..u.len];
    }
};

/// The line init sends first on the output socket: `ZLOGD1 unit=NAME pid=N\n`.
pub const Registration = struct {
    unit: Unit,
    pid: u32,

    pub const max_len = 128;

    /// `line` without its newline.
    pub fn parse(line: []const u8) ?Registration {
        var it = std.mem.splitScalar(u8, line, ' ');
        if (!std.mem.eql(u8, it.first(), "ZLOGD1")) return null;
        const unit = it.next() orelse return null;
        const pid = it.next() orelse return null;
        if (it.next() != null or !std.mem.startsWith(u8, unit, "unit=") or !std.mem.startsWith(u8, pid, "pid=")) return null;
        const digits = pid[4..];
        if (digits.len == 0 or digits.len > 10) return null;
        for (digits) |c| if (c < '0' or c > '9') return null;
        return .{
            .unit = Unit.init(unit[5..]) orelse return null,
            .pid = std.fmt.parseInt(u32, digits, 10) catch return null,
        };
    }
};

/// Cuts a service's output into lines.
pub const LineSplitter = struct {
    len: usize = 0,
    buf: [max_line]u8 = undefined,

    pub const max_line = 8192;

    /// Calls `emit(ctx, line, partial)` for each line; empty lines are dropped. A line longer
    /// than `max_line` comes in pieces, all but the last with `partial` set.
    pub fn feed(s: *LineSplitter, bytes: []const u8, ctx: anytype, comptime emit: fn (@TypeOf(ctx), []const u8, bool) void) void {
        var rest = bytes;
        while (rest.len > 0) {
            const nl = std.mem.findScalar(u8, rest, '\n');
            const part = rest[0 .. nl orelse rest.len];
            const n = @min(part.len, s.buf.len - s.len);
            @memcpy(s.buf[s.len..][0..n], part[0..n]);
            s.len += n;
            if (n < part.len) {
                emit(ctx, s.buf[0..s.len], true);
                s.len = 0;
                rest = rest[n..];
                continue;
            }
            if (nl == null) return;
            s.finish(ctx, emit);
            rest = rest[n + 1 ..];
        }
    }

    /// The output ended, perhaps without a newline.
    pub fn finish(s: *LineSplitter, ctx: anytype, comptime emit: fn (@TypeOf(ctx), []const u8, bool) void) void {
        if (s.len > 0) emit(ctx, s.buf[0..s.len], false);
        s.len = 0;
    }
};

pub const self_unit = "zlogd";

/// Who a user's entries are counted against. Ids from 65536 up count by their upper half: a user
/// may have a whole range of those (subuid(5)).
pub fn userKey(uid: u32) ratelimit.Key {
    return .{ .kind = .user, .id = if (uid < 1 << 16) uid else uid & 0xffff_0000 };
}

pub const Ingest = struct {
    /// What the kernel, root and units say, and zlogd itself.
    log: *Log,
    /// What everyone else says.
    users: *Log,
    boot: [16]u8,
    limiter: ratelimit.Limiter,
    /// Apart, so that no number of users takes the system's places in the table.
    user_limiter: ratelimit.Limiter,
    /// Processes init has named, so their datagrams carry the unit too.
    units: [max_units]struct { pid: u32, unit: Unit } = undefined,
    unit_count: usize = 0,
    /// The last kernel record stored, in this boot.
    kernel_seq: ?u64 = null,
    /// Entries that could not be written since the last report, by stream.
    lost: [2]u64 = @splat(0),
    lost_reported: ?u64 = null,
    sync_failures_reported: u64 = 0,
    /// An entry of severity crit or worse waits to be synced.
    urgent: bool = false,
    buf: [entry.max_len]u8 = undefined,
    text: [kmsg_max]u8 = undefined,

    pub const max_units = 256;
    /// The kernel's own limit for one record is 8 KiB.
    pub const kmsg_max = 8192;

    /// `limits.per_day` applies to users only.
    pub fn init(log: *Log, users: *Log, boot: [16]u8, limits: ratelimit.Options) Ingest {
        var system = limits;
        system.per_day = 0;
        return .{ .log = log, .users = users, .boot = boot, .limiter = .init(system), .user_limiter = .init(limits) };
    }

    pub fn addUnit(in: *Ingest, pid: u32, unit: Unit) void {
        in.removeUnit(pid);
        if (pid == 0 or in.unit_count == max_units) return;
        in.units[in.unit_count] = .{ .pid = pid, .unit = unit };
        in.unit_count += 1;
    }

    pub fn removeUnit(in: *Ingest, pid: u32) void {
        for (in.units[0..in.unit_count], 0..) |u, i| if (u.pid == pid) {
            in.unit_count -= 1;
            in.units[i] = in.units[in.unit_count];
            return;
        };
    }

    fn unitOf(in: *const Ingest, pid: u32) ?*const Unit {
        for (in.units[0..in.unit_count]) |*u| if (u.pid == pid) return &u.unit;
        return null;
    }

    fn unitKey(unit: *const Unit) ratelimit.Key {
        return .{ .kind = .unit, .id = std.hash.Wyhash.hash(0, unit.name()) };
    }

    /// A datagram from /dev/log. `cut`: it was longer than what was received.
    pub fn datagram(in: *Ingest, now: Now, from: ?Credentials, bytes: []const u8, cut: bool) void {
        if (bytes.len == 0) return;
        const unit = if (from) |c| if (c.reused) null else in.unitOf(c.pid) else null;
        const key: ratelimit.Key = if (unit) |u| unitKey(u) else if (from) |c| userKey(c.uid) else .{ .kind = .other, .id = 0 };
        const stream: entry.Stream = if (unit != null or (from != null and from.?.uid == 0)) .system else .user;
        const limiter = if (stream == .user) &in.user_limiter else &in.limiter;
        if (!limiter.allow(key, ratelimit.cost(bytes.len), now.monotonic)) return;

        const m = syslog.parse(bytes);
        var b = entry.Builder.init(&in.buf, .{
            .realtime = now.realtime,
            .monotonic = now.monotonic,
            .boot = in.boot,
            .severity = m.priority.severity,
            // Only the kernel speaks for the kernel.
            .facility = if (m.priority.facility == .kern) .user else m.priority.facility,
            .source = .syslog,
            .flags = .{
                .truncated = cut,
                .unparsed = !m.has_priority or (m.form == .bsd and m.timestamp == null and m.tag == null),
            },
        });
        if (unit) |u| b.add(.unit, "", u.name());
        addCredentials(&b, from);
        b.addMessage(m.text);
        if (m.tag) |v| b.add(.tag, "", v);
        if (m.procid) |v| b.add(.claimed_pid, "", v);
        if (m.hostname) |v| b.add(.hostname, "", v);
        if (m.msgid) |v| b.add(.msgid, "", v);
        if (m.timestamp) |v| b.add(.claimed_time, "", v);
        var it: syslog.SdIterator = .{ .rest = m.structured };
        while (it.next()) |item| {
            var name: [entry.max_name]u8 = undefined;
            const p = item.param orelse {
                b.add(.structured, item.id, "");
                continue;
            };
            const full = std.fmt.bufPrint(&name, "{s} {s}", .{ item.id, p.name }) catch {
                b.flags.fields_dropped = true;
                continue;
            };
            var o = b.open(.structured, full) orelse continue;
            var u: syslog.Unescape = .{ .rest = p.escaped };
            const whole = while (u.next()) |piece| {
                if (!o.push(piece)) break false;
            } else true;
            if (whole) o.close();
        }
        const payload = b.finish();
        if (stream == .user and !limiter.take(key, in.users.growth(payload.len), now.monotonic)) return;
        in.store(stream, payload, now, m.priority.severity);
    }

    fn addCredentials(b: *entry.Builder, from: ?Credentials) void {
        const c = from orelse return;
        b.addInt(.pid, c.pid);
        b.addInt(.uid, c.uid);
        b.addInt(.gid, c.gid);
    }

    /// One record read from /dev/kmsg.
    pub fn kernel(in: *Ingest, now: Now, bytes: []const u8) void {
        if (bytes.len > kmsg_max) return;
        const r = kmsg_mod.parse(bytes) orelse return;
        if (in.kernel_seq) |last| {
            // Stored before a restart of the daemon.
            if (r.seq <= last) return;
            if (r.seq > last + 1) in.note(now, .warning, "{d} kernel messages were overwritten before they could be read", .{r.seq - last - 1});
        }
        in.kernel_seq = r.seq;
        if (!in.limiter.allow(.{ .kind = .kernel, .id = 0 }, ratelimit.cost(bytes.len), now.monotonic)) return;
        const when = std.math.mul(u64, r.monotonic_us, 1000) catch now.monotonic;
        const age: i64 = @intCast(@min(now.monotonic -| when, std.math.maxInt(i64)));
        var b = entry.Builder.init(&in.buf, .{
            .realtime = now.realtime -| age,
            .monotonic = when,
            .boot = in.boot,
            .severity = r.priority.severity,
            .facility = r.priority.facility,
            .source = if (r.priority.facility == .kern) .kernel else .kmsg,
        });
        b.addInt(.kernel_seq, r.seq);
        b.addMessage(kmsg_mod.unescape(r.text, &in.text));
        var it = r.dictIterator();
        while (it.next()) |d| {
            // A key the format cannot name is dropped and the entry flagged.
            if (d.key.len == 0) continue;
            b.add(.kernel_dict, d.key, kmsg_mod.unescape(d.value, &in.text));
        }
        in.store(.system, b.finish(), now, r.priority.severity);
    }

    /// One line a service wrote, or a piece of one. A leading `<0>` to `<7>` sets the severity of
    /// the line (sd-daemon(3)). `rest` belongs to the stream and starts as null: the severity of
    /// the line that the next piece continues.
    pub fn output(in: *Ingest, now: Now, unit: *const Unit, pid: u32, line: []const u8, partial: bool, rest: *?entry.Severity) void {
        var severity: entry.Severity = rest.* orelse .info;
        var text = line;
        if (rest.* == null and line.len >= 3 and line[0] == '<' and line[2] == '>' and line[1] >= '0' and line[1] <= '7') {
            severity = @fromBackingInt(@intCast(line[1] - '0'));
            text = line[3..];
        }
        rest.* = if (partial) severity else null;
        if (!in.limiter.allow(unitKey(unit), ratelimit.cost(line.len), now.monotonic)) return;
        var b = entry.Builder.init(&in.buf, .{
            .realtime = now.realtime,
            .monotonic = now.monotonic,
            .boot = in.boot,
            .severity = severity,
            .facility = .daemon,
            .source = .output,
            .flags = .{ .partial = partial },
        });
        b.add(.unit, "", unit.name());
        if (pid != 0) b.addInt(.pid, pid);
        b.addMessage(text);
        in.store(.system, b.finish(), now, severity);
    }

    /// Something zlogd itself has to say. Not rate limited; the callers are.
    pub fn note(in: *Ingest, now: Now, severity: entry.Severity, comptime fmt: []const u8, args: anytype) void {
        in.noteIn(.system, now, severity, fmt, args);
    }

    /// What users can cause goes with what they say.
    fn noteIn(in: *Ingest, stream: entry.Stream, now: Now, severity: entry.Severity, comptime fmt: []const u8, args: anytype) void {
        var text: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&text);
        w.print(fmt, args) catch {};
        // Its own buffer: a note is written while an entry is being built.
        var small: [entry.max_len]u8 = undefined;
        var b = entry.Builder.init(&small, .{
            .realtime = now.realtime,
            .monotonic = now.monotonic,
            .boot = in.boot,
            .severity = severity,
            .facility = .syslog,
            .source = .internal,
        });
        b.add(.unit, "", self_unit);
        b.addMessage(w.buffered());
        in.store(stream, b.finish(), now, severity);
    }

    fn store(in: *Ingest, stream: entry.Stream, payload: []const u8, now: Now, severity: entry.Severity) void {
        const log = if (stream == .user) in.users else in.log;
        _ = log.append(payload, now.realtime) catch {
            in.lost[@backingInt(stream)] += 1;
            return;
        };
        if (@backingInt(severity) <= @backingInt(entry.Severity.crit)) in.urgent = true;
    }

    /// Report what was left out. Call every few seconds while `needsTick`, and with `all` before
    /// stopping.
    pub fn tick(in: *Ingest, now: Now, all: bool) void {
        while (in.limiter.report(now.monotonic, all)) |s| {
            const n = s.entries;
            switch (s.key.kind) {
                .user => in.note(now, .warning, "{d} messages from uid {d} were dropped by the rate limit", .{ n, s.key.id }),
                .kernel => in.note(now, .warning, "{d} kernel messages were dropped by the rate limit", .{n}),
                .other => in.note(now, .warning, "{d} messages from other senders were dropped by the rate limit", .{n}),
                .unit => {
                    const name = for (in.units[0..in.unit_count]) |*u| {
                        if (unitKey(&u.unit).id == s.key.id) break u.unit.name();
                    } else "that has ended";
                    in.note(now, .warning, "{d} messages from unit {s} were dropped by the rate limit", .{ n, name });
                },
            }
        }
        while (in.user_limiter.report(now.monotonic, all)) |s| {
            const n = s.entries;
            const why = if (s.limit == .day) "daily" else "rate";
            if (s.key.kind != .user) {
                in.noteIn(.user, now, .warning, "{d} messages from other senders were dropped by the {s} limit", .{ n, why });
            } else if (s.key.id < 1 << 16) {
                in.noteIn(.user, now, .warning, "{d} messages from uid {d} were dropped by the {s} limit", .{ n, s.key.id, why });
            } else in.noteIn(.user, now, .warning, "{d} messages from uids {d} to {d} were dropped by the {s} limit", .{ n, s.key.id, s.key.id + 0xffff, why });
        }
        // A disk that fills up again and again must not fill the log with this.
        if (all or in.lost_reported == null or now.monotonic -| in.lost_reported.? >= lost_report_ns) for ([_]entry.Stream{ .system, .user }) |stream| {
            const lost = &in.lost[@backingInt(stream)];
            const n = lost.*;
            if (n == 0) continue;
            lost.* = 0;
            in.noteIn(stream, now, .err, "{d} messages were lost: writing to the log failed", .{n});
            // The note itself failed: keep the count, without the note.
            if (lost.* > 0) lost.* = n else in.lost_reported = now.monotonic;
        };
        const failures = in.log.sync_failures + in.users.sync_failures;
        if (failures > in.sync_failures_reported) {
            const n = failures - in.sync_failures_reported;
            in.sync_failures_reported = failures;
            in.note(now, .err, "syncing the log failed {d} times; the entries just before this may not survive a crash", .{n});
        }
    }

    const lost_report_ns = 60 * std.time.ns_per_s;

    pub fn needsTick(in: *const Ingest) bool {
        return in.lost[0] + in.lost[1] > 0 or in.limiter.pending() or in.user_limiter.pending() or
            in.log.sync_failures + in.users.sync_failures > in.sync_failures_reported;
    }
};

/// The last kernel record of this boot already in the log, so a restarted daemon does not store
/// the kernel's buffer twice.
pub fn lastKernelSeq(storage: Storage, segments: []const u64, boot: [16]u8, buf: *[format.block_len]u8) reader.Error!?u64 {
    var i = segments.len;
    while (i > 0) {
        i -= 1;
        var r = reader.SegmentReader.open(storage, segments[i], buf) catch |err| switch (err) {
            error.NotFound => continue,
            else => return err,
        };
        var last: ?u64 = null;
        while (true) switch (try r.next()) {
            .entry => |e| {
                const v = entry.View.decode(e.payload) catch continue;
                if (!std.mem.eql(u8, &v.head.boot, &boot)) continue;
                if (v.getInt(.kernel_seq)) |n| last = @max(last orelse 0, n);
            },
            .damage => {},
            .end => break,
        };
        if (last != null) return last;
        // Older segments were begun in an earlier boot.
        if (r.header) |h| if (!std.mem.eql(u8, &h.boot, &boot)) return null;
    }
    return null;
}
