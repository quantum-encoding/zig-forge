#!/usr/bin/env python3
"""zlogd as root in a virtual machine: giving up root, the real /dev/kmsg, and power cuts.

    zig build vm-init -Doptimize=safe && zig build -Doptimize=safe
    python3 -I tools/vm_test.py zig-out/bin [cuts]
    python3 -I tools/vm_test.py zig-out/bin reuse <kernel>

Needs qemu-system-x86_64 with KVM, a readable kernel with virtio-blk and ext4 built in, and
e2fsprogs; no root. Each round boots a new disk, stops the machine dead (SIGKILL to qemu, which
loses whatever the guest had not flushed to its disk) while messages pour in, boots it again on
what is left, and reads the disk from outside with debugfs. The second form needs no disk, but a
kernel that attaches a pidfd of the sender even when that has ended (7.3.9 does): a process that gets a unit's old number must not get its name.
"""
import concurrent.futures
import json
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time

BIN = os.path.abspath(sys.argv[1])
REUSE = sys.argv[3] if sys.argv[2:3] == ["reuse"] else None
CUTS = int(sys.argv[2]) if len(sys.argv) > 2 and not REUSE else 6
TOOLS = os.path.dirname(os.path.abspath(__file__))
KERNEL = REUSE or f"/usr/lib/modules/{os.uname().release}/vmlinuz"


def need(ok, what, detail=""):
    if not ok:
        raise SystemExit(f"FAIL {what}\n{detail}")


def boot(disk, initrd, phase, stop=None):
    """Run the machine; `stop(line)` returning a number of seconds cuts the power after them."""
    p = subprocess.Popen(["qemu-system-x86_64", "-enable-kvm", "-cpu", "host", "-m", "256", "-nographic", "-no-reboot", "-nic", "none",
                          "-kernel", KERNEL, "-initrd", initrd, "-append", f"console=ttyS0 loglevel=1 printk.devkmsg=on panic=-1 {phase}",
                          *(["-drive", f"file={disk},format=raw,if=virtio"] if disk else [])],
                         stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    guard = threading.Timer(90, p.kill)
    guard.start()
    lines = []
    for raw in p.stdout:
        if not raw.endswith(b"\n"):
            break  # the cut came in the middle of a line
        line = raw.decode("utf-8", "replace").strip()
        if "@@ " not in line and '{"stream"' not in line:
            continue
        lines.append(line.split("@@ ", 1)[-1])
        after = stop(lines[-1]) if stop else None
        if after is not None:
            time.sleep(after)
            p.kill()
            stop = None
    p.wait()
    guard.cancel()
    return lines


def unescape(s):
    return re.sub(rb"\\x([0-9a-f]{2})", lambda m: bytes([int(m[1], 16)]), s).decode("utf-8", "backslashreplace")


def one(i, work):
    rng = random.Random(i)
    d = f"{work}/{i}"
    initrd = f"{work}/initrd.cpio"
    os.makedirs(f"{d}/out")
    disk = f"{d}/disk"
    with open(disk, "wb") as f:
        f.truncate(96 << 20)
    subprocess.run(["mkfs.ext4", "-q", "-F", disk], check=True)

    cut_at = rng.randrange(3500, 9000) // 100 * 100
    started = []

    def stop(line):
        # The second sender starts again at 1.
        if line.startswith("STOPPED"):
            started.append(1)
        if started and line == f"SENT {cut_at} at {line.split(' ')[-1]}":
            return rng.random() * 0.25
        return None

    first = boot(disk, initrd, "phase1", stop)
    need("ROOT-WITHOUT-USER ready=false status=256" in first, "root without --user is refused", first)
    need(first.count("READY true") == 2 and "STOPPED 0" in first, "started, stopped and started again", first)
    status = {x.split()[1]: x.split()[2:] for x in first if x.startswith("STATUS")}
    need(status["Uid:"] == ["990"] * 4 and status["Gid:"] == ["991"] * 4 and status["Groups:"] == [], "no root ids left", status)
    need(all(int(status[c][0], 16) == 0 for c in ("CapInh:", "CapPrm:", "CapEff:", "CapAmb:")), "no capabilities left", status)
    need(status["NoNewPrivs:"] == ["1"] and status["Threads:"] == ["1"], "cannot gain any", status)

    second = boot(disk, initrd, "phase2")
    need("READY true" in second and "STOPPED 0" in second and "UNMOUNT SUCCESS" in second, "runs on what the cut left", second)

    subprocess.run(["e2fsck", "-fp", disk], stdout=subprocess.DEVNULL)
    subprocess.run(["debugfs", "-R", f"rdump / {d}/out", disk], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    log = f"{d}/out/log"
    v = subprocess.run([f"{BIN}/zlog", "verify", "--dir", log], capture_output=True, text=True)
    need(v.returncode == 0, "verify after the cut", v.stdout + v.stderr)
    for part in (log, f"{log}/user"):
        c = subprocess.run([sys.executable, "-I", f"{TOOLS}/check_log.py", part], capture_output=True, text=True)
        need(c.returncode == 0 and c.stdout, "check_log.py after the cut", c.stderr)
    entries = [json.loads(x) for x in subprocess.run([f"{BIN}/zlog", "-o", "json", "--dir", log], capture_output=True, text=True).stdout.splitlines()]
    boots = list(dict.fromkeys(e["boot"] for e in entries))
    need(len(boots) == 2, "two boots", boots)

    counts = [int(e["message"].split()[0]) for e in entries if e.get("claimed", {}).get("tag") == "count" and e["boot"] == boots[0]]
    need(counts[:500] == list(range(1, 501)) and counts[500:] == list(range(1, len(counts) - 499)), "messages before the cut: a prefix, in order")
    kept = len(counts) - 500
    # Synced at least every 200 ms: what was sent a second before the last thing we heard is safe.
    sent = [(int(x.split()[1]), int(x.split()[3])) for x in first[first.index("STOPPED 0"):] if x.startswith("SENT")]
    safe = max([n for n, t in sent if t <= sent[-1][1] - 1000], default=0)
    need(kept >= safe, f"kept {kept}, but {safe} were synced")
    need(all(e["uid"] == 1234 and e["gid"] == 1234 for e in entries if e.get("claimed", {}).get("tag") == "count"), "the sender's uid")

    svc = [e for e in entries if e.get("unit") == "svc"]
    need(len(svc) >= 2 and all(e["message"] == "from the service" and e["severity"] == "warning" for e in svc), "service output", svc)
    injected = [e for e in entries if e["message"] == "written by a process"]
    need(len(injected) == 2 and all(e["source"] == "kmsg" and e["facility"] == "user" for e in injected), "/dev/kmsg from a process is not the kernel", injected)

    # The kernel's own account of the second boot, record by record.
    raw = open(f"{d}/out/kmsg.txt", "rb").read()
    want = {}
    for m in re.finditer(rb"^(\d+),(\d+),(\d+),[^;\n]*;([^\n]*)\n", raw, re.M):
        want[int(m[2])] = (int(m[1]), int(m[3]), unescape(m[4]))
    names = "emerg alert crit err warning notice info debug".split()
    got = {}
    for e in entries:
        if "kernel_seq" in e and e["boot"] == boots[1]:
            got[int(e["kernel_seq"])] = (names.index(e["severity"]), int(e["monotonic_ns"]) // 1000, e["message"])
    need(len(want) > 100 and all(got.get(n) == (p & 7, us, text) for n, (p, us, text) in want.items() if n <= max(got)), "kernel records as another reader sees them",
         [(n, want[n], got.get(n)) for n in want if n <= max(got) and got.get(n) != (want[n][0] & 7, *want[n][1:])][:3])
    for b in boots:
        seqs = [int(e["kernel_seq"]) for e in entries if "kernel_seq" in e and e["boot"] == b]
        need(seqs == list(range(seqs[0], seqs[0] + len(seqs))), "each kernel record once, across a restart")
    note = [e["message"] for e in entries if "not clean" in e["message"] or "damaged" in e["message"]]
    shutil.rmtree(d)
    return f"ok   cut {i}: after message {cut_at}, kept {kept} (at least {safe} synced), {len(got)} kernel records; {note or 'nothing torn'}"


def reuse(work):
    lines = boot(None, f"{work}/initrd.cpio", "reuse")
    need("READY true" in lines and "REUSED true" in lines and "STOPPED 0" in lines, "two processes with one number", lines)
    got = {e["message"]: (e["uid"], e.get("unit"), e["stream"]) for e in (json.loads(x[x.index("{"):]) for x in lines if '{"stream"' in x)}
    need(got == {"from the unit": (1234, "web", "system"), "from another": (1235, None, "user"), "with a descriptor": (1235, None, "user")}, "only the unit's process has its name", got)
    # One less at most: the connection of the unit's process, if zlogd has closed it.
    before, after = next(map(int, x.split()[1:]) for x in lines if x.startswith("DESCRIPTORS"))
    need(0 < after <= before, "zlogd keeps no descriptor a sender attached", (before, after))
    print("ok   the unit's last words have its name, those of the next process with its number do not")


def main(work):
    root = f"{work}/initrd"
    for x in ("dev", "proc", "disk"):
        os.makedirs(f"{root}/{x}")
    shutil.copy(f"{BIN}/zlogd-vm-init", f"{root}/init")
    shutil.copy(f"{BIN}/zlogd", f"{root}/zlogd")
    shutil.copy(f"{BIN}/zlog", f"{root}/zlog")
    names = "\n".join(["dev", "proc", "disk", "init", "zlogd", "zlog"])
    with open(f"{work}/initrd.cpio", "wb") as f:
        subprocess.run(["cpio", "-o", "-H", "newc", "-R", "0:0", "--quiet"], input=names.encode(), stdout=f, cwd=root, check=True)
    if REUSE:
        return reuse(work)
    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        for line in pool.map(lambda i: one(i, work), range(CUTS)):
            print(line, flush=True)
    print(f"{CUTS} power cuts survived")


with tempfile.TemporaryDirectory(prefix="zlogd-vm-") as tmp:
    main(tmp)
