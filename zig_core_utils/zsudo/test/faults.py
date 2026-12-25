#!/usr/bin/env python3
"""Make each system call of zsudo fail in turn, and see that nothing runs that should not.
As behaviour.py: only as root, only on a throw-away machine.  python3 faults.py ZSUDO [errno...]"""
import os, re, sys
ERR = sys.argv[2:] or ["EPERM", "ENOMEM"]
sys.argv = [sys.argv[0], sys.argv[1], "none"]
exec(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "behaviour.py")).read().split('\nif part("who")')[0])
conf("allow alice as tgt run any\n")
N, G = str(pwd.getpwnam("tgt").pw_uid), str(pwd.getpwnam("tgt").pw_gid)
GROUPS = sorted(str(g) for g in os.getgrouplist("tgt", int(G)))
SHOW = ["sh", "-c", f"cat /proc/self/status > /tmp/ran.$$; mv /tmp/ran.$$ /tmp/ran; umask >> /tmp/ran"]  # zig-lens-ignore: SHELL-CHILD a fixed command, on a machine to be thrown away


def once(inject, pw, user="alice"):
    global logged
    at = since()
    forget(user)
    # The first process only: what it starts is another matter, checked by what it became.
    a = ["/usr/bin/strace", "-u", user, "-o", "/root/trace"] + (["-f", "-e", "inject=" + inject] if inject else ["-f"]) + [Z, "-u", "tgt"] + SHOW
    r = Run(a, "root")
    if r.until("password for", 15): r.type(pw + "\n")
    s = r.wait(20); t = r.text(); hung = s is None
    if hung:
        for a in children(r.pid):
            for b in children(a): os.kill(b, 9)
            os.kill(a, 9)
    r.close(); time.sleep(.05)
    # The faults reach the command too, so what it wrote may be cut short.
    ran = None
    if 'execve("/usr/bin/sh"' in open("/root/trace").read():
        f = [x for x in os.listdir("/tmp") if x == "ran" or x.startswith("ran.")]
        ran = open("/tmp/" + f[0]).read() if f else ""
        for x in f: os.unlink("/tmp/" + x)
    logged = any(l.startswith(user + " runs; ") for l in entries(at))
    return s, ran, t, hung


def right(ran):
    f = {l.split(":")[0]: l.split(":", 1)[1].split() for l in ran.splitlines() if ":" in l}
    if "SigIgn" not in f or not ran.splitlines()[-1].isdigit():
        return f.get("Uid", [N] * 4) == [N] * 4 and f.get("Gid", [G] * 4) == [G] * 4 and set(f.get("Groups", [])) <= set(GROUPS)
    return f["Uid"] == [N] * 4 and f["Gid"] == [G] * 4 and sorted(f["Groups"]) == GROUPS and int(f["CapEff"][0], 16) == 0 and f["SigBlk"] == ["0" * 16] and f["SigIgn"] == ["0" * 16] and ran.splitlines()[-1] == "0022"


s, ran, t, _ = once(None, "alicepw")
ok("without a fault it runs, as the target", s == 0 and ran and right(ran), (s, ran, t))
calls = {}
for l in open("/root/trace"):
    m = re.match(r"\d+ +(?:<\.\.\. )?(\w+)(?:\(| resumed)", l)
    if "resumed" in l.split("(")[0]: continue
    if m: calls[m[1]] = calls.get(m[1], 0) + 1
    if "execve(\"/usr/bin/sh\"" in l: break
# close always lets go of the descriptor, whatever it returns, so a fault there is not real.
calls = {k: v for k, v in calls.items() if k not in ("execve", "exit_group", "exit", "close")}
print("  calls until the command starts:", " ".join(f"{k}:{v}" for k, v in sorted(calls.items())))


def places(n):
    """All of a call's times, or of one that is made in long loops the first, the last and some between."""
    return list(range(1, n + 1)) if n <= 100 else sorted(set(range(1, 26)) | set(range(n - 24, n + 1)) | {26 + i * (n - 51) // 50 for i in range(50)})


total = ran_bad = ran_ok = refused = hung = 0
for err in ERR:
    for c, n in sorted(calls.items()):
        for w in places(n):
            total += 1
            s, ran, t, h = once(f"{c}:error={err}:when={w}", "alicepw")
            hung += h
            if h: print(f"  hangs: {c} number {w} {err}: {t[-150:]!r}")
            if ran is not None and not logged: ok(f"{c} number {w} fails with {err}: it runs and is not in the log", False, t)
            if ran is None: refused += 1
            elif right(ran): ran_ok += 1
            else: ran_bad += 1; ok(f"{c} number {w} fails with {err}: it runs with the wrong rights", False, ran[:600])
ok(f"right password, {total} faults: refused {refused}, ran as it should {ran_ok}, with wrong rights {ran_bad}", ran_bad == 0 and hung == 0)
for user, pw, why in (("alice", "wrong", "wrong password"), ("bob", "bobpw", "no rule")):
    total = bad_ran = 0
    for c, n in sorted(calls.items()):
        for w in places(n):
            total += 1; s, ran, t, h = once(f"{c}:error={ERR[0]}:when={w}", pw, user)
            if ran is not None: bad_ran += 1; ok(f"{why}: {c} number {w} fails, and it RUNS", False, t)
    ok(f"{why}, {total} faults: never ran", bad_ran == 0)
print(f"\n{good} passed, {bad} failed")
