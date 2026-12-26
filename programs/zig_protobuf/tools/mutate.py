#!/usr/bin/env python3
"""Breaks one check at a time in copies of this program and runs its tests: each must fail.

    mutate.py [ZIG] [WORKERS] [WORD...]     only checks with a WORD in their name, or -WORD without it; from programs/zig_protobuf; prints the table of MUTATIONS.md
"""
import concurrent.futures, os, queue, resource, shutil, signal, subprocess, sys, tempfile

zig = sys.argv[1] if len(sys.argv) > 1 else "zig"
workers = int(sys.argv[2]) if len(sys.argv) > 2 else 4
words = sys.argv[3:]
R, C, G, U = "test-runtime", "test-compiler", "test-grpc", "test-grpc-unit"
MUTANTS = [
    (R, "src/wire.zig", "if (n > c.buf.len - c.pos) return error.Truncated;", "if (n > c.buf.len) return error.Truncated;", "a length is held against what is left"),
    (R, "src/wire.zig", "return if (rest.len < 10) error.Truncated else error.InvalidVarint;", "return value;", "a varint ends within ten octets"),
    (R, "src/wire.zig", "if (number == 0) return error.InvalidTag;", "", "field number 0 is refused"),
    (R, "src/wire.zig", "raw > std.math.maxInt(u32) or c.pos - start > 5", "false and c.pos - start > 5", "a tag fits 32 bits"),
    (R, "src/wire.zig", "if (depth >= limit) return error.TooDeep;", "if (depth >= limit) return error.Truncated;", "unknown groups count towards the depth"),
    (R, "src/wire.zig", "depth == 0 or open[depth - 1] != at.number", "depth == 0", "a group ends with its own number"),
    (R, "src/binary.zig", "if (d.depth >= d.options.max_depth) return error.TooDeep;\n", "\n", "messages nest max_depth deep at most"),
    (R, "src/binary.zig", "if (kind == .string and utf8 and !std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;", "if (kind == .string and utf8 and s.len > 99) return error.InvalidUtf8;", "strings read are UTF-8"),
    (R, "src/binary.zig", "if (depth >= max_encode_depth) return error.TooDeep;", "", "the encoder's depth"),
    (R, "src/builder.zig", "if (size > b.left) return error.MemoryLimit;", "if (size > b.left) b.left = size;", "the memory budget"),
    (R, "src/builder.zig", "if (len <= room(E, old.len)) {", "if (len <= room(E, old.len) + 1) {", "a slice grows only into its own room"),
    (R, "src/builder.zig", "options.check_required) return error.MissingRequired;", "options.check_required) {}", "required fields"),
    (R, "src/builder.zig", "if (options.reject_duplicates and n != entries.len) return error.DuplicateKey;", "", "a key twice in a JSON object"),
    (R, "src/builder.zig", "entries[0..n], .sorted = true", "entries, .sorted = true", "the last entry of a key counts"),
    (R, "src/json.zig", "if (p.depth >= p.options.max_depth) return error.TooDeep;", "", "JSON nests max_depth deep at most"),
    (R, "src/json.zig", "if (seen[i]) return error.DuplicateField;", "", "a JSON member twice"),
    (R, "src/json.zig", "if (f.oneof) |o| if (@field(msg, o) != null) return error.DuplicateField;", "", "two members of a oneof in JSON"),
    (R, "src/json.zig", "if (!std.unicode.utf8ValidateSlice(raw.text)) return error.Syntax;", "", "JSON strings are UTF-8"),
    (R, "src/json.zig", "0...0x1f => return error.Syntax,", "", "control characters in JSON strings"),
    (R, "src/json.zig", "else return error.UnknownField;\n", "else try p.skip();\n", "unknown JSON members are refused"),
    (R, "src/json.zig", "_ = try unescape(raw.text, null);", "_ = try unescape(raw.text, try p.mem.arena.alloc(u8, raw.text.len));", "skipping JSON takes no memory"),
    (R, "src/time.zig", "seconds < -max_duration or seconds > max_duration", "false", "the range of Duration"),
    (R, "src/time.zig", "if (seconds < first_second or seconds > last_second) return null;", "", "the range of Timestamp, read"),
    (R, "src/time.zig", "if (seconds < first_second or seconds > last_second or nanos", "if (nanos", "the range of Timestamp, written"),
    (C, "src/compiler/parser.zig", "if (p.depth >= max_nesting)", "if (false)", "nesting of messages"),
    (C, "src/compiler/parser.zig", "if (depth > max_aggregate)", "if (false)", "nesting of option values"),
    (C, "src/compiler/link.zig", "if (std.mem.eql(u8, p, path)) return l.fail(\"import cycle", "if (p.len == 0) return l.fail(\"import cycle", "import cycles"),
    (C, "src/compiler/link.zig", "if (full.len > std.math.maxInt(u16))", "if (false)", "the length of names"),
    (C, "src/compiler/link.zig", "if (!goodPath(path))", "if (false)", "import paths stay below the roots"),
    (C, "src/compiler/check.zig", "n >= 19000 and", "n > 19000 and", "19000 to 19999 are reserved"),
    (C, "src/compiler/check.zig", "if (reserved.contains(x.name.?))", "if (false and reserved.contains(x.name.?))", "reserved names"),
    (C, "src/compiler/generate.zig", "g.import_names[file_index] = i;", "g.import_names[file_index] = file_index;", "imports are numbered per file"),
    (C, "src/compiler/strip.zig", "try one(l, &o.options, \"OneofOptions\")", "if (false) try one(l, &o.options, \"OneofOptions\")", "options in protoc's order"),
    (C, "src/compiler/float.zig", "return if (back == v) s else general(arena, v, 17);", "return if (back != 7) s else general(arena, v, 17);", "17 digits where 15 are not enough"),
    (G, "src/grpc/channel.zig", "if (std.mem.readInt(u32, rest[1..5], .big) > ch.options.max_message)", "if (false)", "gRPC: the length of a message"),
    (G, "src/grpc/channel.zig", "if (rest[0] != 0) return c.spoil", "if (rest[0] == 9) return c.spoil", "gRPC: compressed messages are refused"),
    (G, "src/grpc/channel.zig", "if (c.in_ended and rest.len > 0) return", "if (false) return", "gRPC: a message cut off is an error"),
    (G, "src/grpc/channel.zig", "if (ch.received + d.bytes.len > ch.options.max_received)", "if (false)", "gRPC: what all calls hold together"),
    (G, "src/grpc/channel.zig", "if (messageLen(rest)) |n| if (rest.len >= n) return;", "", "gRPC: messages that wait hold up the sender"),
    (G, "src/grpc/channel.zig", "if (c.in.capacity > spare_len and rest.len < c.in.capacity / 2) {", "if (false) {", "gRPC: memory is given back"),
    (G, "src/grpc/channel.zig", "std.mem.copyForwards(u8, c.in.items[0..rest.len], rest);", "", "gRPC: the part of a message at hand stays"),
    (G, "src/grpc/stream.zig", "return if (n > 0 or s.tls.peerClosed()) n else error.Timeout;", "return if (n > 0 or s.tls.peerClosed()) n else read(context, buf, wait_ms);", "gRPC: a slow record does not hold up deadlines"),
    (G, "src/grpc/server.zig", "            c.tidy();\n", "", "gRPC: a handled request is given back while its answer waits"),
    (G, "src/grpc/client.zig", "defer c.raw.tidy();", "", "gRPC: a response taken is given back"),
    (G, "src/grpc/client.zig", "            c.raw.tidy();\n", "", "gRPC: requests cancelled are given back"),
    (G, "src/grpc/server.zig", "if (busy == null and s.isDone()) return;", "if (busy == null and s.isDone()) return;\n            if (busy == 0) continue;", "gRPC: the server hears its client between parts"),
    (G, "src/grpc/server.zig", "if (stopping) try s.shutdown();", "if (stopping and s.channel.http.pendingOutput().len == 0) try s.shutdown();", "gRPC: stop is seen while sending"),
    (G, "src/grpc/stream.zig", "if (t - since >= limit_ms) return", "if (t - since >= limit_ms and limit_ms == 0) return", "gRPC: a peer that takes nothing is given up"),
    (G, "src/grpc/stream.zig", "std.posix.MSG.DONTWAIT | ", "", "gRPC: writing never waits"),
    (G, "src/grpc/stream.zig", "return s.tls.pendingOutput().len > 0 or", "return s.tls.pendingOutput().len > 9999 or", "gRPC: records not sent are known"),
    (G, "src/grpc/channel.zig", "c.queued() < c.channel.options.max_queued", "true", "gRPC: no more is read while answers wait"),
    (G, "src/grpc/channel.zig", 'if (!std.mem.eql(u8, request.method, "POST"))', "if (false)", "gRPC: only POST"),
    (G, "src/grpc/channel.zig", 'c.deadline_ms = ch.now() +| ms;\n        }\n        if (metadata.field(fields, "grpc-encoding"))', '_ = ms;\n        }\n        if (metadata.field(fields, "grpc-encoding"))', "gRPC: the server keeps the deadline"),
    (G, "src/grpc/channel.zig", 'if (d.end_stream and ch.role() == .client) try ch.fail(c, .unknown, "the server sent no status");', "", "gRPC: no status is not OK"),
    (G, "src/grpc/channel.zig", "c.id > g.last_stream", "c.id > g.last_stream and c.id == 0", "gRPC: GOAWAY ends calls the server has not seen"),
    (G, "src/grpc/server.zig", 'if (h.request != null) return call.fail(.internal, "more than one request message");', "_ = call;", "gRPC: one request for a unary method"),
    (G, "src/grpc/server.zig", "if (state.vtable.waits and !c.in_ended) return;", "", "gRPC: a unary request waits undecoded"),
    (G, "src/grpc/server.zig", "if (unsent > s.options.max_unsent) {", "if (false) {", "gRPC: answers that nobody reads"),
    (G, "src/grpc/channel.zig", "        if (ch.lost) return;\n", "", "gRPC: a connection given up hears nothing"),
    (G, "src/grpc/server.zig", "try ch.lose();\n        } else if", "\n        } else if", "gRPC: a silent connection is given up"),
    (G, "src/grpc/client.zig", 'if (try c.receive(arena) != null) return c.wrong("the server sent more than one response");', "_ = try c.receive(arena);", "gRPC: one response for a unary method"),
    (U, "src/grpc/metadata.zig", "for (value) |c| if (c < 0x20 or c > 0x7e) return error.InvalidMetadata;", "", "gRPC: metadata cannot break out of its field"),
    (U, "src/grpc/metadata.zig", 'std.mem.startsWith(u8, name, "grpc-")', "false", "gRPC: names that are reserved"),
    (U, "src/grpc/metadata.zig", "if (out.items.len == max_entries) return error.InvalidMetadata else try", "try", "gRPC: the count of metadata"),
]

if words:
    MUTANTS = [m for m in MUTANTS if any((w[1:] not in m[4]) if w[0] == "-" else w in m[4] for w in words)]
# The generator is not what is tested: one for all, or each mutant would build it again.
subprocess.run([zig, "build", "-Doptimize=ReleaseSafe"], check=True)
tool = "-Dzprotoc=" + os.path.abspath("zig-out/bin/zprotoc")
if subprocess.run([zig, "build", "test", tool]).returncode != 0:
    sys.exit("the tests fail before anything is changed")
spares = queue.Queue()


def limited():
    """A check on memory that is broken must not take the machine with it."""
    resource.setrlimit(resource.RLIMIT_AS, (6 << 30, 6 << 30))


running = set()


def stop(*_):
    for p in list(running):
        os.killpg(p.pid, signal.SIGKILL)
    os._exit(1)


signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)


def run(mutant):
    suite, path, old, new, what = mutant
    at = spares.get()
    try:
        file = os.path.join(at, path)
        with open(file) as f:
            original = f.read()
        if original.count(old) < 1:
            return "NOT FOUND", ""
        with open(file, "w") as f:
            f.write(original.replace(old, new, 1))
        try:
            p = subprocess.Popen([zig, "build", suite, tool], cwd=at, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, errors="replace", start_new_session=True, preexec_fn=limited)
            running.add(p)
            log = p.communicate(timeout=150)[1]
            failed = p.returncode != 0
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL)  # the test program too, which may never end
            p.communicate()
            log, failed = "", True
        running.discard(p)
        with open(file, "w") as f:
            f.write(original)
        if "compilation errors" in log:
            return "DOES NOT COMPILE", next(l for l in log.splitlines() if "error:" in l)
        names = [l.split(".test.", 1)[1].split("' ")[0] for l in log.splitlines() if l.startswith("error: '") and ".test." in l]
        if failed and log and "tests passed" not in log:
            return "DID NOT RUN", log.strip().splitlines()[0]
        return ("caught", "; ".join(names) or "the run ends (crash or no end)") if failed else ("SURVIVED", "")
    finally:
        spares.put(at)


with tempfile.TemporaryDirectory() as t:
    for i in range(workers):
        at = shutil.copytree(".", os.path.join(t, str(i), "zig_protobuf"), ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
        os.symlink(os.path.abspath("../zig_http2"), os.path.join(t, str(i), "zig_http2"))
        spares.put(at)
    # What fails for another reason than the change would count as caught.
    for suite in sorted({m[0] for m in MUTANTS}):
        if subprocess.run([zig, "build", suite, tool], cwd=at, preexec_fn=limited).returncode != 0:
            sys.exit("the tests fail in an unchanged copy: " + suite)
    with concurrent.futures.ThreadPoolExecutor(workers) as pool:
        results = list(pool.map(run, MUTANTS))
print("| Check | File | Result | Failing tests |\n|---|---|---|---|")
for m, (what, by) in zip(MUTANTS, results):
    print(f"| {m[4]} | `{m[1]}` | {what} | {by} |")
sys.exit(any(r[0] != "caught" for r in results))
