#!/usr/bin/env python3
"""The same Linux guest under zvmm and QEMU: what it sees of the devices, and how long it boots.

    python3 -I tools/compare_qemu.py ZVMM GUEST [ROUNDS]

GUEST is a directory made by tools/guest.sh, or on a Mac by tools/guest_arm64.sh. Times are wall clock from starting the monitor
to the line that the guest's init prints first, and to the monitor's end (the guest runs no
check and switches off). The monitors take turns, one guest at a time, so that they share
whatever else the machine does; run nothing beside it.
"""
import pathlib, platform, re, statistics, subprocess, sys, tempfile, time

zvmm, guest = sys.argv[1], pathlib.Path(sys.argv[2])
rounds = int(sys.argv[3]) if len(sys.argv) > 3 else 8
K, I = str(guest / "kernel"), str(guest / "initrd")
MAC = platform.system() == "Darwin"
QEMU = "qemu-system-aarch64" if MAC else "qemu-system-x86_64"
CMD = "console=ttyAMA0 quiet " if MAC else "console=ttyS0 quiet "


def commands(disk, cmdline):
    if MAC:
        return {
            "zvmm": [zvmm, "run", "--kernel", K, "--initrd", I, "--memory", "512", "--disk", str(disk), "--cmdline", cmdline],
            "qemu virt": [QEMU, "-accel", "hvf", "-cpu", "host", "-m", "512", "-nodefaults", "-no-user-config", "-display", "none",
                          "-serial", "stdio", "-no-reboot", "-M", "virt,gic-version=3", "-kernel", K, "-initrd", I, "-append", cmdline,
                          "-global", "virtio-mmio.force-legacy=false",
                          "-drive", f"file={disk},format=raw,if=none,id=d", "-object", "rng-random,id=r,filename=/dev/urandom",
                          "-device", "virtio-blk-device,drive=d", "-device", "virtio-rng-device,rng=r"],
        }
    q = ["qemu-system-x86_64", "-enable-kvm", "-cpu", "host", "-m", "512", "-nodefaults", "-no-user-config",
         "-display", "none", "-serial", "stdio", "-no-reboot", "-kernel", K, "-initrd", I, "-append", cmdline]
    dev = ["-drive", f"file={disk},format=raw,if=none,id=d", "-object", "rng-random,id=r,filename=/dev/urandom"]
    return {
        "zvmm": [zvmm, "run", "--kernel", K, "--initrd", I, "--memory", "512", "--disk", str(disk), "--cmdline", cmdline],
        "qemu pc": q + ["-M", "pc"] + dev + ["-device", "virtio-blk-pci,drive=d", "-device", "virtio-rng-pci,rng=r"],
        "qemu microvm": q + ["-M", "microvm,pcie=on,rtc=on"] + dev + ["-device", "virtio-blk-pci,drive=d", "-device", "virtio-rng-pci,rng=r"],
    }


def boot(command):
    begin = time.perf_counter()
    p = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    up, out = None, b""
    for line in p.stdout:
        out += line
        if up is None and re.match(rb"\s*up [\d.]+", line):
            up = time.perf_counter() - begin
    code = p.wait(30)
    if up is None or code != 0:
        sys.exit(f"{command[0]} ended with {code}: {out[-800:].decode(errors='replace')}")
    return up, time.perf_counter() - begin, out.decode(errors="replace")


with tempfile.TemporaryDirectory() as d:
    disk = pathlib.Path(d, "disk.img")
    with open(disk, "wb") as f:
        f.truncate(64 << 20)
    print(subprocess.run([QEMU, "--version"], capture_output=True, text=True).stdout.splitlines()[0])
    print("== what the guest sees")
    for name, c in commands(disk, CMD + "check=virtio").items():
        out = boot(c)[2]
        for l in sorted(re.findall(r"virtio-dev (.*?)\r*\n", out)):
            print(f"{name:13} {l}")
    times = {}
    for i in range(rounds + 1):
        for name, c in commands(disk, CMD).items():
            up, end, _ = boot(c)
            if i:  # the first round only fills the page cache
                times.setdefault(name, []).append((up, end))
    print(f"== seconds, median (least to most) of {rounds}")
    for name, t in times.items():
        ups, ends = zip(*t)
        f = lambda x: f"{statistics.median(x):.3f} ({min(x):.3f} to {max(x):.3f})"
        print(f"{name:13} first line of init {f(ups)}   switched off {f(ends)}")
