#!/usr/bin/env python3
"""Boot Zigix in zvmm to its login prompt and count what its own start-up tests say.

    python3 -I tools/check_zigix.py ZVMM KERNEL DISK

KERNEL is zigix_dev/zig-out/bin/zigix, DISK an image from zigix_dev/make_ext2_img.py. Each run
gets a copy of the disk and a network card (tools/tap.sh makes zvmm0 and zvmm1): without one the
kernel does not poll its loopback, and its poll test fails, under QEMU as well. Nothing is sent
to the guest from outside.
"""
import argparse, concurrent.futures, os, re, select, shutil, signal, subprocess, sys, tempfile, time

a = argparse.ArgumentParser()
a.add_argument("zvmm"); a.add_argument("kernel"); a.add_argument("disk")
a.add_argument("--limit", type=float, default=50)
a = a.parse_args()


def boot(cpus):
    with tempfile.TemporaryDirectory(prefix="zigix-") as d:
        disk = f"{d}/disk.img"
        subprocess.run(["cp", "--sparse=always", a.disk, disk], check=True)
        command = [a.zvmm, "run", "--protocol", "zigix", "--kernel", a.kernel, "--memory", "1024", "--cpus", str(cpus), "--disk", disk,
                   "--tap", f"zvmm{cpus - 1}"]
        begin = time.monotonic()
        p = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        out = b""
        while time.monotonic() - begin < a.limit and b"\nlogin: " not in out.replace(b"\r", b""):
            if select.select([p.stdout], [], [], 0.2)[0]:
                piece = os.read(p.stdout.fileno(), 65536)
                if not piece:
                    break
                out += piece
        took = time.monotonic() - begin
        early = p.poll()
        if early is None:
            p.stdin.write(b"\x01x"); p.stdin.flush()
            try:
                p.wait(5)
            except subprocess.TimeoutExpired:
                p.kill(); p.wait()
        text = out.decode("utf-8", "replace").replace("\r", "")
        wrong = []
        if "\nlogin: " not in text:
            wrong.append("no login prompt; the end: " + text[-300:])
        if p.returncode != 0:
            wrong.append(f"zvmm ended with {p.returncode}")
        results = re.findall(r"\[([\w-]+)\] Results: (\d+)/(\d+) passed", text)
        wrong += [f"{n}: {x} of {y}" for n, x, y in results if x != y]
        wrong += re.findall(r".*(?:PANIC|\bFAIL\b).*", text)[:5]
        if "RX buffers posted" not in text:
            wrong.append("no network card")
        # The journal is replayed first: the guest was cut off, not shut down.
        subprocess.run(["/sbin/e2fsck", "-fy", disk], capture_output=True)
        if subprocess.run(["/sbin/e2fsck", "-fn", disk], capture_output=True).returncode:
            wrong.append("the disk cannot be repaired")
        return cpus, wrong, results, took


bad = 0
with concurrent.futures.ThreadPoolExecutor(2) as pool:
    for cpus, wrong, results, took in pool.map(boot, (1, 2)):
        bad += bool(wrong)
        print(f"{'FAIL' if wrong else 'ok  '} zigix with {cpus} CPU(s): login prompt in {took:.1f} s;",
              ", ".join(f"{n} {x}/{y}" for n, x, y in results))
        for w in wrong:
            print("     " + w)
sys.exit(bool(bad))
