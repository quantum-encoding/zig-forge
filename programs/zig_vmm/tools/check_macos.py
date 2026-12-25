#!/usr/bin/env python3
"""Boot a real arm64 Linux guest in zvmm on a Mac and check what it and the host see.

    tools/guest_arm64.sh DIR                        # on a Debian machine; copy DIR here
    tools/sign.sh ZVMM
    python3 -I tools/check_macos.py ZVMM DIR [NAME...]

Each run is short, with 1 or 2 processors and 512 MiB, one after another.
"""
import hashlib, os, pathlib, pty, re, select, shutil, struct, subprocess, sys, tempfile, time

zvmm, guest = os.path.abspath(sys.argv[1]), pathlib.Path(sys.argv[2])
work = pathlib.Path(tempfile.mkdtemp(prefix="zvmm-check-"))
BOOT = ["--kernel", str(guest / "kernel"), "--initrd", str(guest / "initrd")]
QUIET = "console=ttyAMA0 quiet "


def run(args, cmdline, limit=20):
    r = subprocess.run([zvmm, "run", *BOOT, *args, "--cmdline", cmdline], stdin=subprocess.DEVNULL,
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=limit)
    return r.returncode, r.stdout.decode(errors="replace")


def good(out, *names):
    """Every named check ran and every check that ran is ok."""
    seen = dict(re.findall(r"check ([\w-]+): (.*?)\r*\n", out))
    bad = [f"{k}: {v}" for k, v in seen.items() if v != "ok" and k != "date"]
    missing = [n for n in names if n not in seen]
    assert not bad and not missing, f"bad {bad}, missing {missing}\n{out[-1500:]}"
    return seen


def image(name, mib, data=b""):
    p = work / name
    with open(p, "wb") as f:
        f.truncate(mib << 20)
        f.write(data)
    return p


def basic():
    code, out = run([], QUIET + "check=cpus,date,rng cpus=1")
    seen = good(out, "cpus", "rng", "rng-driver", "rng-differs")
    assert code == 0 and abs(int(seen["date"]) - time.time()) < 30, (code, seen)


def smp():
    code, out = run(["--cpus", "2"], QUIET + "check=cpus,rng cpus=2")
    good(out, "cpus", "rng")
    assert code == 0


def disk(*extra):
    p = image(f"disk{len(extra)}.img", 64)
    code, out = run(["--disk", str(p), *extra], QUIET + f"check=disk sectors={64 << 11}")
    good(out, "size", "readback")
    data = p.read_bytes()
    written = re.search(r"written ([0-9a-f]{64})", out).group(1)
    assert hashlib.sha256(data[3 << 20:27 << 20]).hexdigest() == written, "the host sees other data"
    assert not any(data[:3 << 20]) and not any(data[27 << 20:]), "written outside"
    assert p.name in out and code == 0
    return out


def disk_smp():
    disk("--cpus", "2")


def disk_legacy():
    disk("--cpus", "2", "--virtio", "legacy", "--card", "unplugged")


def readonly():
    a, content = image("a.img", 8), os.urandom(1 << 20)
    b = image("b.img", 8, content)
    before = hashlib.sha256(b.read_bytes()).hexdigest()
    code, out = run(["--disk", str(a), "--disk", f"{b},ro"], QUIET + "check=readonly")
    good(out, "ro")
    assert f"vdb {before}" in out and code == 0, out[-500:]
    assert hashlib.sha256(b.read_bytes()).hexdigest() == before


def versions():
    """Which features the drivers and devices agree on: 32 is virtio 1."""
    for version, modern in ("1.3", True), ("legacy", False):
        code, out = run(["--virtio", version, "--card", "unplugged"], QUIET + "check=virtio")
        devices = re.findall(r"virtio-dev (0x\w+) negotiated(.*?)\r*\n", out)
        assert code == 0 and sorted(d for d, _ in devices) == ["0x0001", "0x0003", "0x0004"], out[-800:]
        assert all(("32" in f.split()) == modern for _, f in devices), devices


def hvc():
    code, out = run([], QUIET + "check=hvc")
    good(out, "hvc")
    assert code == 0


def terminal(args, cmdline, send):
    pid, fd = pty.fork()
    if pid == 0:
        os.execv(zvmm, [zvmm, "run", *BOOT, *args, "--cmdline", cmdline])
    out, sent, end = b"", False, time.time() + 20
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
    assert status == 0, (status, out[-800:])
    return out.decode(errors="replace")


def typing():
    good(terminal([], QUIET + "check=type type=hello", b"hello\r"), "typed")


def typing_virtio():
    good(terminal(["--input", "virtio"], QUIET + "check=hvctype type=hello", b"hello\r"), "typed")


def quit_key():
    terminal([], QUIET + "check=type type=x", b"\x01x")


def reboot():
    code, _ = run([], QUIET + "check=reboot")
    assert code == 10, code


def confined():
    """The files a running machine still holds, and that it may not open another."""
    extra = os.open("/etc/hosts", os.O_RDONLY)  # one that it does not need
    p = subprocess.Popen([zvmm, "run", *BOOT, "--disk", str(image("c.img", 8)), "--cmdline", QUIET + "check=type type=x"],
                         stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, pass_fds=[extra])
    try:
        while b"ready" not in p.stdout.readline():
            assert p.poll() is None
        said = subprocess.run(["/usr/sbin/lsof", "-n", "-P", "-a", "-p", str(p.pid), "-d", "0-999", "-F", "ftn"],
                              capture_output=True, text=True).stdout
        held = [(kind, os.path.basename(name)) for kind, name in re.findall(r"f\d+\nt(\w+)\nn(.*)", said) if kind != "PIPE"]
        assert held == [("CHR", "null"), ("REG", "c.img")], said
        import ctypes
        check = ctypes.CDLL("/usr/lib/libSystem.B.dylib").sandbox_check
        for operation in (b"file-read-data", b"file-write-data", b"network-outbound", b"process-fork", b"mach-lookup"):
            assert check(p.pid, operation, 0) == 1, f"{operation} is allowed"
    finally:
        p.kill()
        p.wait()


def hostile_image(seed, rounds):
    """tools/hostile_arm64.S as an Image: the code section of the object file, which has nothing to relocate."""
    o = work / "hostile.o"
    subprocess.run(["clang", "-target", "arm64-apple-macos", "-c", pathlib.Path(__file__).resolve().parent / "hostile_arm64.S", "-o", o], check=True)
    b = o.read_bytes()
    size, at, _, _, relocations = struct.unpack_from("<QIIII", b, 32 + 72 + 40)
    assert b[32 + 72:].startswith(b"__text\0") and relocations == 0
    code = bytearray(b[at:at + size])
    code[64:80] = struct.pack("<QQ", seed, rounds)
    p = work / f"hostile{seed}"
    p.write_bytes(code)
    return p


def hostile():
    """The machine stays whole, whatever the guest does; 1 of 4 runs has two disks."""
    for seed in range(1, 9):
        disks = [x for n in range(1 + (seed % 4 == 0)) for x in ("--disk", str(image(f"h{n}.img", 1)))]
        extra = ["--virtio", "legacy"] if seed % 4 == 1 else []
        r = subprocess.run([zvmm, "run", "--kernel", str(hostile_image(seed, 100000)), "--memory", "64", *disks, *extra],
                           stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
        assert r.returncode == 0 and r.stdout.endswith(b"K") and not r.stderr, (seed, r.returncode, r.stdout[-50:], r.stderr)


ALL = dict(hostile=hostile, basic=basic, smp=smp, disk=disk, disk_smp=disk_smp, disk_legacy=disk_legacy, readonly=readonly, versions=versions,
           hvc=hvc, typing=typing, typing_virtio=typing_virtio, quit_key=quit_key, reboot=reboot, confined=confined)
names = sys.argv[3:] or list(ALL)
failed = 0
for name in names:
    t, trouble = time.time(), None
    try:
        ALL[name]()
    except Exception as e:
        trouble = f"{type(e).__name__}: {e}"
        failed += 1
    print(f"{'FAIL' if trouble else 'ok  '} {name} {time.time() - t:.1f} s" + (f"\n{trouble}" if trouble else ""), flush=True)
shutil.rmtree(work)
print(f"{len(names) - failed} of {len(names)} scenarios pass")
sys.exit(failed != 0)
