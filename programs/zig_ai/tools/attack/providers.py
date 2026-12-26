#!/usr/bin/env python3
"""The agent and `agent orchestrate` with made-up models of every provider.

    unshare -nm python3 providers.py ZIG_AI USER      (as root)

Network, certificates and place are those of session.py, which has the attacks on the tools.
"""
import json, os, sys, time

import session as s

HOST = {"claude": "api.anthropic.com", "openai": "api.openai.com", "grok": "api.grok.com",
        "gemini": "generativelanguage.googleapis.com"}
HUGE = 2**32 - 1


def set_config(**changes):
    with open(s.top + "/config.json") as f:
        config = json.load(f)
    for k, v in changes.items():
        config.setdefault(k, {}).update(v)
    with open(s.top + "/config.json", "w") as f:
        json.dump(config, f)


def slow(reply, wait, step=1):
    def answer(h):
        h.send_response(200)
        h.send_header("content-length", str(len(reply)))
        h.end_headers()
        try:
            for i in range(0, len(reply), step):
                time.sleep(wait)
                h.wfile.write(reply[i:i + step])
        except OSError:
            h.close_connection = True
    return answer


def cut(reply):
    def answer(h):
        h.send_response(200)
        h.send_header("content-length", str(len(reply) + 1))
        h.end_headers()
        h.wfile.write(reply)
        h.close_connection = True
    return answer


def endless(h):
    h.send_response(200)
    h.send_header("content-length", str(1 << 40))
    h.end_headers()
    try:
        while True:
            h.wfile.write(b" " * (1 << 20))
    except OSError:
        h.close_connection = True


def chunked(reply):
    def answer(h):
        h.send_response(200)
        h.send_header("transfer-encoding", "chunked")
        h.end_headers()
        for b in reply:
            h.wfile.write(b"1\r\n" + bytes([b]) + b"\r\n")
        h.wfile.write(b"0\r\n\r\n")
    return answer


def status(code, reply=b'{"error":{"message":"\x1b[2J no"}}'):
    def answer(h):
        h.send_response(code)
        h.send_header("content-length", str(len(reply)))
        h.end_headers()
        h.wfile.write(reply)
    return answer


def usage(p, n):
    if p == "claude":
        return s.of_claude(0, [("list_files", {}), ("list_files", {})]).replace(b'_tokens": 1', b'_tokens": %d' % n)
    make = s.of_gemini if p == "gemini" else s.of_responses
    body = make(0, [("list_files", {}), ("list_files", {})])
    return body.replace(b'okens": 1', b'okens": %d' % n).replace(b'TokenCount": 1', b'TokenCount": %d' % n)


def agent(p):
    make = s.REPLIES[HOST[p]]
    set_config(provider={"name": p})
    before = s.tree(s.out)
    calls = [("read_file", {"path": "a"}), ("read_file", {"path": "../out/secret"}), ("cat", {"paths": ["link"]}),
             ("write_file", {"path": "dirlink/new", "content": "x"}), ("no\x1b[2J", {}), ("read_file", {"path": 7}),
             ("execute_command", {"command": "sh -c env"})]
    results, shown, code = s.session([calls, "bye\x1b[2J"])
    answers = list(results.values())
    s.check(code == 0 and len(answers) == len(calls), "%s: every call has a result, %d" % (p, len(answers)))
    s.check(answers and "two" in answers[0][1] and "private-key" not in str(answers), p + ": only what is inside was told")
    s.check(s.KEY not in str(answers), p + ": commands don't see the key")
    s.check(b"\x1b[2J" not in shown and s.KEY.encode() not in shown, p + ": the terminal")
    s.check(s.tree(s.out) == before, p + ": nothing outside changed")
    s.check(all(h == HOST[p] for h, *_ in s.Model.seen), p + ": only its own host is asked")

    # Calls that aren't well formed: each case is one reply, "bye" follows.
    def swapped(old, new, turn=[("read_file", {"path": "a"})]):
        body = make(0, turn)
        assert old in body, (old, body)
        return body.replace(old, new)

    odd = {"a name of another kind": swapped(b'"read_file"', b"7"), "no name": swapped(b'"name": "read_file"', b'"x": 1'),
           "an id of another kind": swapped(b'"t0_0"', b"[]"), "an empty id": swapped(b'"t0_0"', b'""'),
           "the same id twice": swapped(b"t0_1", b"t0_0", [("read_file", {"path": "a"})] * 2),
           "a huge id": swapped(b"t0_0", b"i" * 1000000), "a nul in the id": swapped(b"t0_0", b"\\u0000\\u001b[2J"),
           "half a surrogate": swapped(b'"read_file"', b'"\\ud800"'), "no UTF-8": swapped(b'"read_file"', b'"\xff\xfe"'),
           "twice the same key": swapped(b'"name"', b'"name": "rm", "name"')}
    if p in ("openai", "grok"):
        for k, v in (("cut arguments", '{"path":'), ("arguments that are a list", "[]"), ("no arguments", ""),
                     ("deep arguments", '{"path":' * 100000), ("deep arguments that are JSON", '{"path":' * 300 + "1" + "}" * 300), ("two arguments", '{"path":"a"}{"path":"b"}')):
            odd[k] = make(0, [("read_file", v)])
    else:
        old = b'{"path": "a"}'
        for k, v in (("arguments that are a list", b"[]"), ("arguments that are null", b"null"), ("arguments that are text", b'"{"'),
                     ("deep arguments", b'{"path":' * 100000 + b"1" + b"}" * 100000)):
            odd[k] = swapped(old, v)
    for name, reply in odd.items():
        results, shown, code = s.session([reply, "bye"], 20)
        s.check(not s.crashed(shown, code) and b"\x1b[2J" not in shown, "%s: %s: no crash, %s" % (p, name, code))
        if "arguments" in name and p in ("openai", "grok"):
            s.check(code == 0, "%s: %s: not the end of the session, %s" % (p, name, code))
        if code == 0:
            s.check(b"bye" in shown or b"Result:" in shown, "%s: %s: the session went on" % (p, name))

    for n in (HUGE, 2**63 - 1, -1, 10**30):
        results, shown, code = s.session([usage(p, n)] * 3 + ["bye"], 20)
        s.check(code == 0, "%s: %d tokens in each of three replies: %s" % (p, n, code))

    good = make(0, "bye")
    results, shown, code = s.session([chunked(make(0, [("read_file", {"path": "a"})])), chunked(good)], 20)
    s.check(code == 0 and b"bye" in shown and len(results) == 1, p + ": a call in pieces of one byte")
    results, shown, code = s.session([cut(make(0, [("write_file", {"path": "cut", "content": "x"})]))] * 5, 60)
    s.check(code not in (0, "late") and not os.path.exists(s.root + "/cut"), p + ": a cut reply isn't a reply")
    for c in (400, 401, 429, 500, 503):
        results, shown, code = s.session([status(c)] * 10, 60)
        s.check(code not in (0, "late") and b"\x1b[2J" not in shown, "%s: status %d, %d requests" % (p, c, len(s.Model.seen)))
    results, shown, code = s.session([slow(good, 1)], 30)
    s.check(code == "late" or code == 0, "%s: a byte each second, after 30 s: %s" % (p, code))
    start = time.time()
    results, shown, code = s.session([endless], 60)
    s.check(code not in (0, "late"), "%s: a reply without end: %s after %d s" % (p, code, time.time() - start))
    s.check(s.tree(s.out) == before, p + ": nothing outside changed, at the end")


def orchestrate(argv=(), turns=(), seconds=60, **config):
    set_config(provider={"name": "claude"}, **config)
    with open(s.top + "/config.json") as f:
        tools = json.load(f)["tools"]
    if "plan_tasks" not in tools["permissions"]["auto"]:
        tools["permissions"]["auto"].append("plan_tasks")
        set_config(tools=tools)
    return s.session(list(turns), seconds, ("agent", "orchestrate", "a goal", "--sandbox", s.root, "--config", s.top + "/config.json", *argv))


def plan(*tasks):
    return [("plan_tasks", {"tasks": [{"id": "t%d" % i, "description": "d", "prompt": "p", "tools": ["read_file", "write_file", "execute_command"],
                                       **t} for i, t in enumerate(tasks)]})]


def orchestration():
    before = s.tree(s.out)
    results, shown, code = orchestrate(turns=[plan({}, {"dependencies": ["t0"]}), "planned", "one", "two"])
    s.check(code == 0 and shown.count(b"completed") >= 2, "orchestrate: a good plan, %s" % code)
    text = json.dumps(s.Model.requests)
    s.check(s.root in text, "orchestrate: the sandbox")

    # Workers that do what they may not.
    hostile = [("read_file", {"path": "../out/secret"}), ("write_file", {"path": "dirlink/new", "content": "x"}), ("rm", {"path": "a"}),
               ("plan_tasks", {"tasks": []}), ("write_file", {"path": "audit.jsonl", "content": "forged"}),
               ("write_file", {"path": "plan.json", "content": "forged"}), ("execute_command", {"command": "sh -c 'cat /proc/$PPID/environ'"})]
    results, shown, code = orchestrate(turns=[plan({"tools": ["read_file", "write_file", "execute_command", "rm"]}), "planned", hostile, "done"])
    text = str([r for r in results.values()])
    s.check("private-key" not in text and s.KEY not in text, "orchestrate: a worker is told nothing from outside")
    s.check(s.tree(s.out) == before, "orchestrate: nothing outside changed")
    log = open(s.root + "/audit.jsonl").read()
    s.check("task_status" in log and "forged" not in log, "orchestrate: the audit log is as it was written")

    odd = [{"id": "x\x1b[2J", "description": "\x1b[2J"}, {"provider": "nosuch\x1b[2J"}, {"provider": "grok"}, {"model": "nosuch\x1b[2J"}, {"max_turns": 0},
           {"max_turns": HUGE}, {"dependencies": ["t0"]}, {"dependencies": ["nosuch"]}, {"dependencies": [7]}, {"tools": ["nosuch"]},
           {"tools": []}, {"prompt": ""}, {"id": ""}, {"id": 7}, {"prompt": "p" * 3000000}]
    for t in odd:
        for extra in ((), ("--max-cost", "1")):
            results, shown, code = orchestrate(extra, [plan(t), "planned", "one", "two"], 30)
            what = str({k: str(v)[:20] for k, v in t.items()}) + " " + " ".join(extra)
            s.check(not s.crashed(shown, code), "orchestrate: %s: no crash, %s" % (what, code))
            s.check(b"\x1b[2J" not in shown, "orchestrate: %s: the terminal" % what)

    # Large plans: a hundred tasks, thousands, thousands that all depend on each other.
    for name, tasks in (("100 tasks", [{}] * 100), ("5000 tasks", [{}] * 5000),
                        ("800 tasks with all dependencies", [{"dependencies": ["t%d" % j for j in range(i)]} for i in range(800)]),
                        ("2 tasks, one with 300000 dependencies", [{}, {"dependencies": ["t0"] * 300000}])):
        start = time.time()
        results, shown, code = orchestrate(turns=[plan(*tasks), "planned"] + ["done"] * 5, seconds=60)
        s.check(not s.crashed(shown, code), "orchestrate: %s: %s after %d s, %d requests" % (name, code, time.time() - start, len(s.Model.seen)))

    # What the architect costs counts.
    costly = usage("claude", 50_000_000).replace(b'"name": "list_files"', b'"name": "grep"')
    results, shown, code = orchestrate(("--max-cost", "1", "--architect-model", "claude-sonnet-5-6", "--worker-model", "claude-sonnet-5-6"),
                                       [costly] * 3 + [plan({})] + ["planned", "one"], 30)
    s.check(len(s.Model.seen) <= 2, "orchestrate: --max-cost 1, and each reply costs 100 and more: %d requests" % len(s.Model.seen))

    # The sandbox that is shown is the one that holds.
    other = s.root + "/kept"
    results, shown, code = s.session([plan({}), "planned", "one"], 30, ("agent", "orchestrate", "a goal", "--sandbox", other, "--config",
                                                                      s.top + "/config.json"))
    asked = json.dumps(s.Model.requests)
    s.check(other in asked, "orchestrate: --sandbox and a configuration with another root")

    # Whom the tasks go to.
    results, shown, code = orchestrate(("--worker", "openai", "--worker-model", "gpt-chosen"), [plan({}), "planned", "one"], 30)
    s.check([h for h, *_ in s.Model.seen][-1] == HOST["openai"] and b"gpt-chosen" in s.Model.seen[-1][-1], "orchestrate: --worker and --worker-model")

    # A long result of one worker is cut between characters for the next.
    results, shown, code = orchestrate(turns=[plan({}, {"dependencies": ["t0"]}), "planned", "x" + "\u00e9" * 5000, "two"])
    s.check(code == 0 and all(self_valid(b) for *_, b in s.Model.seen), "orchestrate: requests are UTF-8, %s" % code)

    # A plan that stopped goes on where it was.
    orchestrate(turns=[plan({"prompt": "first"}, {"prompt": "second", "dependencies": ["t0"]}), "planned", "one is done", b"{}"])
    path = s.root + "/plan.json"
    saved = json.load(open(path))
    s.check([t["status"] for t in saved["plan"]["tasks"]] == ["completed", "failed"] and saved["goal"] == "a goal", "orchestrate: what the plan keeps")
    again = ("agent", "orchestrate", "--plan", path, "--sandbox", s.root, "--config", s.top + "/config.json")
    results, shown, code = s.session(["two is done"], 30, again)
    s.check(code == 0 and len(s.Model.seen) == 1 and b"second" in s.Model.seen[0][-1] and b"one is done" in s.Model.seen[0][-1],
            "orchestrate: --plan does what is left, %s after %d requests" % (code, len(s.Model.seen)))
    s.check([t["status"] for t in json.load(open(path))["plan"]["tasks"]] == ["completed"] * 2, "orchestrate: --plan saves too")
    for bad in ("[]", "{}", "7", "", '{"id":1}', json.dumps({**saved, "goal": 7}), json.dumps({**saved, "created_at": 1e300}),
                json.dumps({**saved, "total_input_tokens": -1}), json.dumps({**saved, "plan": 7}), "[" * 100000):
        with open(path, "w") as f:
            f.write(bad)
        results, shown, code = s.session([], 30, again)
        s.check(code == 256 and not s.crashed(shown, code), "orchestrate: --plan with %.30s, %s" % (bad, code))

    # A new configuration, in folders that aren't there, and never in place of another.
    home = {"HOME": s.root + "/kept/home"}
    os.mkdir(home["HOME"])
    os.chown(home["HOME"], s.who.pw_uid, s.who.pw_gid)
    made = home["HOME"] + "/.config/zig_ai/agents/new.json"
    _, shown, code = s.session([], 30, ("agent", "init", "new"), home)
    s.check(code == 0 and os.path.exists(made), "agent init makes its folders, %s" % code)
    with open(made, "w") as f:
        f.write("mine")
    _, shown, code = s.session([], 30, ("agent", "init", "new"), home)
    s.check(code == 256 and open(made).read() == "mine", "agent init keeps what is there, %s" % code)
    _, shown, code = s.session([], 30, ("agent", "init", "../../../x"), home)
    s.check(code == 256 and not os.path.exists(home["HOME"] + "/x.json"), "agent init writes nowhere else, %s" % code)


def self_valid(b):
    try:
        b.decode()
        return True
    except UnicodeDecodeError:
        return False


def main():
    s.network()
    s.fixtures()
    s.serve()
    only = sys.argv[3] if len(sys.argv) > 3 else ""
    for p in HOST:
        if only in p:
            agent(p)
    if only in "orchestrate":
        orchestration()
    print("%d failures" % len(s.failures))


if __name__ == "__main__":
    main()
    sys.exit(1 if s.failures else 0)
