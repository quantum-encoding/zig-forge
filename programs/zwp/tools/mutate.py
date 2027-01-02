#!/usr/bin/env python3
"""Break one rule at a time, run the suite, record what turned red, put it back.

    python3 -I tools/mutate.py <zig> [cache-dir] [mutation-id ...]

Run from programs/zwp with a clean tree. Each mutation replaces one exact snippet in one
source file (it must occur exactly once), runs `zig build test`, collects the names of the
tests that failed, and restores the file whatever happens. A mutation that does not compile
is reported as invalid, not as caught. Prints a Markdown table for MUTATIONS.md. Exit 1 if
any mutation left the suite green or did not compile.
"""
import os
import re
import signal
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

MUTATIONS = [
    {"id": "panel-in-v2", "what": "an older connection may send the panel's requests", "file": "src/protocol.zig",
     "find": "        .panel_dock, .panel_activate => 3,", "replace": "        .panel_dock, .panel_activate => 1,"},
    {"id": "panel-events-in-v2", "what": "an older client takes the panel's events", "file": "src/protocol.zig",
     "find": "        .panel_window, .panel_window_gone => 3,", "replace": "        .panel_window, .panel_window_gone => 1,"},
    {"id": "launch-in-v3", "what": "a version 3 connection may send version 4's request", "file": "src/protocol.zig",
     "find": "        .panel_launch => 4,\n", "replace": "        .panel_launch => 3,\n"},
    {"id": "launch-in-v4", "what": "a version 4 connection may send version 5's request", "file": "src/protocol.zig",
     "find": "        .launch => 5,\n", "replace": "        .launch => 4,\n"},
    {"id": "menu-in-v3", "what": "a version 3 client takes version 4's event", "file": "src/protocol.zig",
     "find": "        .panel_menu => 4,\n", "replace": "        .panel_menu => 3,\n"},
    {"id": "describe-in-v5", "what": "a version 5 client takes version 6's event", "file": "src/protocol.zig",
     "find": "        .describe => 6,\n", "replace": "        .describe => 5,\n"},
    {"id": "panel-low", "what": "a panel may be lower than its reserve", "file": "src/validate.zig",
     "find": "    if (d.height != 0 and d.height < d.reserve) return error.RectOverflow;\n", "replace": ""},
    # ---- framing ----
    {"id": "frame-too-short", "what": "a datagram shorter than the header is read anyway",
     "file": "src/codec.zig",
     "find": "    if (datagram.len < wire.header_size) return error.TooShort;\n",
     "replace": "    if (datagram.len == 0) return error.TooShort;\n"},
    {"id": "frame-length", "what": "the header length is not compared with the datagram",
     "file": "src/codec.zig",
     "find": "    if (h.length != datagram.len) return error.LengthMismatch;\n",
     "replace": ""},
    {"id": "frame-unaligned", "what": "a length that is not a multiple of 8 is accepted",
     "file": "src/codec.zig",
     "find": "    if (h.length % 8 != 0) return error.LengthUnaligned;\n",
     "replace": ""},
    {"id": "frame-max", "what": "no maximum message size",
     "file": "src/codec.zig",
     "find": "    if (h.length > wire.max_message_size) return error.TooLong;\n",
     "replace": ""},
    {"id": "fd-count", "what": "fd_count is not compared with the descriptors received",
     "file": "src/codec.zig",
     "find": "    if (h.fd_count != fds_received) return error.FdCountMismatch;\n",
     "replace": "    _ = fds_received;\n"},
    {"id": "fd-arity", "what": "a request may carry descriptors its opcode does not take",
     "file": "src/codec.zig",
     "find": "    if (h.fd_count != p.requestFds(op)) return error.FdArity;\n",
     "replace": ""},
    {"id": "opcode-unknown", "what": "an unknown opcode decodes as commit",
     "file": "src/protocol.zig",
     "find": "@intFromEnum(RequestOp.panel_end_window) => @enumFromInt(v),\n        else => null,",
     "replace": "@intFromEnum(RequestOp.panel_end_window) => @enumFromInt(v),\n        else => .commit,"},
    # ---- payload ----
    {"id": "payload-trailing", "what": "bytes after the last field are ignored",
     "file": "src/wire.zig",
     "find": "        if (r.pos != r.bytes.len) return error.PayloadSize;\n",
     "replace": ""},
    {"id": "payload-padding", "what": "non-zero padding is accepted",
     "file": "src/wire.zig",
     "find": "        for (r.bytes[r.pos..to]) |b| if (b != 0) return error.BadPadding;\n",
     "replace": ""},
    {"id": "codec-string-pad", "what": "the encoder pads strings to 4 bytes, not 8",
     "file": "src/wire.zig",
     "find": "        w.pos += s.len;\n        try w.padTo(8);",
     "replace": "        w.pos += s.len;\n        try w.padTo(4);"},
    {"id": "codec-field-order", "what": "buffer_create's width and height are swapped by the encoder",
     "file": "src/codec.zig",
     "find": "            try w.int(u32, m.width);\n            try w.int(u32, m.height);\n            try w.int(u32, m.stride);",
     "replace": "            try w.int(u32, m.height);\n            try w.int(u32, m.width);\n            try w.int(u32, m.stride);"},
    {"id": "enum-range", "what": "a key/button state or axis out of range is accepted",
     "file": "src/codec.zig",
     "find": "    if (raw > max) return error.BadEnum;\n",
     "replace": "    if (raw > max) return @enumFromInt(0);\n"},
    {"id": "flags-reserved", "what": "reserved flag bits are accepted",
     "file": "src/codec.zig",
     "find": "    if (flags._reserved != 0) return error.BadEnum;\n",
     "replace": ""},
    # ---- strings ----
    {"id": "utf8", "what": "invalid UTF-8 is accepted",
     "file": "src/validate.zig",
     "find": "    if (!std.unicode.utf8ValidateSlice(s)) return error.BadUtf8;\n",
     "replace": "    _ = s;\n"},
    {"id": "title-length", "what": "titles over 256 bytes are encodable",
     "file": "src/validate.zig",
     "find": "    if (s.len > p.max_title_bytes) return error.StringTooLong;\n    try checkUtf8(s);",
     "replace": "    try checkUtf8(s);"},
    {"id": "title-strip", "what": "control characters are kept in titles",
     "file": "src/validate.zig",
     "find": "        if (!isControl(cp) and n + len <= out.len) {",
     "replace": "        _ = cp;\n        if (n + len <= out.len) {"},
    {"id": "title-c1", "what": "C1 controls (U+0080..U+009F) are not controls",
     "file": "src/validate.zig",
     "find": "    return cp < 0x20 or (cp >= 0x7F and cp < 0xA0);",
     "replace": "    return cp < 0x20 or cp == 0x7F;"},
    {"id": "mime-slash", "what": "a MIME type without '/' is accepted",
     "file": "src/validate.zig",
     "find": "    if (std.mem.indexOfScalar(u8, s, '/') == null) return error.BadString;\n",
     "replace": ""},
    # ---- rectangles and buffers ----
    {"id": "rect-negative", "what": "negative damage sizes are accepted",
     "file": "src/validate.zig",
     "find": "    if (r.width < 0 or r.height < 0) return error.RectOverflow;\n",
     "replace": ""},
    {"id": "rect-overflow", "what": "x + width may pass i32",
     "file": "src/validate.zig",
     "find": "    _ = std.math.add(i32, r.x, r.width) catch return error.RectOverflow;\n",
     "replace": ""},
    {"id": "damage-count", "what": "the damage rectangle cap is 1 higher",
     "file": "src/codec.zig",
     "find": "    if (rects.len > p.max_damage_rects) return error.TooManyItems;\n",
     "replace": "    if (rects.len > p.max_damage_rects + 1) return error.TooManyItems;\n"},
    {"id": "buffer-stride", "what": "a stride below width * 4 is accepted",
     "file": "src/validate.zig",
     "find": "    if (@as(u64, b.stride) < @as(u64, b.width) * 4) return error.StrideTooSmall;\n",
     "replace": ""},
    {"id": "buffer-zero", "what": "a zero width or height is accepted",
     "file": "src/validate.zig",
     "find": "    if (b.width == 0 or b.height == 0) return error.ZeroSize;\n",
     "replace": ""},
    {"id": "buffer-u32-size", "what": "stride * height computed in wrapping u32",
     "file": "src/validate.zig",
     "find": "    const bytes = std.math.mul(u64, b.stride, b.height) catch return error.BufferOutOfBounds;\n",
     "replace": "    const bytes: u64 = b.stride *% b.height;\n"},
    {"id": "buffer-offset-wrap", "what": "offset + size wraps in u64",
     "file": "src/validate.zig",
     "find": "    const end = std.math.add(u64, b.offset, bytes) catch return error.BufferOutOfBounds;\n",
     "replace": "    const end = b.offset +% bytes;\n"},
    {"id": "buffer-bounds", "what": "the buffer may end one byte past the memfd",
     "file": "src/validate.zig",
     "find": "    if (end > memfd_size) return error.BufferOutOfBounds;\n",
     "replace": "    if (end > memfd_size +| 1) return error.BufferOutOfBounds;\n"},
    # ---- session ----
    {"id": "hello-first", "what": "requests are accepted before hello",
     "file": "src/session.zig",
     "find": "            if (op != .hello) return error.HelloRequired;\n",
     "replace": ""},
    {"id": "hello-version-min", "what": "a client below the minimum version is accepted",
     "file": "src/session.zig",
     "find": "            if (asked < p.version_min) return error.UnsupportedVersion;\n",
     "replace": ""},
    {"id": "hello-version-assumed", "what": "the client's version is taken, not negotiated",
     "file": "src/session.zig",
     "find": "            s.version = @min(asked, p.version_max);",
     "replace": "            s.version = asked;"},
    {"id": "owner", "what": "a message for an object the client does not own is accepted",
     "file": "src/session.zig",
     "find": "    const kind = t.kindOf(object_id) orelse return error.NotOwned;\n    if (kind != want) return error.WrongObjectKind;",
     "replace": "    const kind = t.kindOf(object_id) orelse return;\n    if (kind != want) return error.WrongObjectKind;"},
    {"id": "owner-kind", "what": "a message for an object of the wrong kind is accepted",
     "file": "src/session.zig",
     "find": "    const kind = t.kindOf(object_id) orelse return error.NotOwned;\n    if (kind != want) return error.WrongObjectKind;",
     "replace": "    _ = want;\n    _ = t.kindOf(object_id) orelse return error.NotOwned;"},
    {"id": "version-request", "what": "a version 1 connection may send version 2's requests",
     "file": "src/session.zig",
     "find": "        if (s.version != 0 and p.requestSince(op) > s.version) return error.UnknownOpcode;\n",
     "replace": ""},
    {"id": "version-event", "what": "a version 1 client accepts version 2's events",
     "file": "src/session.zig",
     "find": "        if (s.version != 0 and p.eventSince(op) > s.version) return error.UnknownOpcode;\n",
     "replace": ""},
    {"id": "owner-buffer-arg", "what": "attach and set_cursor accept a window as the buffer",
     "file": "src/session.zig",
     "find": "    if (kind != .buffer) return error.WrongObjectKind;\n",
     "replace": "    _ = kind;\n"},
    {"id": "destroy-noop", "what": "destroying an object leaves it owned",
     "file": "src/session.zig",
     "find": "        .window_destroy, .buffer_destroy => t.remove(object_id),",
     "replace": "        .window_destroy, .buffer_destroy => {\n            _ = object_id;\n        },"},
    {"id": "client-stale", "what": "a late event for a destroyed object is an error",
     "file": "src/session.zig",
     "find": "            stale = true;\n",
     "replace": "            stale = true;\n            return error.NotOwned;\n"},
    {"id": "id-range", "what": "new ids in the server's range are accepted",
     "file": "src/objects.zig",
     "find": "        if (id == 0 or id >= first_server_id) return error.IdOutOfRange;\n",
     "replace": "        if (id == 0) return error.IdOutOfRange;\n"},
    {"id": "id-in-use", "what": "a new id already in use is accepted",
     "file": "src/objects.zig",
     "find": "        if (t.find(id) != null) return error.IdInUse;\n",
     "replace": ""},
    {"id": "limits", "what": "the per-client window and buffer limits are not enforced",
     "file": "src/objects.zig",
     "find": "        if (count.* >= limit or t.len >= t.entries.len) return error.LimitExceeded;\n",
     "replace": "        _ = limit;\n        if (t.len >= t.entries.len) return error.LimitExceeded;\n"},
    # ---- transport ----
    {"id": "send-arity", "what": "sendRequest sends whatever descriptors it is given",
     "file": "src/transport.zig",
     "find": "    if (fds.len != p.requestFds(req)) return error.FdArity;\n",
     "replace": ""},
    {"id": "fake-trunc-flag", "what": "the fake never reports MSG_TRUNC",
     "file": "src/transport.zig",
     "find": ".truncated = d.bytes.len > buf.len,",
     "replace": ".truncated = false,"},
    {"id": "fake-fault-sticky", "what": "a fault applies to every later datagram",
     "file": "src/transport.zig",
     "find": "        const f = peer.faults;\n        peer.faults = .{};\n",
     "replace": "        const f = peer.faults;\n"},
]


def limited(cmd, cwd, seconds):
    """Run `cmd`: its exit status, its output, and whether it took too long. Then all of it is
    stopped: `zig build` alone would leave the test it started running for ever."""
    p = subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                         encoding="utf-8", errors="replace", start_new_session=True)
    try:
        out = p.communicate(timeout=seconds)[0]
        return p.returncode, out, False
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        return -1, p.communicate()[0], True


def run_suite(zig, cache):
    rc, out, hung = limited([zig, "build", "test", "--cache-dir", cache], HERE, 600)
    if hung:
        return rc, ["(hangs)"], False, out
    tests = sorted(set(re.findall(r"error: '(.+?)' (?:failed|terminated)", out)))
    compile_error = "compilation errors" in out or "error: the following command failed" in out and not tests
    return rc, tests, compile_error, out


def main():
    zig = sys.argv[1]
    cache = sys.argv[2] if len(sys.argv) > 2 else os.path.join(os.environ.get("TMPDIR", "/tmp"), "zwp-mutate-cache")
    only = set(sys.argv[3:])
    rc, tests, _, out = run_suite(zig, cache)
    if rc != 0:
        sys.stderr.write(out[-3000:])
        sys.exit("the suite is not green before mutating")
    rows = []
    bad = 0
    for m in MUTATIONS:
        if only and m["id"] not in only:
            continue
        path = os.path.join(HERE, m["file"])
        original = open(path, encoding="utf-8").read()
        if original.count(m["find"]) != 1:
            sys.exit(f"{m['id']}: snippet occurs {original.count(m['find'])} times in {m['file']}")
        try:
            open(path, "w", encoding="utf-8").write(original.replace(m["find"], m["replace"]))
            rc, tests, compile_error, out = run_suite(zig, cache)
        finally:
            open(path, "w", encoding="utf-8").write(original)
        if compile_error:
            verdict = "does not compile"
        elif rc != 0 and tests:
            verdict = "red"
        elif rc != 0:
            verdict = "build failed"
        else:
            verdict = "survived"
        bad += verdict != "red"
        names = [t.split(".test.")[-1] for t in tests]
        print(f"{m['id']}: {verdict}; {len(names)} tests", flush=True)
        if verdict != "red":
            sys.stderr.write(out[-1500:])
        rows.append((m, verdict, names))
    rc, _, _, out = run_suite(zig, cache)
    if rc != 0:
        sys.exit("the suite is not green after restoring")
    print()
    print("| mutation | file | result | tests red |")
    print("|---|---|---|---|")
    for m, verdict, names in rows:
        shown = "; ".join(names) if len(names) <= 4 else "; ".join(names[:4]) + f"; and {len(names) - 4} more"
        result = "red" if verdict == "red" else f"**{verdict}**"
        print(f"| `{m['id']}`: {m['what']} | `{m['file']}` | {result} | {len(names)}: {shown} |")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
