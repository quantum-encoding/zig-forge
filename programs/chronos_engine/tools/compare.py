#!/usr/bin/env python3
"""Two builds of the chronos programs on the same inputs: does anything differ?

    python3 -I tools/compare.py <dir with old binaries> <dir with new binaries>

Each build runs in a sandbox of its own (bubblewrap): private /tmp, /var/lib and /var/run, its own D-Bus
daemon as the system bus, a stand-in for /usr/local/bin, no network, everything else read-only.
So nothing here reaches this machine's clock file, system bus or chronos programs. Compares exit
code, standard output, standard error, the files left behind and what goes over the bus. Clock
readings are replaced by a fixed word first; ticks are not. A program missing from the old
directory is run in the new build only, and its output shown. Exits 1 on any difference.
"""
import difflib
import json
import os
import re
import subprocess
import sys

OLD, NEW = map(os.path.abspath, sys.argv[1:3])

# Runs inside the sandbox. argv: the binaries' directory. Prints a list of [name, result].
INSIDE = r'''
import json, os, signal, subprocess, sys, time
B, names = sys.argv[1], sys.argv[2].split(",")
out = []
env = {"PATH": "/usr/local/bin:/usr/bin:/bin", "HOME": "/tmp/home", "DBUS_SYSTEM_BUS_ADDRESS": "unix:path=/tmp/bus", "DBUS_SESSION_BUS_ADDRESS": "unix:path=/tmp/bus"}
os.makedirs("/tmp/home"); os.makedirs("/tmp/work dir"); os.chdir("/tmp/work dir")
def have(p): return p in names
def ran(name, args, extra={}, cwd=None):
    try:
        p = subprocess.run(args, env={**env, **extra}, stdin=subprocess.DEVNULL, capture_output=True, timeout=20, cwd=cwd)
        r = {"exit": p.returncode, "out": p.stdout.decode("utf-8", "replace"), "err": p.stderr.decode("utf-8", "replace")}
    except subprocess.TimeoutExpired as e:
        r = {"exit": "timeout", "out": (e.stdout or b"").decode("utf-8", "replace"), "err": (e.stderr or b"").decode("utf-8", "replace")}
    out.append([name, r])
def cli(prog, *a, extra={}, note=""):
    if have(prog): ran(" ".join([prog, *map(repr, a)]) + note, [f"{B}/{prog}", *a], extra)
def files(label, *paths):
    out.append(["files " + label, {p: (open(p, "rb").read().decode("latin-1") if os.path.exists(p) else None) for p in paths}])
def tick(text, where="/var/lib/chronos/tick.dat"):
    os.makedirs(os.path.dirname(where), exist_ok=True)
    open(where, "w").write(text)
TICKS = ("/var/lib/chronos/tick.dat", "/tmp/chronos-tick.dat")
AWKWARD = ["", "a b", "quote\"back\\slash", "tab\tnew\nline", "é→🕐", "x" * 300, "$(id)", "%s{d}"]

# chronos-ctl: the clock file directly
for a in ([], ["help"], ["version"], ["nonsense"], ["init"], ["tick"], ["next"], ["next"], ["tick"], ["stamp"], ["stamp", "A"], ["log"], ["log", "A", "act"],
          ["log", "A", "act", "OK"], ["log", "A", "act", "OK", "more"], ["reset"], ["reset", "--force"], ["tick"]):
    cli("chronos-ctl", *a)
for w in AWKWARD:
    cli("chronos-ctl", "stamp", w); cli("chronos-ctl", "log", w, w, w, w)
files("after chronos-ctl", *TICKS)
for t in ("", "  41 \n", "abc", "-1", "18446744073709551615", "18446744073709551616", "9" * 40):
    tick(t); cli("chronos-ctl", "tick", note=f" with tick file {t!r}"); files(f"tick file {t!r}", *TICKS)
tick("7\n")

# chronos-stamp-macos: what install.sh installs as chronos-stamp
for a in ([], ["A"], ["A", "act"], ["A", "act", "why"], *([w, w, w] for w in AWKWARD)):
    cli("chronos-stamp-macos", *a)
    cli("chronos-stamp-macos", *a, extra={"CLAUDE_PROJECT_DIR": "/some/project"}, note=" CLAUDE_PROJECT_DIR")
cli("chronos-stamp-macos", "A", extra={"PROJECT_ROOT": "/root of/project"}, note=" PROJECT_ROOT")
files("after chronos-stamp-macos", *TICKS)

# chronos-run: a program on a terminal of its own, with a spinner to notice
for a in ([], ["/bin/echo", "hi"], ["/bin/sh", "-c", "exit 3"], ["/nonexistent"], ["/bin/sh", "-c", "printf '✻ Pondering… (3s)'; sleep 0.3; cat /tmp/cognitive-state-* | sed 's/^[0-9]*/T/'"]):
    cli("chronos-run", *a)

# graph
for a in (["--help"], ["--no-dbus"], ["--no-dbus", "--window", "10", "--output", "g.svg"], ["--window", "x"], ["--output", "/nowhere/x.svg", "--no-dbus"]):
    cli("cognitive-graph", *a)
files("after cognitive-graph", "cognitive-graph.svg", "g.svg")

# the clients with no bus, then with a bus but no daemon
STAMPS = ("chronos-stamp-cognitive", "chronos-stamp-cognitive-direct", "chronos-stamp")
def stamps(note, words=()):
    for p in STAMPS:
        for a in ([], ["A"], ["A", "act"], ["A", "act", "why"], *([w, w, w] for w in words)):
            cli(p, *a, note=note)
        cli(p, "A", "act", extra={"CLAUDE_PROJECT_DIR": "/some/project", "PWD": "/some/where"}, note=note + " with environment")
    cli("chronos-stamp-cognitive-direct", "A", "act", "why", "1", note=note)
    cli("chronos-stamp-cognitive-direct", "A", "act", "why", "x", note=note)
def ctl(note):
    for a in ([], ["help"], ["version"], ["ping"], ["tick"], ["next"], ["stamp"], ["stamp", "A"], ["stamp", "é→🕐"], ["nonsense"]):
        cli("chronos-ctl-dbus", *a, note=note)
        cli("chronos-ctl-dbus", *a, extra={"CHRONOS_USE_SESSION_BUS": "1"}, note=note + " session bus")
stamps(" (no bus)"); ctl(" (no bus)")
for p in ("chronosd-cognitive", "chronosd-dbus", "cognitive-watcher"): cli(p, note=" (no bus)")
open("/tmp/bus.conf", "w").write("""<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig><type>system</type><listen>unix:path=/tmp/bus</listen><auth>EXTERNAL</auth><policy context="default"><allow user="*"/><allow own="*"/><allow send_type="method_call"/><allow send_type="signal"/><allow receive_type="signal"/><allow send_requested_reply="true"/><allow receive_requested_reply="true"/><allow eavesdrop="true"/></policy></busconfig>""")
bus = subprocess.Popen(["dbus-daemon", "--config-file=/tmp/bus.conf", "--nofork"], stderr=subprocess.DEVNULL)
while not os.path.exists("/tmp/bus"): time.sleep(0.02)
stamps(" (no daemon)"); ctl(" (no daemon)")
for p in ("cognitive-watcher", "cognitive-graph"): cli(p, note=" (bus, no daemon)")
os.makedirs("/var/lib/cognitive-watcher"); cli("cognitive-watcher", note=" (with a database directory)")
if have("cognitive-watcher"):
    ran("the watcher's schema", ["sqlite3", "/var/lib/cognitive-watcher/cognitive-states.db", ".schema", "PRAGMA journal_mode;"])

# each daemon, with raw bus calls and with every client
def call(method, *a, dest="org.jesternet.Chronos", iface="org.jesternet.Chronos"):
    ran(f"call {method} {a}", ["dbus-send", "--bus=unix:path=/tmp/bus", "--print-reply=literal", "--reply-timeout=1000", "--type=method_call", f"--dest={dest}", "/org/jesternet/Chronos", f"{iface}.{method}", *a])
def named():
    return b"true" in subprocess.run(["dbus-send", "--bus=unix:path=/tmp/bus", "--print-reply", "--dest=org.freedesktop.DBus", "/", "org.freedesktop.DBus.NameHasOwner", "string:org.jesternet.Chronos"], capture_output=True).stdout
def daemon(prog, start):
    if not have(prog): return
    if start is None:
        for t in TICKS:
            if os.path.exists(t): os.unlink(t)
    else:
        for t in TICKS: tick(start, t)
    log = open("/tmp/daemon.log", "wb")
    d = subprocess.Popen([f"{B}/{prog}"], env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=log)
    for _ in range(200):
        if named(): break
        time.sleep(0.02)
    call("GetTick"); call("NextTick"); call("NextTick"); call("GetTick")
    call("GetPhiTimestamp", "string:A"); call("GetPhiTimestamp", "string:"); call("GetPhiTimestamp", "string:é→🕐"); call("GetPhiTimestamp", "string:" + "x" * 5000)
    call("GetPhiTimestamp")
    call("LogEvent", "string:A", "string:act", "string:OK", "string:why\"q\\"); call("LogEvent", "string:A")
    call("GetCognitiveState"); call("UpdateCognitiveState", "string:Pondering", "uint32:42"); call("GetCognitiveState"); call("UpdateCognitiveState", "string:Musing"); call("GetCognitiveState")
    call("Introspect", iface="org.freedesktop.DBus.Introspectable"); call("NoSuchMethod"); call("GetTick", iface="org.example.Other")
    stamps(f" ({prog})", AWKWARD if prog == "chronosd-cognitive" else ()); ctl(f" ({prog})"); cli("cognitive-graph", note=f" ({prog})")
    call("Shutdown")
    try: d.wait(timeout=10); code = d.returncode
    except subprocess.TimeoutExpired: d.kill(); d.wait(); code = "did not stop"
    out.append([f"{prog} itself, from {start!r}", {"exit": code, "err": open("/tmp/daemon.log", "rb").read().decode("utf-8", "replace")}])
    files(f"after {prog}", *TICKS)
daemon("chronosd-cognitive", None); daemon("chronosd-cognitive", "1234567\n"); daemon("chronosd-dbus", "9\n"); daemon("chronosd-dbus-test", "9\n")

if have("conductor-dbus-bridge"):
    mon = subprocess.Popen(["dbus-monitor", "--address", "unix:path=/tmp/bus", "interface=org.jesternet.Conductor.StrategicIntelligence"], stdout=open("/tmp/mon", "wb"), stderr=subprocess.DEVNULL)
    time.sleep(0.5); cli("conductor-dbus-bridge"); time.sleep(0.5); mon.terminate(); mon.wait()
    text = open("/tmp/mon").read()
    out.append(["signals from conductor-dbus-bridge", {"out": "\n".join(l for l in text.splitlines() if "StrategicIntelligence" in l or l.startswith("   "))}])

# the socket daemons
import socket
def say(b):
    s = socket.socket(socket.AF_UNIX); s.settimeout(3)
    try:
        s.connect("/tmp/chronos.sock"); s.sendall(b); r = b""
        while True:
            x = s.recv(65536)
            if not x: return r.decode("utf-8", "replace")
            r += x
    except OSError as e: return f"{type(e).__name__}"
    finally: s.close()
def sock(prog):
    if not have(prog): return
    tick("20\n", TICKS[1]); log = open("/tmp/daemon.log", "wb")
    d = subprocess.Popen([f"{B}/{prog}"], env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=log)
    for _ in range(200):
        if say(b"PING\n").startswith("PONG"): break
        time.sleep(0.02)
    for m in (b"PING\n", b"GET_TICK\n", b"NEXT_TICK\n", b"STAMP:A\n", b"STAMP:\n", b"STAMP\n", b"LOG:A:act:OK:why\n", b"LOG:A\n", b"STATUS\n", b"nonsense\n", b"\n", b"\xff\x00\n", b"x" * 9000):
        out.append([f"{prog} {m[:30]!r}", {"out": say(m)}])
    for a in ([], ["version"], ["ping"], ["tick"], ["next"], ["stamp", "A"], ["log", "A", "act", "OK", "why"], ["log", "A"], ["nonsense"]): cli("chronos-ctl-client", *a, note=f" ({prog})")
    out.append(["mode of the socket", {"out": oct(os.stat("/tmp/chronos.sock").st_mode)}])
    say(b"SHUTDOWN\n")
    try: d.wait(timeout=10); code = d.returncode
    except subprocess.TimeoutExpired: d.kill(); d.wait(); code = "did not stop"
    out.append([f"{prog} itself", {"exit": code, "err": open("/tmp/daemon.log", "rb").read().decode("utf-8", "replace")}])
    files(f"after {prog}", "/tmp/chronos.sock", *TICKS)
sock("conductor-daemon"); sock("chronosd")
bus.terminate()
json.dump(out, sys.stdout)
'''

HELPER = "#!/bin/sh\n# a stand-in: says how it was called\necho \"Thinking $* path=$PATH ld=$LD_LIBRARY_PATH\"\n"


def start(binaries, names):
    helper, w = os.pipe()  # bwrap makes the file from it, inside the sandbox
    os.write(w, HELPER.encode())
    os.close(w)
    p = subprocess.Popen(["bwrap", "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--unshare-pid", "--unshare-net", "--unshare-ipc", "--die-with-parent",
                          "--tmpfs", "/var/lib", "--tmpfs", "/run", "--tmpfs", "/usr/local/bin", "--perms", "0755", "--ro-bind-data", str(helper), "/usr/local/bin/get-cognitive-state",
                          "--ro-bind", binaries, "/mnt", "--tmpfs", "/tmp", "--clearenv", "--setenv", "PATH", "/usr/bin:/bin",
                          "/usr/bin/python3", "-I", "-c", INSIDE, "/mnt", ",".join(names)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, pass_fds=[helper])
    os.close(helper)
    return p


def finish(p, binaries):
    out, err = p.communicate()
    if p.returncode != 0:
        sys.exit(f"the sandbox failed for {binaries}:\n{err[-3000:]}")
    return json.loads(out)


def steady(text):
    """What may differ from run to run without the program being different."""
    text = re.sub(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.0*(\+?)\d+Z", r"UTC\1", text)  # the odd plus sign counts
    text = re.sub(r"(time=|sender=:|serial=|destination=:|string \\\":)[\d.]+", r"\1N", text)
    text = re.sub(r"addr: [0-9a-f]+", "addr: N", text)
    text = re.sub(r"^.*(/lib/std/|\.zig:\d+:\d+|0x[0-9a-f]{6,}|^ *\^).*$\n?", "", text, flags=re.M)  # stack traces
    return text


def main():
    programs = [{n for n in os.listdir(d) if re.fullmatch(r"[a-z-]+", n) and os.access(os.path.join(d, n), os.X_OK)} for d in (OLD, NEW)]
    both = sorted(programs[0] & programs[1])
    print("compared: " + ", ".join(both))
    # Side by side. The third run is for the programs that only the new build has: they move the
    # clock too, so they may not run beside the others.
    a, b, c = start(OLD, both), start(NEW, both), start(NEW, sorted(programs[1]))
    old, new, every = finish(a, OLD), finish(b, NEW), finish(c, NEW)
    known = {name for name, _ in new}
    new += [x for x in every if x[0] not in known and any(x[0].startswith(p + " ") or p + " itself" in x[0] for p in programs[1] - programs[0])]
    seen = {}
    for name, r in old:
        seen.setdefault(name, []).append(r)
    same = differ = only = 0
    for name, r in new:
        before = seen.get(name, [])
        if not before:
            only += 1
            print(f"NEW ONLY {name}: {steady(json.dumps(r, ensure_ascii=False))[:400]}")
            continue
        o = before.pop(0)
        a, b = (steady(json.dumps(x, ensure_ascii=False, indent=1).replace("\\n", "\n")) for x in (o, r))
        if a == b:
            same += 1
        else:
            differ += 1
            print(f"DIFFERS {name}")
            print("\n".join("    " + l[:300] for l in list(difflib.unified_diff(a.splitlines(), b.splitlines(), "old", "new", lineterm="", n=0))[2:22]))
    lost = [n for n, rs in seen.items() if rs]
    for n in lost:
        print(f"OLD ONLY {n}")
    print(f"{same} the same, {differ} different, {only} in the new build only, {len(lost)} in the old only")
    return 1 if differ or lost else 0


sys.exit(main())
