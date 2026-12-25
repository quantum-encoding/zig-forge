#!/usr/bin/env python3
"""Boot real Linux guests in zvmm and check what they and the host see.

    tools/guest.sh ~/guest                         # once: a guest from this Debian's packages
    python3 -I tools/check_linux.py ZVMM GUEST [NAME...]

Needs /dev/kvm, and iasl for `acpi`. The net scenarios need tools/tap.sh to have been run; `confined` uses sudo to
list descriptors. Scenarios run side by side, as many as fit the machine.
"""
import base64, concurrent.futures, hashlib, os, pathlib, pty, re, select, socket, subprocess, sys, tempfile, time

zvmm, guest = sys.argv[1], pathlib.Path(sys.argv[2])
work = pathlib.Path(tempfile.mkdtemp(prefix="zvmm-check-"))
KERNEL = ["--kernel", str(guest / "kernel")]
BOOT = KERNEL + ["--initrd", str(guest / "initrd")]
QUIET = "console=ttyS0 quiet "


def run(args, cmdline, limit=40, program=None):
    r = subprocess.run([program or zvmm, "run", *args, "--cmdline", cmdline], stdin=subprocess.DEVNULL,
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=limit)
    return r.returncode, r.stdout.decode(errors="replace")


def good(out, *names):
    """Every named check ran and every check that ran is ok."""
    seen = dict(re.findall(r"check ([\w-]+): (.*?)\r*\n", out))
    bad = [f"{k}: {v}" for k, v in seen.items() if v != "ok" and k != "date"]
    missing = [n for n in names if n not in seen]
    assert not bad and not missing, f"bad {bad}, missing {missing}\n{out[-1500:]}"
    return seen


def image(name, mib, data=None):
    p = work / name
    with open(p, "wb") as f:
        f.truncate(mib << 20)
        if data:
            f.write(data)
    return p


def basic():
    code, out = run(BOOT, QUIET + "check=cpus,date,rng cpus=1")
    seen = good(out, "cpus", "rng", "rng-driver", "rng-differs")
    assert code == 0 and abs(int(seen["date"]) - time.time()) < 30, (code, seen)


def smp(n=4):
    code, out = run(BOOT + ["--cpus", str(n), "--memory", "1024"], QUIET + f"check=cpus cpus={n}")
    good(out, "cpus")
    assert code == 0


def smp_many():
    smp(16)


def disk(extra=(), cmdline=""):
    p = image(f"disk{len(extra)}{len(cmdline)}.img", 64)
    code, out = run(BOOT + ["--disk", str(p), *extra], QUIET + cmdline + f"check=disk sectors={64 << 11}")
    good(out, "size", "readback")
    data = p.read_bytes()
    written = re.search(r"written ([0-9a-f]{64})", out).group(1)
    assert hashlib.sha256(data[3 << 20:27 << 20]).hexdigest() == written, "the host sees other data"
    assert not any(data[:3 << 20]) and not any(data[27 << 20:]), "written outside"
    assert p.name in out and code == 0


def disk_smp():
    disk(("--cpus", "4"))


def disk_intx():
    disk((), "pci=nomsi ")


def disk_pic():
    disk((), "noapic nolapic pci=nomsi ")


def readonly():
    a, content = image("a.img", 8), os.urandom(1 << 20)
    b = image("b.img", 8, content)
    before = hashlib.sha256(b.read_bytes()).hexdigest()
    code, out = run(BOOT + ["--disk", str(a), "--disk", f"{b},ro"], QUIET + "check=readonly")
    good(out, "ro")
    assert f"vdb {before}" in out and code == 0, out[-500:]
    assert hashlib.sha256(b.read_bytes()).hexdigest() == before


def filesystem():
    p = image("fs.img", 64)
    subprocess.run(["/sbin/mkfs.ext4", "-q", str(p)], check=True)
    code, out = run(BOOT + ["--disk", str(p)], QUIET + "check=fs")
    good(out, "fs")
    r = subprocess.run(["/sbin/e2fsck", "-fn", str(p)], capture_output=True, text=True)
    assert r.returncode == 0 and code == 0, r.stdout


def memory_high():
    code, out = run(BOOT + ["--memory", "6144"], QUIET + "check=meminfo")
    assert code == 0
    kib = int(re.search(r"MemTotal: +(\d+)", out).group(1))
    assert 5.7 * 2**20 < kib < 6 * 2**20, kib


def hvc():
    code, out = run(BOOT, QUIET + "check=hvc")
    good(out, "hvc")
    assert code == 0


def terminal(args, cmdline, expect=0, send=b""):
    pid, fd = pty.fork()
    if pid == 0:
        os.execv(zvmm, [zvmm, "run", *BOOT, *args, "--cmdline", cmdline])
    out, sent, end = b"", False, time.time() + 40
    while time.time() < end:
        if select.select([fd], [], [], 1)[0]:
            try:
                piece = os.read(fd, 4096)
            except OSError:
                break
            if not piece:
                break
            out += piece
        if b"ready" in out and not sent:
            time.sleep(0.3)
            os.write(fd, send)
            sent = True
    else:
        os.kill(pid, 9)
    status = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
    assert status == expect, (status, out[-800:])
    return out.decode(errors="replace")


def typing():
    good(terminal([], QUIET + "check=type type=hello", send=b"hello\r"), "typed")


def typing_virtio():
    good(terminal(["--input", "virtio"], QUIET + "check=hvctype type=hello", send=b"hello\r"), "typed")


def quit_key():
    terminal([], QUIET + "check=type type=x", send=b"\x01x")


def reboot():
    code, _ = run(BOOT, QUIET + "check=reboot")
    assert code == 10, code


def crash():
    code, _ = run(BOOT, QUIET + "check=crash panic=-1 reboot=t")
    assert code in (10, 11), code


def net():
    data = os.urandom(3 << 20)
    d = work / "www"
    d.mkdir()
    (d / "data").write_bytes(data)
    server = subprocess.Popen([sys.executable, "-I", "-m", "http.server", "8077", "--bind", "10.77.0.1", "-d", str(d)],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(50):
            try:
                socket.create_connection(("10.77.0.1", 8077), 1).close()
                break
            except OSError:
                time.sleep(0.1)
        mac = "02:00:5e:10:20:30"
        code, out = run(BOOT + ["--tap", f"zvmm0,{mac}", "--cpus", "2"], QUIET + f"check=net mac={mac}")
    finally:
        server.kill()
        server.wait()
    good(out, "mac", "ping")
    assert hashlib.sha256(data).hexdigest() in out and code == 0, out[-800:]


def pvh():
    code, out = run(["--kernel", str(guest / "vmlinux"), "--initrd", str(guest / "initrd"), "--cpus", "2"],
                    QUIET + "check=cpus,rng cpus=2")
    good(out, "cpus", "rng")
    assert code == 0


def acpi():
    """iasl reads the tables, and its source of the DSDT compiles again without a remark."""
    code, out = run(BOOT, QUIET + "check=acpi")
    assert code == 0
    d = work / "acpi"
    d.mkdir()
    for name in ("DSDT", "FACP", "APIC"):
        text = re.search(rf"begin {name}\r*\n(.*?)end {name}\r*\n(.*)", out, re.S)
        (d / f"{name}.dat").write_bytes(base64.b64decode(text.group(1)))
        r = subprocess.run(["iasl", "-d", f"{name}.dat"], cwd=d, capture_output=True, text=True)
        said = r.stdout + r.stderr + (d / f"{name}.dsl").read_text()
        assert r.returncode == 0 and not re.search(r"(?i)error|warning|invalid|incorrect", said), said
    # ACPICA's own words: "ACPI Error:", "ACPI BIOS Error (bug):", "ACPI Warning:", "ACPI Exception:".
    assert not re.search(r"ACPI[\w ]* (Error|Warning|Exception)", text.group(2)), text.group(2)
    r = subprocess.run(["iasl", "DSDT.dsl"], cwd=d, capture_output=True, text=True)
    assert "0 Errors, 0 Warnings, 0 Remarks" in r.stdout + r.stderr, r.stdout + r.stderr


def confined():
    """What a running machine still holds, as the kernel tells it."""
    p = subprocess.Popen([zvmm, "run", *BOOT, "--cpus", "2", "--disk", str(image("c.img", 8)), "--cmdline", QUIET + "check=type type=x"],
                         stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        while b"ready" not in p.stdout.readline():
            assert p.poll() is None
        tasks = list(pathlib.Path(f"/proc/{p.pid}/task").iterdir())
        assert len(tasks) == 3, tasks
        for t in tasks:
            status = dict(l.split(":\t", 1) for l in (t / "status").read_text().splitlines() if ":\t" in l)
            got = {k: status[k].strip() for k in ("CapInh", "CapPrm", "CapEff", "NoNewPrivs", "Seccomp")}
            assert got == dict(CapInh="0" * 16, CapPrm="0" * 16, CapEff="0" * 16, NoNewPrivs="1", Seccomp="2"), got
        try:
            os.listdir(f"/proc/{p.pid}/fd")
            assert False, "another process of the user may look into it"
        except PermissionError:
            pass
        held = subprocess.run(["sudo", "-n", "find", f"/proc/{p.pid}/fd", "-type", "l", "-printf", "%l\\n"],
                              capture_output=True, text=True, check=True).stdout.split("\n")
        held = sorted(re.sub(r"pipe:.*", "pipe", h) for h in held if h)
        want = sorted(["pipe", "pipe", "/dev/null", str(work / "c.img"), "anon_inode:kvm-vm", "anon_inode:kvm-vcpu:0",
                       "anon_inode:kvm-vcpu:1", "anon_inode:[eventfd]"])
        assert held == want, held
    finally:
        p.kill()
        p.wait()


ALL = dict(confined=confined, pvh=pvh, acpi=acpi, basic=basic, smp=smp, smp_many=smp_many, disk=disk, disk_smp=disk_smp, disk_intx=disk_intx,
           disk_pic=disk_pic, readonly=readonly, filesystem=filesystem, memory_high=memory_high, hvc=hvc,
           typing=typing, typing_virtio=typing_virtio, quit_key=quit_key, reboot=reboot, crash=crash, net=net)


def attempt(name):
    t = time.time()
    try:
        ALL[name]()
        return name, None, time.time() - t
    except Exception as e:
        return name, f"{type(e).__name__}: {e}", time.time() - t


names = sys.argv[3:] or list(ALL)
failed = 0
with concurrent.futures.ThreadPoolExecutor(max(1, (os.cpu_count() or 2) - 1)) as pool:
    for name, trouble, took in pool.map(attempt, names):
        print(f"{'FAIL' if trouble else 'ok  '} {name} {took:.1f} s" + (f"\n{trouble}" if trouble else ""), flush=True)
        failed += trouble is not None
subprocess.run(["rm", "-r", str(work)])
print(f"{len(names) - failed} of {len(names)} scenarios pass")
sys.exit(failed != 0)
