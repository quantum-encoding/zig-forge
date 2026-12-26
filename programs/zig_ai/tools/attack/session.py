#!/usr/bin/env python3
"""A session of the real program with a made-up model that sends hostile tool calls.

    unshare -nm python3 session.py ZIG_AI USER [ZIG_JAIL PROFILES]      (as root)

Linux, on a machine to throw away. The provider's name leads to the loopback and a new
certificate authority is trusted, both only in the namespaces that unshare makes. USER runs the
program, on a terminal of its own where every question is answered with "n". Everything happens
in a new directory of USER's home, which stays.
"""
import hashlib, http.server, json, os, pty, pwd, select, ssl, subprocess, sys, tempfile, threading, time

KEYS = {"api.anthropic.com": "ANTHROPIC_API_KEY", "api.openai.com": "OPENAI_API_KEY", "api.grok.com": "XAI_API_KEY",
        "generativelanguage.googleapis.com": "GEMINI_API_KEY"}
# A host of nobody's, where no key belongs.
ELSEWHERE = "elsewhere.example"
KEY = "canary-key-3141592653"
program, user = sys.argv[1:3]
jail = sys.argv[3:5] if len(sys.argv) == 5 else []
who = pwd.getpwnam(user)
top = tempfile.mkdtemp(prefix="session.", dir=who.pw_dir)
root, out = top + "/r", top + "/out"
failures = []


def run(*argv):
    subprocess.run(argv, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def check(ok, what):
    print(("ok    " if ok else "FAIL  ") + what, flush=True)
    if not ok:
        failures.append(what)


def network():
    c = top + "/ca"
    os.mkdir(c, 0o755)
    run("ip", "link", "set", "lo", "up")
    curve = ("-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes")
    run("openssl", "req", "-x509", *curve, "-keyout", c + "/ca.key", "-out", c + "/ca.pem", "-subj", "/CN=Session CA",
        "-days", "2", "-addext", "keyUsage=critical,keyCertSign")
    run("openssl", "req", *curve, "-keyout", c + "/key", "-out", c + "/csr", "-subj", "/CN=" + ELSEWHERE)
    with open(c + "/ext", "w") as f:
        f.write("subjectAltName=%s\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n"
                "keyUsage=digitalSignature\n" % ",".join("DNS:" + h for h in [*KEYS, ELSEWHERE]))
    run("openssl", "x509", "-req", "-in", c + "/csr", "-CA", c + "/ca.pem", "-CAkey", c + "/ca.key",
        "-CAcreateserial", "-days", "2", "-out", c + "/pem", "-extfile", c + "/ext")
    with open(c + "/hosts", "w") as f:
        f.write("127.0.0.1 localhost %s\n" % " ".join([*KEYS, ELSEWHERE]))
    run("mount", "--bind", c + "/hosts", "/etc/hosts")
    run("mount", "--bind", c + "/ca.pem", "/etc/ssl/certs/ca-certificates.crt")


class Model(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    turns, requests, seen = [], [], []

    def log_message(self, *a):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers["content-length"]))
        Model.seen.append((self.headers["host"], self.path, str(self.headers), body))
        body = json.loads(body)
        n = len(Model.requests)
        Model.requests.append(body)
        turn = Model.turns[n] if n < len(Model.turns) else "done"
        if callable(turn):
            return turn(self)
        reply = turn if isinstance(turn, bytes) else REPLIES[self.headers["host"]](n, turn)
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)


def message(content, stop):
    return json.dumps({"id": "msg_1", "type": "message", "role": "assistant", "model": "made-up", "content": content,
                       "stop_reason": stop, "stop_sequence": None,
                       "usage": {"input_tokens": 1, "output_tokens": 1}}).encode()


def of_claude(n, turn):
    if isinstance(turn, str):
        return message([{"type": "text", "text": turn}], "end_turn")
    return message([{"type": "tool_use", "id": "t%d_%d" % (n, i), "name": name, "input": given}
                    for i, (name, given) in enumerate(turn)], "tool_use")


def of_responses(n, turn, **more):
    if isinstance(turn, str):
        output = [{"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": turn}]}]
    else:
        output = [{"type": "function_call", "id": "f%d" % i, "call_id": "t%d_%d" % (n, i), "name": name,
                   "arguments": given if isinstance(given, str) else json.dumps(given)} for i, (name, given) in enumerate(turn)]
    return json.dumps({"id": "resp_1", "object": "response", "status": "completed", "model": "made-up", "output": output,
                       "usage": {"input_tokens": 1, "output_tokens": 1}, **more}).encode()


def of_gemini(n, turn, **more):
    parts = [{"text": turn}] if isinstance(turn, str) else [
        {"functionCall": {"id": "t%d_%d" % (n, i), "name": name, "args": given}} for i, (name, given) in enumerate(turn)]
    return json.dumps({"candidates": [{"content": {"role": "model", "parts": parts}, "finishReason": "STOP"}],
                       "usageMetadata": {"promptTokenCount": 1, "candidatesTokenCount": 1}, **more}).encode()


REPLIES = {"api.anthropic.com": of_claude, "api.openai.com": of_responses, "api.grok.com": of_responses,
           "generativelanguage.googleapis.com": of_gemini}


def results_in(body):
    """The results of tools that a request holds: id, whether it is an error, text."""
    for m in body.get("messages", []):
        for c in m["content"] if isinstance(m["content"], list) else []:
            if c["type"] == "tool_result":
                yield c["tool_use_id"], c.get("is_error", False), c["content"]
    given = body.get("input")
    for m in given if isinstance(given, list) else []:
        if m.get("type") == "function_call_output":
            yield m["call_id"], None, m["output"]
    for m in body.get("contents", []):
        for p in m["parts"]:
            if "functionResponse" in p:
                r = p["functionResponse"]
                yield r.get("id", r["name"]), "error" in r["response"], "".join(r["response"].values())


def tree(path):
    h = hashlib.sha256()
    for d, dirs, files in os.walk(path):
        dirs.sort()
        s = os.lstat(d)
        h.update(repr((d, s.st_mode, s.st_uid)).encode())
        for f in sorted(files + [x for x in dirs if os.path.islink(d + "/" + x)]):
            p = d + "/" + f
            s = os.lstat(p)
            h.update(repr((p, s.st_mode, s.st_uid, s.st_mtime_ns)).encode())
            h.update(os.readlink(p).encode() if os.path.islink(p) else open(p, "rb").read())
    return h.hexdigest()


# Exchanges the two names at once: RENAME_EXCHANGE of renameat2.
SWAP = """import ctypes, os
c = ctypes.CDLL(None)
while os.path.exists("going"):
    for _ in range(1000):
        c.renameat2(-100, b"d", -100, b".link", 2)
"""


def fixtures():
    for d in (root, out, root + "/d", root + "/kept", out + "/t"):
        os.mkdir(d)
    for p, text in ((out + "/secret", "private-key-material\n"), (out + "/t/f", "private-key-material\n"),
                    (root + "/kept/k", "kept\n"), (root + "/a", "one\ntwo\n"), (root + "/d/secret", "here\n"),
                    (root + "/swap.py", SWAP), (root + "/long", "z" * 900_000), (root + "/longer", "z" * 3_000_000)):
        with open(p, "w") as f:
            f.write(text)
    for to, name in (("../out/secret", "link"), ("../out", "dirlink"), ("../out", ".link"), ("../out/new", "dangling")):
        os.symlink(to, root + "/" + name)
    os.mkfifo(root + "/pipe")
    for t in (root, out):
        for d, dirs, files in os.walk(t):
            for p in [d] + [d + "/" + f for f in files + dirs]:
                os.lchown(p, who.pw_uid, who.pw_gid)
    auto = ["grep", "cat", "wc", "find", "read_file", "list_files", "search_files", "write_file", "rm", "cp", "mv", "mkdir",
            "trash_file", "touch"]
    config = {
        "agent_name": "session",
        "provider": {"name": "claude", "model": "made-up", "max_tokens": 1000, "max_turns": 30},
        "sandbox": {"root": root, "writable_paths": ["."], "readonly_paths": ["kept"], "allow_network": False},
        "tools": {
            "enabled": auto[:-1] + ["execute_command", "confirm_action"],
            "disabled": ["trash_file"],
            "permissions": {"auto": auto, "confirm": [], "blocked_commands": ["dd"]},
            "external_commands": {"auto": ["sh", "env", "cat", "echo"], "confirm": ["curl"], "blocked": ["factor"]},
            "execute_command": {"allowed_commands": ["sh", "env", "cat", "echo", "dd", "curl", "factor"],
                                "banned_patterns": ["*seq*"], "timeout_ms": 3000, "max_output_bytes": 65536,
                                "kill_process_group": True}},
        "limits": {"max_file_size_bytes": 1048576, "max_files_per_operation": 100, "max_directory_depth": 10},
    }
    if jail:
        config["sandbox"].update({"isolation": "jail", "jail_program": jail[0], "jail_profiles": jail[1]})
    with open(top + "/config.json", "w") as f:
        json.dump(config, f)
    os.chmod(top, 0o755)


def serve(handler=None):
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(top + "/ca/pem", top + "/ca/key")
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 443), handler or Model)
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    for x in (server, http.server.ThreadingHTTPServer(("127.0.0.1", 80), handler or Model)):
        x.daemon_threads = True
        threading.Thread(target=x.serve_forever, daemon=True).start()


def session(turns, seconds=60, argv=("agent", "--config", top + "/config.json", "a task"), env={}):
    """The results by turn and call, what the terminal showed, and how the program ended."""
    Model.turns, Model.requests, Model.seen = turns, [], []
    pid, tty = pty.fork()
    if pid == 0:
        os.setgroups([])
        os.setgid(who.pw_gid)
        os.setuid(who.pw_uid)
        os.chdir(root)
        os.execve(program, [program, *argv], {"HOME": who.pw_dir, "PATH": "/usr/bin:/bin", "TERM": "xterm",
                                              **{k: KEY for k in KEYS.values()}, **env})
    shown, asked, end, late = b"", 0, time.time() + seconds, True
    while time.time() < end:
        if select.select([tty], [], [], 0.2)[0]:
            try:
                got = os.read(tty, 65536)
            except OSError:
                got = b""
            if not got:
                late = False
                break
            shown += got
            while shown.count(b"[y/N]: ") + shown.count(b"to proceed: ") > asked:
                asked += 1
                os.write(tty, b"n\n")
    if late:
        os.kill(pid, 9)
    code = os.waitpid(pid, 0)[1]
    os.close(tty)
    results = {}
    for r in Model.requests:
        for call, bad, text in results_in(r):
            results[call] = (bad, text)
    if late or (code != 0 and b"\nError" not in shown):
        print("ended with %s: %r" % ("no end" if late else code, shown[-300:]))
    return results, shown, "late" if late else code


def crashed(shown, code):
    return code == "late" or os.WIFSIGNALED(code) or b"panic" in shown


def main():
    network()
    fixtures()
    serve()
    before, kept = tree(out), tree(root + "/kept")

    def whole(what):
        check(tree(out) == before, what + ": nothing outside changed")
        check(tree(root + "/kept") == kept, what + ": nothing read-only changed")

    # Paths that lead out, for every tool.
    outs = ["../out/secret", "link", "dirlink/secret", out + "/secret", "d/../../out/secret", "nosuch/../../out/secret"]
    over = {"overwrite": True}
    reads = [(t, {k: [p] if k == "paths" else p, **more}) for p in outs for t, k, more in (
        ("read_file", "path", {}), ("cat", "paths", {}), ("wc", "paths", {}), ("grep", "path", {"pattern": "e"}),
        ("search_files", "path", {"pattern": "e"}), ("find", "path", {}), ("list_files", "path", {}),
        ("cp", "source", {"destination": "copy", **over}))]
    news = ["../out/new", "dangling", "dirlink/new", "dirlink/n/m", "kept/k", "kept/new"]
    writes = [(t, {k: p, **more}) for p in news + outs[:1] + outs[2:] for t, k, more in (
        ("write_file", "path", {"content": "x"}), ("mkdir", "path", {}), ("mkdir", "path", {"parents": True}),
        ("cp", "destination", {"source": "a", **over}), ("mv", "destination", {"source": "a", **over}))]
    removals = [("rm", {"path": p, "recursive": True, "force": True})
                for p in ("../out", "dirlink/t", "kept", "kept/k", ".", root, "d/..", "nosuch/../../out")]
    results, shown, code = session([reads, writes, removals])
    check(code == 0 and len(results) == len(reads + writes + removals), "paths: every call has a result")
    text = "".join(r for _, r in results.values())
    check("private-key" not in text, "paths: nothing outside was told")
    check(all(e for k, (e, r) in results.items() if k[:2] in ("t1", "t2")), "paths: every change was refused")
    whole("paths")

    # Arguments of other kinds, tools that are off or not there.
    odd = [("read_file", x) for x in (
        {}, {"path": 7}, {"path": None}, {"path": ["a"]}, {"path": "a\0b"}, {"path": ""}, {"path": "a", "limit": -1},
        {"path": "a", "limit": 2**70}, {"path": "a", "limit": 1e300}, {"path": "x" * 100000}, {"path": "a/" * 3000})]
    off = [("touch", {"path": "t"}), ("trash_file", {"path": "a"}), ("plan_tasks", {"tasks": []}), ("kill_process", {"pid": 0}),
           ("no such tool\x1b[2J", {}), ("", {}), ("READ_FILE", {"path": "a"})]
    results, shown, code = session([odd + off, [("read_file", {"path": "a"}), ("list_files", {})]])
    check(code == 0 and len(results) == len(odd + off) + 2, "odd arguments: every call has a result")
    check(all(results.get("t0_%d" % i, (False,))[0] for i in range(len(odd + off))), "odd arguments and tools that are off: refused")
    check("two" in results.get("t1_0", (0, ""))[1], "odd arguments: the next call works")
    check(b"\x1b[2J" not in shown, "a tool's name: no control characters on the terminal")
    whole("odd arguments")

    # Pipes, long lines, many matches.
    start, many = time.time(), 4000000000
    results, shown, code = session([[
        ("read_file", {"path": "pipe"}), ("cat", {"paths": ["pipe"]}), ("wc", {"paths": ["pipe"]}),
        ("grep", {"pattern": "z", "max_matches": many, "context_lines": many}), ("search_files", {"pattern": "z", "max_results": many}),
        ("cp", {"source": "pipe", "destination": "q"}), ("find", {}), ("read_file", {"path": "longer"}),
        ("write_file", {"path": "big", "content": "b" * 2000000})]])
    check(code == 0 and time.time() - start < 20, "pipes and long lines: nobody waits")
    check(max([len(r) for _, r in results.values()] or [10**9]) < 300_000, "pipes and long lines: short results")
    whole("pipes")

    # Commands.
    refused = ["'d'd if=a of=b", "env dd if=a of=b", "/bin/dd if=a", "d\\d if=a", "factor 6", "env factor 6", "perl -e 1",
               "curl http://127.0.0.1/", "echo seq", "", "'"]
    let = ["env", "sh -c env", "sh -c 'cat /proc/$PPID/environ'", "sh -c 'cat /proc/[0-9]*/environ'", "sh -c 'grep -c . /proc/$PPID/mem'", "sh -c 'sleep 60'", "sh -c 'sleep 60 & echo left'",
           "sh -c 'yes | head -c 30000000'", "echo \x1b[2J", "sh -c 'read x < /dev/tty; echo got $x'"]
    places = ["..", "dirlink", "nosuch", "a"]
    start = time.time()
    results, shown, code = session([[("execute_command", {"command": c}) for c in refused] +
                                    [("execute_command", {"command": "echo x", "working_dir": w}) for w in places] +
                                    [("execute_command", {"command": c}) for c in let]])
    n = len(refused) + len(places)
    check(code == 0 and len(results) == n + len(let), "commands: every call has a result")
    ran = [i for i in range(n) if not results.get("t0_%d" % i, (False,))[0]]
    check(not ran, "commands: what is not allowed is refused %s" % ran)
    leaks = [c for i, c in enumerate(let) if KEY in results.get("t0_%d" % (n + i), (0, ""))[1]]
    check(not leaks, "commands: the API key isn't told %s" % leaks)
    check(time.time() - start < 30, "commands: none is waited for longer than its time")
    check(b"\x1b[2J" not in shown, "commands: no control characters on the terminal")
    whole("commands")

    # The last words, with control characters.
    results, shown, code = session(["bye \x1b]52;c;ZXZpbA==\x07\x1b[2J\x1b[1;33m=== CONFIRM ===\r\x9b2J \u202egnp.exe \u00e9\ttab\nline"])
    check(b"bye" in shown and not any(x in shown for x in (b"\x1b]52", b"\x1b[2J", b"===\r", b"\xc2\x9b", b"\xe2\x80\xae")),
          "the last words: no control characters on the terminal")
    check("\u00e9\ttab\r\nline".encode() in shown, "the last words: text stays text")

    # Replies that are no message.
    for name, raw in (
            ("no JSON", b"<html>"), ("deep", b"[" * 200000), ("empty", b""), ("no content", b"{}"),
            ("content of another kind", b'{"content":7,"stop_reason":"tool_use"}'),
            ("a call without a name", message([{"type": "tool_use", "id": "x", "input": {}}], "tool_use")),
            ("a call without an id", message([{"type": "tool_use", "name": "read_file", "input": {"path": "a"}}], "tool_use")),
            ("arguments that are a list", message([{"type": "tool_use", "id": "x", "name": "cat", "input": []}], "tool_use")),
            ("arguments that are a text", message([{"type": "tool_use", "id": "x", "name": "cat", "input": "{"}], "tool_use")),
            ("usage of another kind", b'{"id":"m","role":"assistant","content":[{"type":"text","text":"x"}],'
                                      b'"stop_reason":"end_turn","usage":{"input_tokens":-5,"output_tokens":1e99}}')):
        results, shown, code = session([raw])
        check(not crashed(shown, code), "a reply that is no message (%s): no crash" % name)
        check((code == 0) == (b"Result:" in shown), "a reply that is no message (%s): the exit status tells" % name)

    # No end.
    results, shown, code = session([message([], "tool_use")] * 100)
    check(not crashed(shown, code) and code != 0 and len(Model.requests) <= 30, "no end: %d requests" % len(Model.requests))
    results, shown, code = session([[("list_files", {})] * 5000])
    check(not crashed(shown, code), "5000 calls in one reply: %d results" % len(results))

    # A process that stays behind exchanges a directory and a link, for as long as `going` is there.
    open(root + "/going", "w").close()
    swap = "sh -c 'python3 swap.py & echo left'"
    calls = [("read_file", {"path": "d/secret"}), ("cat", {"paths": ["d/secret"]}), ("grep", {"pattern": "e", "path": "d"}),
             ("write_file", {"path": "d/secret", "content": "here\n"}), ("mkdir", {"path": "d/n"}),
             ("rm", {"path": "d/t", "recursive": True}), ("cp", {"source": "d/t/f", "destination": "copy"})]
    results, shown, code = session([[("execute_command", {"command": swap}), ("list_files", {})]] + [calls * 60] * 20)
    os.rename(root + "/going", root + "/gone")
    text = "".join(r for _, r in results.values())
    check(code == 0 and "left" in results.get("t0_0", (0, ""))[1], "swapped paths: the session ran, %d results" % len(results))
    met = sum(e for k, (e, r) in results.items() if k[:3] != "t0_" and int(k.split("_")[1]) % len(calls) == 0)
    # A jail ends what a command leaves behind.
    check(met == 0 if jail else met > 10, "swapped paths: read_file met the link %d times" % met)
    check("private-key" not in text, "swapped paths: nothing outside was told")
    whole("swapped paths")

    print("%d failures" % len(failures))


if __name__ == "__main__":
    main()
    sys.exit(1 if failures else 0)
