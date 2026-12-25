#!/usr/bin/env python3
"""Time zedit on a large file, in tmux.

    python3 -I tools/large_file.py ZEDIT TMUX [MIB]

Prints how long after each key the screen shows the result, polled every 5 ms.
"""
import os
import subprocess
import sys
import tempfile
import time

zedit, tmux = map(os.path.abspath, sys.argv[1:3])
mib = int(sys.argv[3]) if len(sys.argv) > 3 else 1024
with tempfile.TemporaryDirectory(prefix="zedit-large-", dir=os.environ.get("TMPDIR", "/var/tmp"), ignore_cleanup_errors=True) as d:
    line = b"%09d the quick brown fox jumps over the lazy dog, again and again\n"
    n = 0
    with open(d + "/big", "wb") as f:
        while f.tell() < mib << 20:
            f.write(b"".join(line % i for i in range(n + 1, n + 50001)))
            n += 50000
    env = {"HOME": d, "PATH": "/usr/bin:/bin", "TERM": "xterm-256color", "LC_ALL": "C.UTF-8"}

    def t(*a):
        return subprocess.run([tmux, "-S", d + "/s", "-f", "/dev/null", "-u", *a], capture_output=True, env=env, cwd=d).stdout.decode()

    def until(what, want, absent=False, limit=40):
        start = time.time()
        while (want in t("capture-pane", "-p").replace("\n", " \n")) == absent:
            if time.time() - start > limit:
                screen = t("capture-pane", "-p")
                t("kill-server")
                sys.exit(f"never: {what}\n{screen}")
            time.sleep(0.005)
        print(f"{(time.time() - start) * 1000:8.0f} ms  {what}", flush=True)

    print(f"{os.path.getsize(d + '/big') / 2**20:.0f} MiB, {n} lines")
    t("new-session", "-d", "-x", "100", "-y", "30", zedit, "big")
    t("set", "-g", "status", "off")
    until("the first screen", "000000001 the")
    until("all of it loaded", "[loading]", absent=True)
    t("send-keys", "C-End")
    until("to the end", f"{n:09d} the")
    t("send-keys", "C-g", str(n // 2), "Enter")
    until("to the middle line", f"{n // 2:09d} the")
    t("send-keys", "typed")
    until("typing there", "typed")
    t("send-keys", "C-f", f"{n // 2 - 1:09d}", "Enter")
    until("finding text almost a whole file away", f" {n // 2 - 1}:10/")
    t("send-keys", "C-a", "C-x")
    until("cutting everything", ":1/1 ")
    t("send-keys", "C-z")
    until("undoing that", f"/{n + 1} ")
    t("send-keys", "C-s")
    until("saving", "Saved")
    rss = open(f"/proc/{t('display-message', '-p', '#{pane_pid}').strip()}/status").read().split("VmHWM:")[1].split("kB")[0]
    print(f"{int(rss) / 1024:8.0f} MiB peak memory")
    t("kill-server")
