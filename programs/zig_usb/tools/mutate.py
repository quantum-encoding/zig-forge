#!/usr/bin/env python3
"""Break one rule at a time and see which test notices.

    python3 -I tools/mutate.py ZIG [id ...]          # from programs/zig_usb

Works on a copy in $TMPDIR (about 1 GB with its build cache, left there), so the tree is never
touched. Each mutation replaces one snippet
that must occur exactly once, runs the suite named with it (`zig build test-<suite>`), and must
turn at least one test red. A mutation that does not compile is an error of this list, not a
catch. Prints the table for MUTATIONS.md; exit 1 if any survived or did not compile.
"""
import os, re, shutil, subprocess, sys, tempfile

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
    ("xhci-port-disable", "acknowledging a change writes back the enabled bit", "xhci.zig", "self.writePort(port, self.readPort(port) & Portsc.keep | bits);", "self.writePort(port, self.readPort(port) & (Portsc.keep | Portsc.enabled) | bits);", "xhci"),
    ("xhci-scratchpads", "the high bits of the scratchpad count are lost", "xhci.zig", "(p2 >> 21 & 31) << 5 | p2 >> 27", "(p2 >> 21 & 0) << 5 | p2 >> 27", "xhci"),
    ("xhci-slot-memory", "a slot's memory is freed while the controller has it", "xhci.zig", "        self.disableSlot(d, index);\n    }\n\n    /// Ends all", "        self.disableSlot(d, index);\n        if (d.input) |m| self.platform.dmaFree(m);\n        d.input = null;\n        if (d.output) |m| self.platform.dmaFree(m);\n        d.output = null;\n    }\n\n    /// Ends all", "xhci"),
    ("xhci-interval", "full-speed bInterval is taken as an exponent", "xhci.zig", ".low, .full => 3 + @as(u8, std.math.log2_int(u8, @max(c.interval, 1))),", ".low, .full => @min(c.interval, 15),", "xhci"),
]


def main():
    zig, only = os.path.abspath(sys.argv[1]), set(sys.argv[2:])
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
            r = subprocess.run([zig, "build", "test-" + suite, "-j2", "--cache-dir", work + "/cache"], cwd=copy, capture_output=True, text=True, timeout=600)
            out, code = r.stderr + r.stdout, r.returncode
        except subprocess.TimeoutExpired:
            out, code = "error: 'hang.test.(the suite did not end)' failed", 1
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
