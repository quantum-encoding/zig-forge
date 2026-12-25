#!/usr/bin/env python3
"""Break one rule at a time, run the suite, and record what turned red.

    python3 -I tools/mutate.py <zig> <work dir> [mutation-id ...]

Each mutation replaces one snippet, which must occur exactly once, in a copy of this package
under <work dir>; the tree itself is never edited. Two copies run at once. The property tests
run only when the unit tests stay green. A mutation that does not compile is reported as
invalid, not as caught. Prints a Markdown table for MUTATIONS.md; exit 1 if any survived or
was invalid.
"""
import concurrent.futures
import os
import queue
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORKERS = 2

H, K, F, C, S, L = ("src/huffman.zig", "src/hpack.zig", "src/fields.zig", "src/connection.zig",
                    "src/server.zig", "src/client.zig")
FR = "src/frame.zig"
X = "src/secure.zig"
# id, what is broken, file, find, replace
M = [
    ("huff-table", "two symbols of the table swapped ('0' and '1')", H, ".{ .bits = 0x0, .len = 5 }, .{ .bits = 0x1, .len = 5 },", ".{ .bits = 0x1, .len = 5 }, .{ .bits = 0x0, .len = 5 },"),
    ("huff-eos", "EOS in the data is ignored", H, ".eos => return error.EosInData,", ".eos => {},"),
    ("huff-pad-long", "padding over 7 bits is accepted", H, "if (machine.depth[state] > 7) return error.PaddingTooLong;", ""),
    ("huff-pad-ones", "padding that is not ones is accepted", H, "if (!machine.all_ones[state]) return error.PaddingNotOnes;", ""),
    ("int-cap", "integers may have any number of octets", K, "const max_continuation = 5;", "const max_continuation = 9;"),
    ("index-zero", "index 0 is taken as the first static entry", K, "if (index == 0) return null;\n    if (index <= static_table.entries.len) return static_table.entries[index - 1];", "if (index <= static_table.entries.len) return static_table.entries[@max(index, 1) - 1];"),
    ("table-overhead", "table entries cost no 32 octets", K, "t.evictTo(t.max_size - len - entry_overhead);", "t.evictTo(t.max_size - len);"),
    ("size-update-late", "a size update after a field is accepted", K, "if (fields_seen) return error.InvalidSizeUpdate;", ""),
    ("size-update-limit", "a size update over our limit is accepted", K, "if (size > d.limit) return error.InvalidSizeUpdate;", "if (size > d.table.capacity) return error.InvalidSizeUpdate;"),
    ("size-update-owed", "a size update the peer owes is not required", K, "if (d.update_required) return error.MissingSizeUpdate;", ""),
    ("bomb-limit", "the header list may pass its limit", K, "if (list.too_large or size > list.max_size - list.size) {", "if (list.too_large or size > list.bytes.len - list.used) {"),
    ("bomb-table", "a literal past the list limit does not enter the table", K, "d.table.insert(pair.octets[0..pair.name_len], pair.octets[pair.name_len..]);\n        } else {", "_ = pair;\n        } else {"),
    ("never-indexed", "authorization may be indexed", K, 'if (eql(u8, f.name, "authorization") or eql(u8, f.name, "proxy-authorization")) return .never;', ""),
    ("encoder-min", "only the last of two size changes is announced", K, "if (min < now) pos += writeInt(out[pos..], 0x20, 5, min);", "std.mem.doNotOptimizeAway(min);"),
    ("frame-padding", "padding may fill the whole payload", FR, "if (pad >= payload.len) return error.Protocol;", "if (pad > payload.len) return error.Protocol;\n    if (pad == payload.len) return payload[0..0];"),
    ("frame-settings-ack", "SETTINGS acknowledgement with a payload is accepted", FR, "if (h.has(flag.ack) and payload.len != 0) return error.FrameSize;", ""),
    ("name-upper", "upper-case field names are accepted", F, "if (!isTokenChar(c) or std.ascii.isUpper(c)) return false;", "if (!isTokenChar(c)) return false;"),
    ("name-token", "any octet but upper case is accepted in a name", F, "if (!isTokenChar(c) or std.ascii.isUpper(c)) return false;", "if (std.ascii.isUpper(c)) return false;"),
    ("value-crlf", "CR and LF are accepted in a value", F, "if ((c < 0x20 and c != '\\t') or c == 0x7f) return false;", "if ((c < 0x20 and c != '\\t' and c != '\\r' and c != '\\n') or c == 0x7f) return false;"),
    ("value-blank", "blanks around a value are accepted", F, "return !isBlank(s[0]) and !isBlank(s[s.len - 1]);", "return true;"),
    ("te-chunked", "transfer-encoding is accepted", F, '"keep-alive", "transfer-encoding", "upgrade" }', '"keep-alive", "upgrade" }'),
    ("te-value", "te may be anything", F, 'if (eql(u8, f.name, "te") and !std.ascii.eqlIgnoreCase(f.value, "trailers")) return error.Malformed;', ""),
    ("cl-twice", "two content-lengths are accepted", F, "if (r.content_length != null) return error.Malformed;", ""),
    ("host-differs", "host may differ from :authority", F, "if (!std.ascii.eqlIgnoreCase(h, a)) return error.Malformed;", "std.mem.doNotOptimizeAway(h);"),
    ("pseudo-late", "pseudo-header fields after regular ones are accepted", F, "if (seen_regular) return error.Malformed; // §8.3", ""),
    ("path-space", "blanks and controls are accepted in :path", F, "if (c <= 0x20 or c == 0x7f or c == '#') return false;", "if (c == '#') return false;"),
    ("status-101", "101 is accepted", F, "if (n < 100 or n == 101) return error.Malformed;", "if (n < 100) return error.Malformed;"),
    ("first-settings", "the first frame may be anything", C, "if (h.type != .settings or h.has(flag.ack)) return", "if (false) return"),
    ("frame-max", "frames may be longer than we said", C, 'if (h.length > c.config.max_frame_size) return try c.fail(.frame_size_error, "frame over SETTINGS_MAX_FRAME_SIZE");', "if (h.length > c.config.max_frame_size) return null;"),
    ("interrupted", "another frame may come inside a header block", C, "if (h.type != .continuation or h.stream != p.stream) return", "if (h.type == .continuation and h.stream != p.stream) return"),
    ("cont-count", "CONTINUATION frames are not counted", C, "p.continuations += 1;", ""),
    ("cont-size", "one-frame header blocks are not measured", C, 'if (block.len > c.config.max_header_block) return try c.fail(.enhance_your_calm, "header block too large");', ""),
    ("rapid-reset", "resets by the peer are not counted", C, "if (try c.resetTaken()) |e| return e;\n                return .{ .reset =", "return .{ .reset ="),
    ("made-reset", "resets the peer provokes are not counted", C, "if (try c.resetTaken()) |e| return e;\n        return if (known)", "return if (known)"),
    ("overhead", "frames that carry nothing are not counted", C, "if (c.overhead.take(c.clock.nowMs())) return null;", "if (true) return null;"),
    ("empty-data", "empty DATA frames are free", C, "if (data.len == 0 and !end) if (try c.overheadFrame()) |e| return e;", ""),
    ("replies", "unread replies are not counted", C, "return c.replies <= c.config.max_queued_replies;", "return true;"),
    ("refill", "the rate limits never refill", C, "b.level = @min(b.level +| passed *| b.rate.per_second,", "b.level = @min(b.level +| passed *| 0,"),
    ("max-streams", "the stream limit is not enforced until the table is full", C, "if (c.count >= c.config.max_concurrent_streams) return try c.streamError(id, .refused_stream, false);", "if (c.count >= c.config.max_concurrent_streams) return try c.fail(.internal_error, \"full\");"),
    ("old-stream", "a stream number may go back", C, 'return try c.fail(.protocol_error, "stream number not increasing")) {', "return null) {"),
    ("even-stream", "a client may open even streams", C, 'if (!c.isPeers(id)) return try c.fail(.protocol_error, "client opened an even stream");', ""),
    ("half-closed", "DATA after END_STREAM is accepted", C, "const problem: ?ErrorCode = if (!s.recv_open)", "const problem: ?ErrorCode = if (false)"),
    ("late-frames", "frames on a stream we reset are errors", C, ".reset_by_us => null,\n                .reset_by_peer", ".reset_by_us => try c.fail(.stream_closed, \"late\"),\n                .reset_by_peer"),
    ("conn-window", "the connection window is not enforced", C, 'if (h.length > c.recv_window) return try c.fail(.flow_control_error, "DATA past the connection window");', ""),
    ("stream-window", "stream windows are not enforced", C, "else if (h.length > s.recv_window)", "else if (h.length > frame.max_window)"),
    ("padding-credit", "padding is not given back", C, "const padding: u32 = @intCast(h.length - data.len);", "const padding: u32 = 0;"),
    ("send-stream-window", "we send past a stream's window", C, "@max(0, @min(s.send_window, c.send_window))", "@max(0, @min(s.send_window + frame.max_window, c.send_window))"),
    ("send-conn-window", "we send past the connection's window", C, "@max(0, @min(s.send_window, c.send_window))", "@max(0, s.send_window)"),
    ("window-overflow", "a stream window may pass 2^31-1", C, "if (s.send_window > frame.max_window) return try c.streamError(id, .flow_control_error, true);", ""),
    ("initial-window", "a new initial window does not change open streams", C, "s.send_window += change;", "s.send_window += change * 0;"),
    ("ack-window", "our stream window does not follow the acknowledgement", C, "s.recv_window += change;", "s.recv_window += change * 0;"),
    ("content-length", "content may be shorter than content-length", C, "if (total > n or (end and total != n)) .protocol_error", "if (total > n) .protocol_error"),
    ("content-length-trailers", "trailers may come before the content is whole", C, "if (n != s.received) return", "if (n < s.received) return"),
    ("trailers-end", "a second header block need not end the stream", C, "if (!end) return try c.streamError(id, .protocol_error, true);", "if (!end and id == 0) return null;"),
    ("head-content", "a HEAD response may have content", C, "s.no_content = s.head_method or head.status == 204", "s.no_content = head.status == 204"),
    ("push", "PUSH_PROMISE is ignored", C, '.push_promise => return try c.fail(.protocol_error, "PUSH_PROMISE, and push is off"),', ".push_promise => return null,"),
    ("ignored-hpack", "header blocks after GOAWAY are not decoded", C, 'c.decoder.decode(block, &c.list) catch return try c.fail(.compression_error, "header block does not decode");', 'if (!c.isIgnored(id)) c.decoder.decode(block, &c.list) catch return try c.fail(.compression_error, "header block does not decode");'),
    ("send-invalid", "a response head is sent without validation", C, "        const head = fields_mod.response(list) catch return error.InvalidFields;", "        const head = fields_mod.response(list[0..1]) catch return error.InvalidFields;"),
    ("body-limit", "request content is not limited", S, 'if (x.body.items.len + d.bytes.len > s.options.max_request_body) return s.refuse(d.stream, "413");', ""),
    ("buffer-limit", "content held for all streams is not limited", S, 'if (s.buffered + d.bytes.len > s.options.max_buffered) return s.refuse(d.stream, "503");', ""),
    ("source-length", "a source may end before its content-length", S, "(n == 0 and owed.* != 0)", "false"),
    ("source-close", "a source is not closed when its stream is reset", S, "if (x.response) |r| if (r.source) |s| if (s.closeFn) |close| close(s.context);", ""),
    ("client-limit", "response content is not limited", L, "if (x.body.items.len + d.bytes.len > c.options.max_response_body) {", "if (false) {"),
    ("client-goaway", "requests above GOAWAY's last stream are not marked for retry", L, "if (x.outcome == null and x.id > g.last_stream) x.outcome = error.NotProcessed;", "if (x.id == 0 and g.last_stream == 0) x.outcome = error.NotProcessed;"),
    ("tls-truncated", "a TLS stream cut without close_notify passes for an end", X, "if (got == 0) return error.Truncated;", "if (got == 0) return 0;"),
    ("tls-alert", "the alert of a failed TLS connection is not sent", X, "    flush(tls, transport) catch {};\n    return e;", "    if (@TypeOf(tls) == void) flush(tls, transport) catch {};\n    return e;"),
    ("tls-alert-write", "the same, when writing finds the failure", X, "const n = tls.write(bytes) catch |e| return giveUp(tls, transport, e);", "const n = try tls.write(bytes);"),
    ("tls-close", "close_notify is not sent by the server", X, "            tls.close();\n", ""),
    ("tls-partial", "octets TLS did not take are lost", X, "    try flush(tls, transport);\n    return n;", "    try flush(tls, transport);\n    return bytes.len;"),
    ("tls-client-close", "close_notify is not sent by the client", X, "            s.tls.close();\n", ""),
    ("tls-client-end", "the client takes a cut or a bad record for a proper end", X, "                return error.ReadFailed;\n            };\n            if (n == 0)", "                return error.EndOfStream;\n            };\n            if (n == 0)"),
    ("tls-client-resend", "a client goes on writing after half a record was sent", X, "            if (s.failure != null) return error.WriteFailed;\n", ""),
    ("tls-client-reread", "a client goes on reading after a failure", X, "            if (s.failure != null) return error.ReadFailed;\n", ""),
    ("tls-client-order", "what the writer has buffered is dropped", X, "            try s.sendAll(w.buffered());\n", ""),
]


def step(zig, d, name):
    r = subprocess.run([zig, "build", name, "-j1", "--cache-dir", os.path.join(d, "cache")], cwd=os.path.join(d, "pkg"),
                       capture_output=True, text=True, timeout=300)
    return r.returncode, r.stdout + r.stderr


def one(m, zig, dirs):
    ident, what, path, find, replace = m
    d = dirs.get()
    try:
        target = os.path.join(d, "pkg", path)
        src = open(target, encoding="utf-8").read()
        if src.count(find) != 1:
            return m, "invalid: snippet occurs %d times" % src.count(find), []
        try:
            open(target, "w", encoding="utf-8").write(src.replace(find, replace))
            for name in ("test-unit", "test-property"):
                try:
                    code, out = step(zig, d, name)
                except subprocess.TimeoutExpired:
                    return m, "red", [name + ": did not finish"]
                red = sorted(set(re.findall(r"error: '(?:\w+\.)?(?:test\.)?(.+?)' (?:failed|logged|leaked|terminated|timed)", out)))
                if red:
                    return m, "red", red
                if code != 0:
                    crash = re.search(r"panic: (.+)|terminated (?:with|by) signal (\w+)", out)
                    if crash:
                        return m, "red", [name + ": crash, " + crash.group(0)[:60]]
                    return m, "invalid: " + (re.search(r"error: .*", out) or [out[-300:]])[0], []
            return m, "SURVIVED", []
        finally:
            open(target, "w", encoding="utf-8").write(src)
    finally:
        dirs.put(d)


def main():
    zig, work, only = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2]), sys.argv[3:]
    chosen = [m for m in M if not only or m[0] in only]
    dirs = queue.Queue()
    for i in range(WORKERS):
        d = os.path.join(work, "w%d" % i)
        shutil.copytree(HERE, os.path.join(d, "pkg"), dirs_exist_ok=True,
                        ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
        dirs.put(d)
    code, out = step(zig, os.path.join(work, "w0"), "test-unit")
    if code != 0:
        sys.exit("the suite is not green before any mutation:\n" + out[-2000:])
    bad = 0
    print("| mutation | file | result | tests red |\n|---|---|---|---|")
    with concurrent.futures.ThreadPoolExecutor(WORKERS) as pool:
        for m, result, red in pool.map(lambda m: one(m, zig, dirs), chosen):
            bad += result != "red"
            shown = "; ".join(red[:3]) + ("; and %d more" % (len(red) - 3) if len(red) > 3 else "")
            print("| `%s`: %s | `%s` | %s | %s |" % (m[0], m[1], m[2], result, (("%d: " % len(red)) if red else "") + shown), flush=True)
    print("\n%d mutations, %d red, %d not" % (len(chosen), len(chosen) - bad, bad))
    sys.exit(bad != 0)


main()
