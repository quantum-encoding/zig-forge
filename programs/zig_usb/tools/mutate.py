#!/usr/bin/env python3
"""Break one rule at a time and see which test notices.

    python3 -I tools/mutate.py [-j N] ZIG [id ...]   # from programs/zig_usb

Works on a copy in $TMPDIR (about 1 GB with its build cache, left there), so the tree is never
touched. $MUTATE_CACHE names a build cache that is there already, for a run without -j. Each mutation replaces one snippet
that must occur exactly once, runs the suite named with it (`zig build test-<suite>`), and must
turn at least one test red. A mutation that does not compile is an error of this list, not a
catch. Prints the table for MUTATIONS.md; exit 1 if any survived or did not compile.
"""
import os, re, shutil, signal, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
M = [
    # id, what is broken, file, find, replace, suite
    ("desc-zero-length", "a descriptor of length 0 or 1 is walked", "descriptor.zig", "        if (len < 2) return error.BadLength;\n        if (len > rest.len)", "        if (len > rest.len)", "descriptor"),
    ("desc-past-end", "a descriptor may run past its container", "descriptor.zig", "        if (len > rest.len) return error.Truncated;\n        self.pos += len;\n        return .{ .bytes = rest[0..len] };", "        self.pos += @min(len, rest.len);\n        return .{ .bytes = rest[0..@min(len, rest.len)] };", "descriptor"),
    ("desc-total", "wTotalLength may be more than arrived", "descriptor.zig", "        if (bytes.len < c.total_length) return error.Truncated;\n        c.body = bytes[bytes[0]..c.total_length];", "        c.body = bytes[bytes[0]..@min(bytes.len, c.total_length)];", "descriptor"),
    ("desc-interfaces", "bNumInterfaces is not checked", "descriptor.zig", "        if (seen.count() != c.interfaces) return error.BadStructure;\n", "", "descriptor"),
    ("desc-endpoint-count", "fewer endpoints than declared are accepted", "descriptor.zig", "        if (s.endpoints_len != s.interface.endpoint_count) return error.BadStructure;\n", "", "descriptor"),
    ("desc-endpoint-twice", "one address may name two endpoints", "descriptor.zig", "                    if (addresses & bit != 0) return error.BadStructure;\n", "", "descriptor"),
    ("desc-endpoint-zero", "endpoint number 0 is accepted", "descriptor.zig", "        if (e.address & 0x0f == 0 or e.address & 0x70 != 0)", "        if (e.address & 0x70 != 0)", "descriptor"),
    ("desc-max-packet", "wMaxPacketSize keeps its transaction bits", "descriptor.zig", "self.max_packet_raw & 0x7ff", "self.max_packet_raw & 0x1fff", "descriptor"),
    ("desc-mps0", "any bMaxPacketSize0 passes at full speed", "descriptor.zig", "            8, 16, 32, 64 => raw,\n            else => error.BadValue,", "            else => raw,", "descriptor"),
    ("plan-packet-size", "packet sizes the speed forbids are bound", "enumeration.zig", "        if (!packetSizeAllowed(b.in, speed)) continue;\n", "", "core"),
    ("enum-one-at-a-time", "two devices may be at the default address", "host.zig", "return self.bus_owner == null and self.enumerator.step == .idle;", "return self.enumerator.step == .idle;", "core"),
    ("enum-mps0-update", "endpoint 0 keeps the assumed packet size", "enumeration.zig", "                if (mps == d.max_packet0) return self.getDevice(host);", "                if (mps != 0) return self.getDevice(host);", "core"),
    ("enum-config-length", "a configuration longer than the buffer is asked for", "enumeration.zig", "                if (c.total_length > self.dma.bytes.len) return self.nextConfiguration(host);\n", "", "core"),
    ("port-debounce", "no debounce", "port.zig", "debounce_ns = 100 * ms", "debounce_ns = 0 * ms", "core"),
    ("port-replaced", "a device swapped between two looks goes unnoticed", "port.zig", "const replaced = s.changed.connect and self.state != .empty and self.state != .debounce;", "const replaced = false;", "core"),
    ("port-tries", "a failing port is tried for ever", "port.zig", "        if (self.tries >= max_tries) {", "        if (self.tries == 255) {", "core"),
    ("hub-depth", "five hubs in a row are not the limit", "host.zig", "if (self.devices[device].tier > max_hub_tiers) return;", "if (self.devices[device].tier > max_hub_tiers + 1) return;", "core"),
    ("hub-children", "what hangs below a pulled hub is forgotten", "host.zig", "                        stack[len] = child;\n                        len += 1;", "                        stack[len] = child;", "core"),
    ("hub-tt", "the wrong translator is named below a second hub", "host.zig", "if (up.speed == .high) .{ .hub = hub, .port = ref.port } else up.tt;", ".{ .hub = hub, .port = ref.port };", "core"),
    ("hub-route", "every hub tier writes the same route digit", "host.zig", "<< @intCast(4 * (up.tier - 1))", "<< @intCast(0 * (up.tier - 1))", "core"),
    ("hid-signed", "values are not sign extended", "hid_report.zig", "if (self.logical_min < 0 and v >>", "if (self.logical_min < -1 << 30 and v >>", "hid"),
    ("hid-max-unsigned", "25 FF means -1 even when the minimum is 0", "hid_report.zig", "if (self.global.logical_min < 0) s else @bitCast(u),", "s,", "hid"),
    ("hid-page-late", "all short usages take the page at the main item", "hid_report.zig", "            if (u.first >> 16 == self.global.usage_page) return;\n", "", "hid"),
    ("hid-page-early", "short usages keep the page at the usage", "hid_report.zig", "            u.* = self.paged(u.*);", "            _ = self.paged(u.*);", "hid"),
    ("hid-depth", "collections nest without limit", "hid_report.zig", "if (self.depth == max_collection_depth) return error.TooComplex;", "if (self.depth == max_collection_depth) return;", "hid"),
    ("hid-report-bits", "a report may be any size", "hid_report.zig", "        if (bits > max_report_bits - offset) return error.TooComplex;\n", "", "hid"),
    ("hid-value-bounds", "a field past the end of a short report reads as zero", "hid_report.zig", "        if (at + self.size > bits.len * 8) return null;\n        var v", "        if (at + self.size > bits.len * 8) return 0;\n        var v", "hid"),
    ("key-rollover", "ErrorRollOver releases every key", "input.zig", "and u & 0xffff >= 1 and u & 0xffff <= 3) return;", "and u & 0xffff > 0xffff) return;", "hid"),
    ("key-array-order", "a key array overrides the modifier bits", "input.zig", "            if (f.kind != .input or f.report_id != id or !f.flags.variable) continue;\n", "            if (f.kind != .input or f.report_id != id) continue;\n            if (!f.flags.variable) {\n                array(d, f, bits, &keys, &extra);\n                continue;\n            }\n", "hid"),
    ("key-release-on-unplug", "keys stay down when the keyboard goes", "hid.zig", "        self.decoder.releaseAll(self.sink(host));\n", "        _ = host;\n", "core"),
    ("pointer-range", "a coordinate outside the logical range is believed", "input.zig", "                    if (v < f.logical_min or v > f.logical_max) continue;\n", "", "hid"),
    ("csw-tag", "a status for another command is accepted", "scsi.zig", "    if (std.mem.readInt(u32, b[4..8], .little) != tag) return error.Invalid;\n", "    _ = tag;\n", "storage"),
    ("csw-residue", "a residue larger than the transfer is accepted", "scsi.zig", "    if (residue > length) return error.Invalid;\n", "    _ = length;\n", "storage"),
    ("bot-short-passed", "a short read that says passed counts as complete", "storage.zig", "        if (self.data_actual != self.command.length) return self.onSense(host, l, .retry);\n", "        if (self.data_actual > self.command.length) return self.onSense(host, l, .retry);\n", "storage"),
    ("bot-give-up", "reset recovery is repeated for ever", "storage.zig", "        if (self.recoveries > max_recoveries) return", "        if (self.recoveries == 255) return", "storage"),
    ("disk-bounds", "a request may run past the last block", "storage.zig", "or r.blocks > l.capacity.blocks - r.lba) return error.OutOfRange;", "or r.blocks > l.capacity.blocks) return error.OutOfRange;", "storage"),
    ("disk-protected", "writes to a protected disk are sent", "storage.zig", "            if (r.op == .write and l.write_protected) return error.WriteProtected;\n", "", "storage"),
    ("disk-capacity", "a byte count over 2^64 is accepted", "scsi.zig", "    if (last >= @as(u64, std.math.maxInt(u64)) / size) return error.Unsupported;\n", "    if (last == std.math.maxInt(u64)) return error.Unsupported;\n", "storage"),
    ("disk-medium", "requests survive a change of medium", "storage.zig", "                while (l.head) |q| finish(l, q, .no_medium);\n", "", "storage"),
    ("residue-size", "a disk that takes back its own size is believed", "storage.zig", "                self.misstates = true;\n", "", "storage"),
    ("residue-name", "a disk that takes back its name is dropped", "storage.zig", "                if (said > self.command.length - residue) return self.command.length -| said;\n", "                _ = said;\n", "storage"),
    ("residue-any", "a name that is taken back makes all it says unbelievable", "storage.zig", "return self.command.length -| said;", "{\n                    self.misstates = true;\n                    return 0;\n                }", "storage"),
    ("reach-transfer", "a transfer may go where the controller cannot", "xhci.zig", "        if (t.length != 0 and !self.reaches(t.buffer, t.length)) return error.Invalid;\n", "", "xhci"),
    ("reach-own", "memory of the controller's own may lie where it cannot", "xhci.zig", "        if (!self.reaches(d.phys, len)) {", "        if (len == 0) {", "xhci"),
    ("reach-32", "a controller with 32 address bits gets more", "xhci.zig", "else @min(self.options.reach, 1 << 32);", "else self.options.reach;", "xhci"),
    ("cache-reset", "a reset of the disk loses nothing", "scsi.zig", "        return self.key == 0x6 and self.asc == 0x29;\n", "        return false;\n", "storage"),
    ("cache-deferred", "an error of an earlier write is taken for this command's", "scsi.zig", "        if (self.deferred) return .retry;\n", "", "storage"),
    ("cache-deferred-lost", "an error of an earlier write is nobody's", "scsi.zig", "        if (self.deferred) return self.key > 1;\n", "", "storage"),
    ("cache-sense-lost", "sense data that went astray said nothing of the cache", "storage.zig", "(outcome != .passed or sense.losesWrites()", "(sense.losesWrites()", "storage"),
    ("cache-writes", "writes go on over what was lost", "storage.zig", "if (l.lost and r.op != .read) return refuse(l, r);", "if (l.lost and r.op == .flush) return refuse(l, r);", "storage"),
    ("cache-one-flush", "only the first of the flushes that wait is told", "storage.zig", "            if (q == null) {\n                l.lost = false;", "            {\n                l.lost = false;", "storage"),
    ("cache-for-ever", "a flush that has told of the loss does not end it", "storage.zig", "                l.lost = false;\n                l.unflushed = false;\n", "                l.unflushed = false;\n", "storage"),
    ("cache-flush-again", "a flush that the disk gave up is tried again", "scsi.zig", "(self.key == 0xb or self.key == 0 and refused)", "(self.key == 0xff and refused)", "storage"),
    ("cache-flush-late", "a flush that had not begun fails", "scsi.zig", "!self.deferred and (self.key == 0xb or self.key == 0 and refused)", "!self.deferred and (self.key > 1 or refused)", "storage"),
    ("cache-flush-any", "what a write is told of ends the flush", "storage.zig", "flushing and sense.endsFlush(self.refused)", "(flushing or l.lost == false) and sense.endsFlush(self.refused)", "storage"),
    ("cache-bus", "a command lost on the bus takes the disk's word with it", "storage.zig", "if (l.state != .ready or !l.unflushed) return", "if (true) return", "storage"),
    ("cache-bus-refused", "a flush lost on the bus is taken for one that the disk gave up", "storage.zig", "self.refused = false;", "self.refused = true;", "storage"),
    ("cache-flushed", "a flush that is done does not count", "storage.zig", "        if (r.op == .flush) {\n            l.unflushed = false;\n", "        if (r.op == .flush) {\n", "storage"),
    ("xhci-link-toggle", "the cycle bit is not toggled at the end of a ring", "xhci.zig", "                self.enqueue = 0;\n                self.cycle ^= 1;", "                self.enqueue = 0;", "xhci_disk"),
    ("xhci-boundary", "a TRB may cross a 64 KiB boundary", "xhci.zig", "@min(left, 0x10000 - @as(u32, @intCast(at & 0xffff)))", "@min(left, 0x10000)", "xhci"),
    ("xhci-td-size", "TD Size is always 0", "xhci.zig", "piece | td_size << 17", "piece | (td_size & 0) << 17", "xhci"),
    ("xhci-stale-event", "an event for a finished transfer ends the next one", "xhci.zig", "        if (offset >= t.hc.count) return;\n", "        if (offset >= t.hc.count) return self.giveBack(e, t, .ok, 0);\n", "xhci"),
    ("xhci-residue", "a short packet counts as a full one", "xhci.zig", "self.bytesThrough(e, t, offset) -| residue;", "self.bytesThrough(e, t, offset) -| (residue & 0);", "xhci"),
    ("xhci-reset-endpoint", "a halted endpoint is not reset", "xhci.zig", "Code.babble => self.resetEndpoint(index, dci),", "Code.babble => self.devices[index].endpoints[dci].state = .running,", "xhci"),
    ("xhci-timeout", "transfers never time out", "xhci.zig", "if (e.state != .running or now < t.hc.deadline_ns) continue;", "if (e.state != .running or now < t.hc.deadline_ns or now > 0) continue;", "xhci"),
    ("host-deadline", "poll does not say when a request in flight must be timed out", "host.zig", "        const waiting = self.hc.deadline();", "        const waiting: ?u64 = null;", "xhci"),
    ("xhci-command-timeout", "a hung command is waited for", "xhci.zig", "else if (self.commands.used > 0 and now >= self.pending[self.oldest].deadline)", "else if (self.commands.used > 0 and now == 0)", "xhci"),
    ("xhci-abort-timeout", "a hung abort is waited for", "xhci.zig", "            if (now >= end) return self.die();\n", "            if (now >= end and now == 0) return self.die();\n", "xhci"),
    ("xhci-dead", "internal errors are ignored", "xhci.zig", "(sts_system_error | sts_controller_error | sts_halted) != 0) return self.die();", "(sts_system_error & sts_controller_error) != 0) return self.die();", "xhci"),
    ("xhci-context-size", "64-byte contexts are laid out as 32", "xhci.zig", "if (hcc & 4 != 0) 64 else 32", "if (hcc & 4 != 0) 32 else 32", "xhci"),
    ("xhci-port-disable", "acknowledging a change writes back the enabled bit", "xhci.zig", "self.writePort(port, v & Portsc.keep | bits);", "self.writePort(port, self.readPort(port) & (Portsc.keep | Portsc.enabled) | bits);", "xhci"),
    ("xhci-scratchpads", "the high bits of the scratchpad count are lost", "xhci.zig", "(p2 >> 21 & 31) << 5 | p2 >> 27", "(p2 >> 21 & 0) << 5 | p2 >> 27", "xhci"),
    ("xhci-slot-memory", "a slot's memory is freed while the controller has it", "xhci.zig", "        self.disableSlot(d, index);\n    }\n\n    /// Ends all", "        self.disableSlot(d, index);\n        if (d.input) |m| self.platform.dmaFree(m);\n        d.input = null;\n        if (d.output) |m| self.platform.dmaFree(m);\n        d.output = null;\n    }\n\n    /// Ends all", "xhci"),
    ("xhci-interval", "full-speed bInterval is taken as an exponent", "xhci.zig", ".low, .full => 3 + @as(u8, std.math.log2_int(u8, @max(c.interval, 1))),", ".low, .full => @min(c.interval, 15),", "xhci"),
]

# The audit's own list (AUDIT.md), chosen without regard to the one above.
M += [
    ("a-sense-whole", "recovered means done, data or no data", "storage.zig", "self.data_actual = if (self.whole) self.command.length else 0;", "self.data_actual = self.command.length;", "storage"),
    ("a-sense-never-whole", "recovered never means done", "storage.zig", "self.data_actual = if (self.whole) self.command.length else 0;", "self.data_actual = 0;", "storage"),
    ("a-csw-min", "the residue is not subtracted from what arrived", "storage.zig", "@min(self.data_actual, self.command.length - self.takenBack(csw.status == .passed, csw.residue))", "self.data_actual", "storage"),
    ("a-csw-signature", "a status without its signature is accepted", "scsi.zig", "    if (std.mem.readInt(u32, b[0..4], .little) != 0x53425355) return error.Invalid; // \"USBS\"\n", "", "storage"),
    ("a-csw-phase", "a phase error is only a failed command", "scsi.zig", "        2 => return error.PhaseError,", "        2 => .failed,", "storage"),
    ("a-csw-length", "a status of any length is read", "scsi.zig", "    if (b.len != csw_len) return error.Invalid;", "    if (b.len < csw_len - 1) return error.Invalid;", "storage"),
    ("a-toggles", "the controller keeps its toggles after reset recovery", "storage.zig", "        self.phase = .restarting;\n        host.hc", "        self.phase = .restarting;\n        if (host.now > 0) return self.onRestarted(host, true);\n        host.hc", "adversary"),
    ("a-toggles-busy", "a refused restart of the pipes is not tried again", "storage.zig", "            error.Busy => self.phase = .restart,", "            error.Busy => {},", "storage"),
    ("a-reset-out", "only one halt is cleared in reset recovery", "storage.zig", "                self.phase = .reset_out;\n                self.control(host, request.clearEndpointHalt(self.out));", "                self.restartPipes(host);", "storage"),
    ("a-csw-retry", "a stalled status is asked for again without end", "storage.zig", "t.status == .stalled and !self.csw_retried", "t.status == .stalled", "storage"),
    ("a-luns", "the unit count is not capped", "storage.zig", "                if (last > 15) last = 0;\n", "                if (last > 15) last = 3;\n", "storage"),
    ("a-zero-blocks", "a request for no blocks is taken", "storage.zig", "if (r.blocks == 0 or r.lba", "if (r.lba", "storage"),
    ("a-spin-deadline", "a unit that is never ready is asked for ever", "storage.zig", "                if (host.now >= l.give_up_at) return drop(l);\n", "", "storage"),
    ("a-retries", "a failing request is retried for ever", "storage.zig", "                if (l.retries <= max_retries) {\n                    l.wait_until", "                if (l.retries <= 200) {\n                    l.wait_until", "storage"),
    ("a-bus-leak", "a device too many keeps the bus", "host.zig", "            p.enumerated(false, self.now);\n            if (ref.hub == null)", "            if (ref.hub == null)", "core"),
    ("a-disable", "a failed device stays on at the default address", "port.zig", "            .disabling => if (!s.enabled or", "            .disabling => if (now > 0 or", "core"),
    ("a-enum-deadline", "one enumeration may take as long as its retries last", "enumeration.zig", "        if (host.now >= self.give_up_at) return host.enumerationFailed(.no_response);\n", "", "core"),
    ("a-disable-deadline", "a port that cannot be switched off keeps the bus", "port.zig", " or s.superspeed_port or now >= self.deadline) {", " or s.superspeed_port) {", "core"),
    ("a-disable-held", "the bus is given back before the port is off", "host.zig", "|p| p.state == .disabling else false;", "|p| p.state == .disabling and self.now == 0 else false;", "core"),
    ("a-turns", "the bus goes to whichever port answers first", "host.zig", ">= ahead * turn_ns;", ">= ahead * 0;", "core"),
    ("a-turn-lapses", "a port that does not take its turn keeps it", "host.zig", "        return self.now -| self.bus_used_at >= ahead * turn_ns;", "        return ahead == 0;", "core"),
    ("a-turn-one", "after one turn is missed it is every port for itself", "host.zig", ">= ahead * turn_ns;", ">= @min(ahead, 1) * turn_ns;", "core"),
    ("a-late-news", "a leaving device is still enumerated", "enumeration.zig", "        if (self.step == .idle or self.step == .aborted) return;\n", "", "core"),
    ("a-full-speed-hub", "a full-speed hub may have high-speed children", "host.zig", "            if (up.speed == .full and d.speed == .high) d.speed = .full;\n", "", "core"),
    ("a-hub-power", "a hub port stays off after an over-current", "hub.zig", "self.power_after = s.changed.over_current and !s.over_current and !s.powered;", "self.power_after = false;", "core"),
    ("a-hub-power-early", "a hub port is powered while the over-current lasts", "hub.zig", "s.changed.over_current and !s.over_current and !s.powered;", "s.changed.over_current and !s.powered;", "core"),
    ("a-hub-mask", "a hub may report ports it does not have", "hub.zig", "map & self.portMask()", "map", "core"),
    ("a-hub-errors", "a hub that fails is asked for ever", "hub.zig", "        if (self.errors >= max_errors) return self.fail(host);", "        if (self.errors >= 250) return self.fail(host);", "core"),
    ("a-hub-status-errors", "a status pipe that fails is asked for ever", "hub.zig", "if (self.status_errors >= max_status_errors)", "if (self.status_errors >= 250)", "core"),
    ("a-hub-short-status", "a short port status is read", "hub.zig", "if (!ok or data.len < 4) return self.controlError(host);", "if (!ok or data.len < 1) return self.controlError(host);", "core"),
    ("a-port-recovery", "no recovery time after a reset", "port.zig", "            .recovering => if (now >= self.deadline) {", "            .recovering => if (now > 0) {", "core"),
    ("a-port-reset-timeout", "a reset that never ends is waited for", "port.zig", "                } else if (now >= self.deadline) self.retry(now);", "                }", "core"),
    ("a-port-disabled", "a port switched off under a device goes unnoticed", "port.zig", "                self.lost(now);\n                return .detach;", "                return .none;", "core"),
    ("a-hid-errors", "a failing input pipe is asked for ever", "hid.zig", "        if (self.errors >= max_errors) return self.fail(host);", "        if (self.errors >= 250) return self.fail(host);", "core"),
    ("a-hid-longest", "a report longer than the buffer is asked for", "hid.zig", "longest == 0 or longest > max_input", "longest == 0", "core"),
    ("a-key-array-size", "an array of any size is walked", "input.zig", "    if (f.count > max_array) return;\n", "", "hid"),
    ("a-key-array-short", "an array cut short is believed", "input.zig", "    if (f.value(bits, f.count - 1) == null) return; // cut short: says nothing reliable\n", "    if (f.value(bits, 0) == null) return;\n", "hid"),
    ("a-usage-before", "a range starts one element late", "hid_report.zig", "@as(u64, u.last - u.first) + 1;", "@as(u64, u.last - u.first) + 2;", "hid"),
    ("a-usage-end", "an element past the last usage gets one", "hid_report.zig", "            if (n <= r.last - r.first) return r.first + n;", "            return r.first +% n;", "hid"),
    ("a-name", "invisible and turning characters stay in names", "descriptor.zig", ", 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f", "", "descriptor"),
    ("a-abort-pointer", "an abort clears the high half of the ring's address", "xhci.zig", "self.commands.dma.phys | 1 << 2);", "1 << 2);", "adversary"),
    ("a-abort-renew", "commands behind an aborted one are blamed for it", "xhci.zig", "                for (&self.pending) |*c| c.deadline = renewed;\n", "                if (renewed == 0) return;\n", "adversary"),
    ("a-stop-aborted", "a buffer comes back although Stop Endpoint was aborted", "xhci.zig", "if (code == Code.command_aborted) self.die() else if (d.state == .open) self.endpointStopped", "if (d.state == .open) self.endpointStopped", "adversary"),
    ("a-disable-aborted", "memory is freed although Disable Slot was aborted", "xhci.zig", ".disable_slot => if (code == Code.command_aborted) self.die() else self.slotDisabled(d),", ".disable_slot => self.slotDisabled(d),", "adversary"),
    ("a-open-ring", "endpoint 0 is marked before it has a ring", "xhci.zig", "        const ring: Ring = try .init(self);\n        d.endpoints[1] = .{ .state = .running, .ring = ring,", "        d.endpoints[1].state = .running;\n        const ring: Ring = try .init(self);\n        d.endpoints[1] = .{ .state = .running, .ring = ring,", "adversary"),
    ("a-configure-ring", "an endpoint is marked before it has a ring", "xhci.zig", "            const ring: Ring = try .init(self);\n            e.* = .{ .state = .moving,", "            e.state = .moving;\n            d.adding |= @as(u32, 1) << @intCast(dci);\n            const ring: Ring = try .init(self);\n            e.* = .{ .state = .moving,", "adversary"),
    ("a-stopped-halted", "an endpoint that halted while being stopped is not reset", "xhci.zig", "        if (e.halted or self.isHalted(index, dci)) return self.resetEndpoint", "        if (e.halted) return self.resetEndpoint", "adversary"),
    ("a-stopped-rewind", "a transfer caught half done starts over", "xhci.zig", "        if (late) return self.moveDequeue(index, dci);", "        if (late or e.head != null) return self.moveDequeue(index, dci);", "adversary"),
    ("a-restart-busy", "toggles are restarted under a running transfer", "xhci.zig", "            if (e.state != .running or e.head != null) return error.Busy;\n", "", "adversary"),
    ("a-restart-dequeue", "a restarted endpoint begins at the wrong place", "xhci.zig", "const dequeue = e.ring.phys(e.ring.enqueue) | e.ring.cycle;", "const dequeue = e.ring.phys(0) | 1;", "adversary"),
    ("a-super-esit", "a device's bytes per interval are believed", "xhci.zig", "@min(c.bytes_per_interval, c.max_packet * burst)", "c.bytes_per_interval", "xhci"),
    ("a-interrupt-burst", "an interrupt endpoint may burst sixteen packets", "enumeration.zig", "if (periodic) @min(c.max_burst, 2) else c.max_burst", "c.max_burst", "xhci"),
    ("a-root-power", "a root port stays off after an over-current", "xhci.zig", " == 0) bits |= Portsc.power;", " == 1) bits |= Portsc.power;", "adversary"),
    ("a-slot-taken", "a slot number already in use is accepted", "xhci.zig", " and self.slot_device[slot] == no_device;", ";", "adversary"),
    ("a-event-lost", "lost events are ignored", "xhci.zig", "if (trb.status >> 24 == 21) self.die()", "if (trb.status >> 24 == 99) self.die()", "adversary"),
]


# Ethernet over USB.
M += [
    ("net-group", "a group's address is a card's", "net_frames.zig", "bytes.len != 6 or bytes[0] & 1 != 0", "bytes.len != 6", "net"),
    ("net-nothing", "an address of zeros is a card's", "net_frames.zig", "    if (std.mem.allEqual(u8, bytes, 0)) return null;\n", "", "net"),
    ("net-text", "text of any length is an address", "net_frames.zig", "if (text.len != 12) return null;", "if (text.len < 12) return null;", "net"),
    ("net-empty", "no empty packet after a full one", "net_frames.zig", "length % max_packet == 0;", "length % max_packet == 0 and length == 0;", "net"),
    ("net-packet-zero", "a packet size of 0 is divided by", "net_frames.zig", "return max_packet != 0 and length", "return length", "net"),
    ("plan-packet-zero", "an interrupt pipe without a packet size is bound", "enumeration.zig", ".interrupt => n != 0 and n <=", ".interrupt => n <=", "core"),
    ("plan-packet-out", "the packet size of the pipe out is not looked at", "enumeration.zig", "        if (b.out) |o| if (!packetSizeAllowed(o, speed)) continue;\n", "", "core"),
    ("ecm-long", "a frame may be any size", "net_frames.zig", "transfer.len < min_frame or transfer.len > max_frame", "transfer.len < min_frame", "net"),
    ("ecm-short", "a frame may be shorter than its header", "net_frames.zig", "transfer.len < min_frame or transfer.len > max_frame", "transfer.len > max_frame", "net"),
    ("ecm-other-union", "another interface's union is taken", "net_frames.zig", "b[3] != control.interface.number or b[4] == b[3]", "b[4] == b[3]", "net"),
    ("ecm-same", "one interface may be control and data", "net_frames.zig", "b[3] != control.interface.number or b[4] == b[3]", "b[3] != control.interface.number", "net"),
    ("ecm-union-twice", "of two unions the last counts", "net_frames.zig", "b.len < 5 or data != null", "b.len < 5", "net"),
    ("ecm-ether-twice", "of two Ethernet descriptors the last counts", "net_frames.zig", "b.len < 13 or string != null", "b.len < 13", "net"),
    ("ecm-union-short", "a union without a data interface is read", "net_frames.zig", "b.len < 5 or data != null", "data != null", "net"),
    ("ecm-ether-short", "a short Ethernet descriptor is read", "net_frames.zig", "b.len < 13 or string != null", "string != null", "net"),
    ("ecm-segment", "a card for smaller frames is taken", "net_frames.zig", "                        if (std.mem.readInt(u16, b[8..10], .little) < 1514) return null;\n", "", "net"),
    ("ecm-no-address", "a card without an address is taken", "net_frames.zig", "string == null or string.? == 0", "string == null", "net"),
    ("ecm-news-interface", "another interface's news are taken", "net_frames.zig", "        if (std.mem.readInt(u16, b[4..6], .little) != control_interface) return null;\n", "        _ = control_interface;\n", "net"),
    ("ecm-news-type", "anything that comes is news", "net_frames.zig", "b.len < 8 or b[0] != 0xa1", "b.len < 8", "net"),
    ("ecm-speed-length", "a speed with another length is read", "net_frames.zig", "b.len < 16 or std.mem.readInt(u16, b[6..8], .little) != 8", "b.len < 16", "net"),
    ("rndis-answer-length", "an answer may be longer than what came", "net_frames.zig", "len < 12 or len > bytes.len", "len < 12", "net"),
    ("rndis-answer-short", "an answer without a status is read", "net_frames.zig", "        if (len < 16) return null;\n", "", "net"),
    ("rndis-status", "a refusal counts as an answer", "net_frames.zig", "if (status != 0) return", "if (status == 1) return", "net"),
    ("rndis-init-short", "a short answer to initialize is read", "net_frames.zig", "if (len < 44) return null;", "if (len < 16) return null;", "net"),
    ("rndis-version", "any version is spoken", "net_frames.zig", "get32(b, 16) != 1 or get32(b, 28) != 0", "get32(b, 28) != 0", "net"),
    ("rndis-medium", "any medium is Ethernet", "net_frames.zig", "get32(b, 16) != 1 or get32(b, 28) != 0", "get32(b, 16) != 1", "net"),
    ("rndis-max", "a device that takes no full frame is used", "net_frames.zig", "                if (max < header_len + 1514) return null;\n", "", "net"),
    ("rndis-value-before", "a value may lie in the answer's fixed part", "net_frames.zig", "from < 24 or from + n > len) return null;\n                return", "from + n > len) return null;\n                return", "net"),
    ("rndis-value-past", "a value may run past its message", "net_frames.zig", "from < 24 or from + n > len)", "from < 24 or from + n > bytes.len)", "net"),
    ("rndis-value-wraps", "where a value ends is reckoned in 32 bits", "net_frames.zig", "from < 24 or from + n > len)", "from < 24 or @as(u32, @truncate(from + n)) > len)", "net"),
    ("rndis-frame-before", "a frame may lie in the header", "net_frames.zig", "from >= header_len and from + n <= len", "from + n <= len", "net"),
    ("rndis-frame-past", "a frame may run into the next message", "net_frames.zig", "from + n <= len and n >=", "from + n <= b.len and n >=", "net"),
    ("rndis-frame-wraps", "where a frame ends is reckoned in 32 bits", "net_frames.zig", "from >= header_len and from + n <= len", "from >= header_len and @as(u32, @truncate(from + n)) <= len", "net"),
    ("rndis-frame-long", "a frame in a message may be any size", "net_frames.zig", "n >= min_frame and n <= max_frame)", "n >= min_frame)", "net"),
    ("rndis-frame-short", "a frame in a message may be shorter than its header", "net_frames.zig", "n >= min_frame and n <= max_frame)", "n <= max_frame)", "net"),
    ("rndis-message-short", "a message may be shorter than its header", "net_frames.zig", "len < header_len or len > b.len) {", "len > b.len) {", "net"),
    ("rndis-message-past", "a message may run past the transfer", "net_frames.zig", "len < header_len or len > b.len) {", "len < header_len) {", "net"),
    ("rndis-message-type", "any message holds a frame", "net_frames.zig", "get32(b, 0) != Kind.packet or len <", "len <", "net"),
    ("rndis-refused", "one bad frame ends the transfer", "net_frames.zig", "                f.refused += 1;\n            }\n", "                f.refused += 1;\n                return null;\n            }\n", "net"),
    ("rndis-set-offset", "the value of a set is said to lie elsewhere", "net_frames.zig", "put32(m, 20, 20);", "put32(m, 20, 28);", "net"),
    ("card-unasked", "network cards are bound though nobody asked", "enumeration.zig", "                if (!networks) continue;\n", "                if (!networks and out.len == 0) continue;\n", "net"),
    ("card-modem", "any communications device is a network card", "enumeration.zig", "                if (i.subclass != ethernet_control) continue;\n", "", "net"),
    ("card-data-class", "an interface of another class is a card's data", "enumeration.zig", "s.interface.number != data_interface or s.interface.class != descriptor.Class.cdc_data", "s.interface.number != data_interface", "net"),
    ("card-data-number", "any data interface is this card's", "enumeration.zig", "s.interface.number != data_interface or s.interface.class", "s.interface.class", "net"),
    ("card-notify-size", "an endpoint for the link is taken with any packet size", "enumeration.zig", "            b.notify = null;\n", "            b.notify = e;\n", "net"),
    ("card-notify-shared", "the endpoint for the link may be the one for frames", "enumeration.zig", "            if (mask & endpointBit(e) != 0) continue;\n", "", "net"),
    ("card-data-taken", "a card may take another driver's interface", "enumeration.zig", "        if (b.data) |d| if (numbers.isSet(d.interface)) continue;\n", "", "net"),
    ("card-data-kept", "a card's data interface stays free for another", "enumeration.zig", "        if (b.data) |d| numbers.set(d.interface);\n", "", "net"),
    ("card-setting", "the setting is not chosen", "enumeration.zig", "            if (data.alternate == 0) continue;\n", "            if (data.alternate != 0) continue;\n", "net"),
    ("card-setting-value", "the card is asked for setting 0", "enumeration.zig", "request.setInterface(data.interface, data.alternate)", "request.setInterface(data.interface, 0)", "net"),
    ("card-notify-endpoint", "the controller is not told of the endpoint for the link", "enumeration.zig", "            if (b.notify) |e| {\n                list[n] = endpointConfig(e, d.speed);\n                n += 1;\n", "            if (b.notify) |e| {\n                list[n] = endpointConfig(e, d.speed);\n", "net"),
    ("ecm-filter-lost", "a card that refuses the filter gets no driver", "net.zig", "            .filter => self.run(host),\n", "            .filter => if (ok) self.run(host),\n", "net"),
    ("ecm-filter-bits", "broadcasts are not asked for", "net.zig", " | frames.ecm.Filter.broadcast", "", "net"),
    ("ecm-address-retry", "the address is asked for once", "net.zig", "const max_attempts = 3;", "const max_attempts = 1;", "net"),
    ("ecm-skip-full", "the end of too long a frame is a frame", "net.zig", "            self.skipping = full;\n", "            self.skipping = false;\n", "net"),
    ("ecm-skip-ever", "after too long a frame nothing is one", "net.zig", "            self.skipping = full;\n", "            self.skipping = true;\n", "net"),
    ("ecm-refused-empty", "an empty packet counts as a bad frame", "net.zig", "else if (bytes.len != 0) self.refused", "else self.refused", "net"),
    ("ecm-rx-again", "a receive buffer is used once", "net.zig", "        if (!self.in.broken) host.submit(t) catch host.deviceFailed(self.device);\n", "", "net"),
    ("ecm-in-errors", "errors of the receiving pipe are never forgotten", "net.zig", "        self.in.errors = 0;\n", "", "net"),
    ("ecm-out-errors", "errors of the sending pipe are never forgotten", "net.zig", "        self.out.errors = 0;\n", "", "net"),
    ("ecm-errors-once", "each transfer of a broken pipe counts as an error", "net.zig", "        if (pipe.broken) return;\n", "", "net"),
    ("ecm-empty-packet", "no empty packet ends a full frame", "net.zig", "if (!self.rndis and frames.needsEmptyPacket(frame.len, self.max_packet_out))", "if (frame.len == 0)", "net"),
    ("ecm-end-busy", "a buffer is free while its empty packet is on its way", "net.zig", " and !self.tx_end[i].busy", "", "net"),
    ("ecm-send-short", "a frame shorter than its header is sent", "net.zig", "frame.len < frames.min_frame or ", "", "net"),
    ("ecm-send-long", "a frame of any length is sent", "net.zig", " or frame.len > frames.max_frame", "", "net"),
    ("ecm-send-timeout", "a frame that is not taken waits for ever", "net.zig", "                .timeout_ms = send_timeout_ms,\n", "", "net"),
    ("ecm-room-each", "room is told of again and again", "net.zig", "            self.wanted = false;\n", "", "net"),
    ("ecm-room-cleared", "nobody hears of room after a pipe was mended", "net.zig", "        if (pipe == &self.in) self.fill(host) else self.tellRoom(host);\n", "        if (pipe == &self.in) self.fill(host);\n", "net"),
    ("ecm-refill", "nothing is received after a pipe was mended", "net.zig", "        if (pipe == &self.in) self.fill(host) else self.tellRoom(host);\n", "        if (pipe != &self.in) self.tellRoom(host);\n", "net"),
    ("ecm-clear-endpoint", "the wrong pipe is cleared", "net.zig", "request.clearEndpointHalt(pipe.endpoint)", "request.clearEndpointHalt(if (pipe == &self.in) self.out.endpoint else self.in.endpoint)", "net"),
    ("ecm-clear-soon", "a pipe is mended without a pause", "net.zig", "if (!pipe.broken or host.now < pipe.retry_at) continue;", "if (!pipe.broken) continue;", "net"),
    ("ecm-clear-early", "a pipe is cleared with transfers on their way", "net.zig", "            if (self.queued(pipe)) continue;\n", "", "net"),
    ("ecm-clear-always", "a receiving pipe is cleared after any error", "net.zig", "self.pipeFailed(host, &self.in, t.status == .stalled)", "self.pipeFailed(host, &self.in, true)", "net"),
    ("ecm-clear-never", "a stalled receiving pipe is not cleared", "net.zig", "self.pipeFailed(host, &self.in, t.status == .stalled)", "self.pipeFailed(host, &self.in, false)", "net"),
    ("ecm-clear-out", "a sending pipe is not cleared after an error", "net.zig", "self.pipeFailed(host, &self.out, true)", "self.pipeFailed(host, &self.out, t.status == .stalled)", "net"),
    ("ecm-restart", "only the device counts its packets from the start", "net.zig", "                self.restartPipe(host);\n            },\n", "                self.mend = .restarting;\n                self.onRestarted(host, true);\n            },\n", "adversary"),
    ("ecm-restart-busy", "a controller without time is asked once", "net.zig", "            if (self.mend == .restart) self.restartPipe(host);\n", "", "net"),
    ("ecm-link-same", "a link that stays as it is is told of", "net.zig", "        if (std.meta.eql(link, self.link)) return;\n", "", "net"),
    ("ecm-link-first", "only the first of two in one transfer is heard", "net.zig", "            rest = rest[@min(len, rest.len)..];\n", "            rest = rest[@max(len, rest.len)..];\n", "net"),
    ("ecm-link-errors", "an endpoint for the link that never works is asked for ever", "net.zig", "            if (self.notify_errors >= max_errors) return;\n", "", "net"),
    ("ecm-removed", "nobody hears that a card is gone", "net.zig", "        if (self.announced) host.emit(.{ .network_removed = .{ .card = self.index } });\n", "        _ = host;\n", "net"),
    ("ecm-removed-unknown", "a card that was never there goes", "net.zig", "if (self.announced) host.emit(.{ .network_removed", "host.emit(.{ .network_removed", "net"),
    ("ecm-stopped-send", "frames are taken for a card that is gone", "net.zig", "        self.state = .stopped;\n", "", "net"),
    ("ecm-release", "a card's memory is not given back", "net.zig", "        if (self.dma) |d| host.platform.dmaFree(d);\n", "        _ = host;\n", "net"),
    ("ecm-card-range", "any number is a card", "host.zig", "        if (card >= self.networks.len) return error.NoCard;\n", "        if (card > self.networks.len) return error.NoCard;\n", "net"),
    ("ecm-place", "a card with a place taken takes it again", "host.zig", "if (n.state == .free)\n                return n.start", "if (n.state != .stopped)\n                return n.start", "net"),
    ("ecm-release-host", "a card is not released when its device closes", "host.zig", "        for (self.networks) |*n| if (n.state != .free and n.device == index) n.release(self);\n", "", "net"),
    ("phone-pad", "a message may fill its last packet", "net_frames.zig", "        if (!needsEmptyPacket(len, max_packet)) return len;\n", "        if (len != 0) return len;\n", "net"),
    ("phone-pad-length", "the byte more is not part of the message", "net_frames.zig", "        put32(out, 4, @intCast(len + 1));\n", "", "net"),
    ("phone-numbers", "any wireless controller is a phone", "net_frames.zig", "subclass == 1 and protocol == 3", "subclass == 1", "net"),
    ("phone-modem", "any modem is a phone", "net_frames.zig", "subclass == 2 and protocol == 0xff", "subclass == 2", "net"),
    ("phone-union", "the interface with the frames is always the next", "net_frames.zig", "raw.kind() != 0x24 or b.len < 5 or b[2] != 6", "raw.kind() != 0x25 or b.len < 5 or b[2] != 6", "net"),
    ("phone-union-self", "an interface may name itself for the frames", "net_frames.zig", "b[3] == control.interface.number and b[4] != b[3]", "b[3] == control.interface.number", "net"),
    ("phone-first", "a configuration with RNDIS is taken before one with ECM", "enumeration.zig", "                        self.second_best = self.configuration;\n                        return self.nextConfiguration(host);\n", "                        self.second_best = self.configuration;\n", "net"),
    ("phone-back", "without ECM a phone gets no driver", "enumeration.zig", "        if (self.second_best) |n| if (!self.went_back) {", "        if (self.second_best) |n| if (self.went_back) {", "net"),
    ("phone-any-other", "on the way to ECM any configuration is taken", "enumeration.zig", "                        if (!speaks(binds, false)) return self.nextConfiguration(host);\n", "", "net"),
    ("phone-takes", "a phone gets more than it takes", "net.zig", "        if (self.rndis and frames.rndis.packetLen(frame.len, self.max_packet_out) > self.device_takes) return error.BadLength;\n", "", "net"),
    ("phone-stale", "an answer to another question counts", "net.zig", "s.id != self.question", "s.id == 0", "net"),
    ("phone-refused", "who refuses is asked again", "net.zig", "                if (r.id != self.question) return false;\n", "                if (r.id != 0) return false;\n", "net"),
    ("phone-tries", "a phone that says nothing is asked for ever", "net.zig", "        if (self.attempts < max_attempts) return self.ask(host);\n        self.state = .unused;\n", "        self.ask(host);\n", "net"),
    ("phone-wait", "an answer that is late is not waited for", "net.zig", "        if (host.now >= self.give_up_at) return self.askAgain(host);\n", "        if (host.now != self.give_up_at) return self.askAgain(host);\n", "net"),
    ("phone-timed", "nobody wakes the driver to look again", "net.zig", "return self.look_at != null or (", "return (", "net"),
    ("phone-address", "any address is a phone's", "net.zig", "frames.cardAddress(v.value) orelse {", "frames.cardAddress(v.value) orelse if (v.value.len == 6) v.value[0..6].* else {", "net"),
    ("phone-alive", "a phone that asks whether anybody is there hears nothing", "net.zig", "                        self.talk = .answering;\n                        return self.send(host, request.sendEncapsulated(self.control_interface, @intCast(m.len)));\n", "                        _ = m;\n                        return if (!running) self.lookLater(host);\n", "net"),
    ("phone-news", "what a phone has to tell is not fetched", "net.zig", "if (self.rndis) self.has_news = true else", "if (!self.rndis)", "net"),
    ("phone-news-again", "news are fetched again and again", "net.zig", "        self.has_news = false;\n", "", "net"),
    ("phone-link", "a phone's link is always up", "net.zig", "        self.link.up = up;\n        if (self.announced)", "        if (self.announced)", "net"),
    ("phone-frames", "only the first frame of a transfer is taken", "net.zig", "            while (it.next()) |frame| {", "            if (it.next()) |frame| {", "net"),
    ("phone-frames-refused", "bad frames in a transfer are not counted", "net.zig", "            self.refused +%= it.refused;\n", "", "net"),
    ("phone-stop-look", "a phone that is gone is still looked at", "net.zig", "        self.talk = .idle;\n        self.look_at = null;\n", "        self.talk = .idle;\n", "net"),
]

def main():
    # A terminal that goes, or a kill, ends the suites too: they have sessions of their own.
    for s in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(s, lambda *_: sys.exit(1))
    args = sys.argv[1:]
    if args[0] == "-j":  # N workers, each with a copy and a cache of its own
        n, zig = int(args[1]), args[2]
        names = args[3:] or [m[0] for m in M]
        print("| mutation | file | result | tests red |\n|---|---|---|---|", flush=True)
        workers = [subprocess.Popen([sys.executable, "-I", os.path.abspath(__file__), zig] + names[i::n], stdout=subprocess.PIPE, text=True) for i in range(n) if names[i::n]]
        try:
            rows = [w.communicate()[0].splitlines()[2:] for w in workers]
        finally:
            for w in workers:
                if w.poll() is None:
                    w.terminate()
        print("\n".join(sorted(sum(rows, []), key=lambda r: names.index(r.split("`")[1]))))
        sys.exit(max(w.returncode for w in workers))
    zig, only = os.path.abspath(args[0]), set(args[1:])
    work = tempfile.mkdtemp(prefix="zusb-mut-")
    copy = work + "/p"
    shutil.copytree(HERE, copy, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
    bad = 0
    print("| mutation | file | result | tests red |\n|---|---|---|---|")
    for name, what, file, find, replace, suite in M:
        if only and name not in only:
            continue
        path = "%s/src/%s" % (copy, file)
        text = open(path).read()
        if text.count(find) != 1:
            bad += 1
            print("| `%s`: %s | `src/%s` | **snippet found %d times** | |" % (name, what, file, text.count(find)), flush=True)
            continue
        open(path, "w").write(text.replace(find, replace))
        try:
            r = subprocess.Popen([zig, "build", *("test-" + x for x in suite.split()), "-j2", "--cache-dir", os.environ.get("MUTATE_CACHE") or work + "/cache"], cwd=copy, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
            out, code = r.communicate(timeout=600)[0], r.returncode
        except subprocess.TimeoutExpired:
            # The test program, too, not only the build that started it.
            os.killpg(r.pid, signal.SIGKILL)
            r.wait()
            out, code = "error: 'hang.test.(the suite did not end)' failed", 1
        except BaseException:
            os.killpg(r.pid, signal.SIGKILL)
            raise
        finally:
            open(path, "w").write(text)
        if re.search(r"DiskQuota|NoSpaceLeft|quota exceeded", out):
            sys.exit("out of disk space in %s; results from here on would mean nothing" % work)
        red = sorted(set(re.findall(r"error: '[\w.]*?\.test\.(.*?)' (?:failed|leaked|terminated|crashed|logged)", out)))
        if not red and code and re.search(r"panic|terminated|signal|crash", out):
            red = ["(the suite crashed)"]
        if code and not red:
            result = "**does not compile**"
            sys.stderr.write(out[:1500] + "\n")
        else:
            result = "red" if red else "**survived**"
        bad += not result == "red"
        shown = "; ".join(red[:3]) + ("; and %d more" % (len(red) - 3) if len(red) > 3 else "")
        print("| `%s`: %s | `src/%s` | %s | %d: %s |" % (name, what, file, result, len(red), shown), flush=True)
    sys.exit(1 if bad else 0)


main()
