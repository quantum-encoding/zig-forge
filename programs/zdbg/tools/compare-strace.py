#!/usr/bin/env python3
"""Runs commands under ztrace and strace, at fixed addresses, and compares what they say:
compare-strace.py ZTRACE [-v] [-f] [COMMAND...]. For Linux, with strace 6.1. Without a
command it takes those in COMMANDS, which need nothing but Debian.

Two runs of a program differ in process numbers, times, random bytes and what the kernel
puts on the stack, so those are masked. Lines are compared as a set per name of call."""
import collections
import concurrent.futures as cf
import os
import re
import shlex
import subprocess
import sys
import tempfile

COMMANDS = """
true
ls -la /usr/bin
cat /etc/passwd
cp /etc/passwd /dev/null
date
id
uname -a
df /
ps aux
find /usr/share/doc -maxdepth 2 -name copyright
sort /etc/services
tar cf /dev/null /etc/ssl
gzip -c /etc/services
sleep 0.01
timeout 5 env true
sh -c 'ls /etc | sort | tail -3; (exit 3); echo $?'
python3 -c 'import socket, threading, subprocess; a, b = socket.socketpair(); a.send(b"x"); b.recv(4); t = threading.Thread(target=print, args=(1,)); t.start(); t.join(); subprocess.run(["true"])'
""".strip().splitlines()

MASKS = [
    (r"^\d+ +", ""),
    (r"0x7ff[0-9a-f]{9}\b", "STACK"),
    (r"\b(si_pid|si_[us]time|tv_sec|tv_n?usec|tv_nsec|si_timerid)=-?\d+( /\* [0-9.]+ s \*/)?", r"\1=N"),
    (r"^((?:<\.\.\. )?getrandom.*?)\"(\\x..)*\"", r'\1"RANDOM"'),
    (r"\b\d{4,7}\b(?=[,\]) ]|$)", "N"),
    (r"/(tmp|proc)/[^\"]*", r"/\1/X"),
    (r"\b(uptime|loads|freeram|sharedram|bufferram|procs)=(\[.*?\]|\d+)", r"\1=N"),
    (r"inode=\"?\d+", "inode=N"),
]


def joined(lines):
    """Puts together what another process cut in two."""
    begun = {}
    for l in lines:
        pid = l.split(" ", 1)[0]
        if l.endswith("<unfinished ...>\n"):
            begun[pid] = l[: -len(" <unfinished ...>\n")]
        elif m := re.match(r"\d+ +<\.\.\. \w+ resumed>(.*)", l, re.S):
            yield begun.pop(pid, "?") + m[1]
        else:
            yield l


def text(tool, command):
    with tempfile.NamedTemporaryFile() as f:
        subprocess.run([*tool, "-o", f.name, *command], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
        out = []
        for l in joined(open(f.name, encoding="latin-1")):
            for a, b in MASKS:
                l = re.sub(a, b, l.rstrip("\n"))
            # The column of the result depends on what was masked.
            out.append(re.sub(r" *\) += ", ") = ", re.sub(r" +", " ", l)))
        return out


def one(job):
    ztrace, follow, command = job
    f = ["-f"] if follow else []
    ours = text([ztrace, "-R", *f], command)
    theirs = text(["setarch", "-R", "strace", *f], command)
    a, b = collections.Counter(ours), collections.Counter(theirs)
    return command, len(theirs), sum((a & b).values()), list((a - b).elements()), list((b - a).elements())


if __name__ == "__main__":
    args = sys.argv[2:]
    verbose, follow = "-v" in args, "-f" in args
    if verbose:
        import signal
        signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    commands = [shlex.split(a) for a in [a for a in args if a not in ("-v", "-f")] or COMMANDS]
    total = same = 0
    with cf.ThreadPoolExecutor(os.cpu_count()) as pool:
        for command, n, equal, ours, theirs in pool.map(one, [(os.path.abspath(sys.argv[1]), follow, c) for c in commands]):
            total += equal + max(len(ours), len(theirs))
            same += equal
            print(f"{shlex.join(command)[:60]}: {n} lines, {equal} the same, {len(ours)} only ztrace, {len(theirs)} only strace")
            if verbose:
                for l in sorted(ours):
                    print("  z", l[:300])
                for l in sorted(theirs):
                    print("  s", l[:300])
    print(f"{same} of {total} the same")
