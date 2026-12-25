#!/usr/bin/env python3
"""zdmesg against dmesg of util-linux on the same files.

    zig build anchors            or      python3 -I test/anchors.py PATH-OF-ZDMESG
"""
import os, random, re, subprocess, sys, tempfile

EXE = os.path.abspath(sys.argv[1])
passed = failed = 0


def check(what, ok, note=""):
    global passed, failed
    passed, failed = passed + bool(ok), failed + (not ok)
    if not ok:
        print("FAIL", what, str(note)[:1200])


def run(exe, *args, tz="Europe/Berlin", loc="C.UTF-8"):
    p = subprocess.run([exe, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env={"TZ": tz, "LC_ALL": loc, "PATH": os.environ["PATH"]})
    return p.returncode, p.stdout, p.stderr.replace(b"zdmesg", b"dmesg")


def text(rnd):
    return rnd.choice([
        b"Linux version 6.1 (gcc)", b"usb 1-1: new high-speed USB device", b"systemd[1]: Started thing.", b"a:b no space",
        b"caf\xc3\xa9 \xe4\xb8\x96", b"tab\there", b"colon: twice: here", b"back\\slash \"quoted\"", b"esc \x1b[31m \x07 \x7f", b"x" * 300,
    ])


def syslog(rnd, n):
    out, t = b"", 0
    for _ in range(n):
        t += rnd.choice([0, 1, 999, 1500000, 61000000, 90000000000])
        out += b"<%d>[%5d.%06d] %s\n" % (rnd.choice([0, 1, 2, 3, 4, 5, 6, 7, 14, 30, 86, 191]), t // 10**6, t % 10**6, text(rnd))
        if rnd.random() < .1:
            out += b"a line without a number\n"
    return out


def kmsg(rnd, n):
    out, t = [], 0
    for i in range(n):
        t += rnd.choice([0, 1, 999, 1500000, 61000000])
        m = b"".join(b"\\x%02x" % c if c < 32 or c >= 127 or c == 92 else bytes([c]) for c in text(rnd))
        out.append(b"%d,%d,%d,-%s;%s\n%s" % (rnd.choice([0, 3, 4, 6, 7, 14, 30, 191]), i, t, rnd.choice([b"", b",caller=T12", b",caller=C3"]), m,
                                           rnd.choice([b"", b" SUBSYSTEM=usb\n DEVICE=+usb:1-1\n"])))
    return b"\0".join(out)


OPTIONS = ["", "-r", "-x", "-t", "-T", "-d", "-e", "-J", "-J -x", "-x -t", "-d -T", "-d -t", "-x -d", "-x -e", "-d -l err+", "-e -k", "-l err,warn", "-l err+", "-l +err",
           "-l crit", "-f user", "-f daemon,kern", "-k", "-u", "-f auth -l 6", "--time-format iso", "--time-format delta", "--time-format reltime",
           "--time-format raw", "-L=always", "-L=always -x -T", "--color=never", "--noescape", "-H -P"]


def settled(o, a, b):
    """The start of the system is worked out from two clocks, so times of day may be a
    little apart; compare them without the last digits."""
    if any(x in o for x in ("iso",)):
        return [re.sub(rb":\d\d,\d{6}", b"", x) for x in (a, b)]
    return a, b


rnd = random.Random(3)
with tempfile.TemporaryDirectory(prefix="zdmesg-") as d:
    f = d + "/log"
    for kind, make in ("-F", syslog), ("-K", kmsg):
        for n in (1, 5, 60, 400):
            open(f, "wb").write(make(rnd, n))
            for o in OPTIONS:
                for loc in ("C.UTF-8", "C"):
                    if loc == "C" and n != 60:
                        continue
                    # Between two seconds the two can disagree; not twice in a row.
                    for _ in range(4):
                        x, y = run("dmesg", *o.split(), kind, f, loc=loc), run(EXE, *o.split(), kind, f, loc=loc)
                        a, b = settled(o, x[1], y[1])
                        if a == b:
                            break
                    first = next(((p, q) for p, q in zip(a.split(b"\n"), b.split(b"\n")) if p != q), "length")
                    check(f"{kind} {n} {loc} {o}", x[0] == y[0] and a == b, (x[0], y[0], first, y[2]))
    for args in (["-F", d + "/missing"], ["-l", "bogus"], ["-f", "bogus"], ["-n", "9"], ["extra"], ["-r", "-x"], ["--time-format", "x"], ["--nothing"]):
        x, y = run("dmesg", *args), run(EXE, *args)
        check("error: " + " ".join(args).replace(d, ""), x[0] == y[0] == 1 and x[2] == y[2], (x, y))
    # The log itself, which the test may or may not be allowed to read.
    for args in ([], ["-S"], ["-C", "--help"]):
        x, y = run("dmesg", *args), run(EXE, *args)
        check("running kernel " + " ".join(args), x[0] == y[0] and x[2] == y[2], (x[0], x[2], y[0], y[2]))
print(f"{passed} checks passed, {failed} failed")
sys.exit(1 if failed else 0)
