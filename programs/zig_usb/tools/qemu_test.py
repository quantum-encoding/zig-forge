#!/usr/bin/env python3
"""Run the bare-metal images against QEMU's xHCI controllers and USB devices.

    zig build qemu                       # builds the images, then runs this
    python3 -I tools/qemu_test.py zig-out/image [x86_64|aarch64 ...]

QEMU's devices are the peer: input goes in through QMP (input-send-event), devices are plugged
and pulled with device_add and device_del, disks are files whose contents are checked before and
after. Only emulated devices are used; no usb-host, nothing of the machine's own. Prints one line
per check and exits 1 if any failed.
"""
import concurrent.futures, errno, hashlib, json, os, random, socket, subprocess, sys, tempfile, threading, time

STEP_TIMEOUT = 60  # a loaded machine under TCG is slow; a passing step takes well under a second
MACHINES = {
    "x86_64": ["qemu-system-x86_64", "-M", "q35", "-cpu", "max"],
    "aarch64": ["qemu-system-aarch64", "-M", "virt", "-cpu", "cortex-a72"],
}
WINDOW = 192 * 1024


class Failed(Exception):
    pass


class Machine:
    def __init__(self, images, arch, work, args, image=""):
        self.lines, self.cond, self.at = [], threading.Condition(), 0
        path = os.path.join(work, "qmp")
        self.proc = subprocess.Popen(
            MACHINES[arch] + ["-accel", "tcg", "-m", "256", "-display", "none", "-nodefaults", "-no-reboot", "-kernel", "%s/usb-%s%s.elf" % (images, arch, image),
             "-serial", "stdio", "-qmp", "unix:%s,server=on,wait=off" % path] + args,
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        threading.Thread(target=self.reader, daemon=True).start()
        end = time.time() + STEP_TIMEOUT
        while True:
            self.sock = socket.socket(socket.AF_UNIX)
            try:
                self.sock.connect(path)
                break
            except OSError:
                if time.time() > end or self.proc.poll() is not None:
                    raise Failed("QEMU did not start: " + "\n".join(self.lines))
                time.sleep(0.05)
        self.qmp = self.sock.makefile("rw")
        self.qmp.readline()
        self.command("qmp_capabilities")

    def reader(self):
        for raw in self.proc.stdout:
            with self.cond:
                self.lines.append(raw.decode("ascii", "replace").strip())
                self.cond.notify_all()

    def command(self, name, **args):
        self.qmp.write(json.dumps({"execute": name, "arguments": args}) + "\n")
        self.qmp.flush()
        while True:
            reply = json.loads(self.qmp.readline())
            if "return" in reply:
                return reply["return"]
            if "error" in reply:
                raise Failed("%s: %s" % (name, reply["error"]["desc"]))

    def expect(self, *wanted, exact=False):
        """All of `wanted` appear after the last expected line, in any order. With exact, they
        are the next lines, in order, and nothing comes between."""
        end, left, start = time.time() + STEP_TIMEOUT, list(wanted), self.at
        with self.cond:
            while True:
                while self.at < len(self.lines):
                    line = self.lines[self.at]
                    self.at += 1
                    if "PANIC" in line or line == "failed":
                        raise Failed(line)
                    if line == "idle" and "idle" not in left:
                        continue  # the image says so whenever it goes to sleep
                    if exact and line != left[0]:
                        raise Failed("expected %r, got %r" % (left[0], line))
                    if line in left:
                        left.remove(line)
                        if not left:
                            return
                if not self.cond.wait(max(0, end - time.time())):
                    raise Failed("no %r in %r" % (left, self.lines[start:]))

    def settle(self, inputs):
        """Until that many input interfaces are listening in all."""
        end = time.time() + STEP_TIMEOUT
        with self.cond:
            while sum(l.startswith("input:") for l in self.lines) < inputs:
                if not self.cond.wait(max(0, end - time.time())):
                    raise Failed("only %r" % self.lines)
            self.at = len(self.lines)

    def send(self, *events):
        self.command("input-send-event", events=list(events))

    def key(self, name, down):
        self.send({"type": "key", "data": {"down": down, "key": {"type": "qcode", "data": name}}})

    def close(self):
        try:
            self.command("quit")
        except (Failed, OSError, ValueError):
            pass
        try:
            self.proc.wait(20)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()


def disk(work, name, seed, size=1 << 20):
    data = random.Random(seed).randbytes(size)
    path = os.path.join(work, name)
    open(path, "wb").write(data)
    after = data[:-WINDOW] + bytes(b ^ 0xFF for b in data[:WINDOW])
    return path, data, after


def sha(b):
    return hashlib.sha256(b).hexdigest()


def exercised(m, n, data, after):
    m.expect("disk %d: sha256 %s" % (n, sha(data)), "disk %d: sha256 %s" % (n, sha(after)), "disk %d: done" % n)


KBD = "+ 0627:0001 port %d route %s full QEMU USB Keyboard"


def input_and_hubs(images, arch, work, controller):
    """Keyboard and mouse behind a hub, a tablet on a root port, all driven through QMP."""
    m = Machine(images, arch, work, [
        "-device", controller + ",id=x", "-device", "usb-tablet,id=tablet,bus=x.0,port=1", "-device", "usb-hub,id=hub,bus=x.0,port=2",
        "-device", "usb-hub,id=inner,bus=x.0,port=2.3", "-device", "usb-kbd,id=kbd,bus=x.0,port=2.3.1"])
    try:
        # Root ports count USB 3 ones first or last depending on the controller, so take the
        # numbers from the hub's own line.
        m.settle(2)
        hub = [l for l in m.lines if "route 0 full QEMU USB Hub" in l]
        if len(hub) != 1:
            raise Failed("hub not found: %r" % m.lines)
        port = int(hub[0].split()[3])
        text = "\n".join(m.lines)
        for line in ("route 3 full QEMU USB Hub", KBD % (port, "13"), "QEMU USB Tablet"):
            if line not in text:
                raise Failed("no %r in %s" % (line, text))
        yield "enumerated a tablet, a hub, and a keyboard on a hub on the hub"

        for name, usage in (("a", "70004"), ("z", "7001d"), ("ret", "70028"), ("f12", "70045"), ("kp_5", "7005d"), ("right", "7004f")):
            m.key(name, True)
            m.expect("key %s down" % usage, exact=True)
            m.key(name, False)
            m.expect("key %s up" % usage, exact=True)
        m.key("shift", True)
        m.key("b", True)
        m.key("ctrl_r", True)
        m.expect("key 700e1 down", "key 70005 down", "key 700e4 down", exact=False)
        for k in ("b", "shift", "ctrl_r"):
            m.key(k, False)
        m.expect("key 70005 up", "key 700e1 up", "key 700e4 up")
        yield "keys, modifiers and their releases arrive as the HID usages sent"

        # QEMU's keyboard holds 16 events and drops what comes after, so seven keys at a time.
        letters = "qwertyuiopasdfghjklzxcvbnm"
        for at in range(0, 26, 7):
            want = []
            for c in letters[at:at + 7]:
                m.key(c, True)
                m.key(c, False)
                want += ["key %x down" % (0x70004 + ord(c) - 97), "key %x up" % (0x70004 + ord(c) - 97)]
            for line in want:
                m.expect(line, exact=True)
        yield "26 keys in bursts that fill the keyboard's queue: none lost, order kept"

        m.key("caps_lock", True)
        m.key("caps_lock", False)
        m.expect("key 70039 down", "key 70039 up")
        m.key("a", True)
        m.key("a", False)
        m.expect("key 70004 down", "key 70004 up")
        yield "the keyboard keeps working after its LED was set"

        for x, y in ((0, 0), (0x7FFF, 0x7FFF), (12345, 23456)):
            m.send({"type": "abs", "data": {"axis": "x", "value": x}}, {"type": "abs", "data": {"axis": "y", "value": y}})
            m.expect("at %d,%d of 32767,32767 buttons 0 wheel 0" % (x, y))
        m.send({"type": "btn", "data": {"down": True, "button": "left"}})
        m.expect("at 12345,23456 of 32767,32767 buttons 1 wheel 0")
        m.send({"type": "btn", "data": {"down": False, "button": "left"}})
        m.expect("at 12345,23456 of 32767,32767 buttons 0 wheel 0")
        yield "tablet positions and buttons to the unit"

        # QEMU gives buttons to whichever pointing device woke last, so one at a time.
        m.command("device_del", id="tablet")
        m.expect("-")
        m.command("device_add", driver="usb-mouse", id="mouse", bus="x.0", port="2.2")
        m.settle(3)
        m.send({"type": "rel", "data": {"axis": "x", "value": 17}}, {"type": "rel", "data": {"axis": "y", "value": -9}})
        m.expect("move 17,-9 buttons 0 wheel 0")
        m.send({"type": "btn", "data": {"down": True, "button": "right"}})
        m.expect("move 0,0 buttons 2 wheel 0")
        m.send({"type": "btn", "data": {"down": False, "button": "right"}})
        m.expect("move 0,0 buttons 0 wheel 0")
        yield "a mouse plugged into the hub while running: relative motion and buttons"

        for n in range(3):
            m.key("a", True)
            m.expect("key 70004 down")
            m.command("device_del", id="kbd")
            m.expect("key 70004 up", "-", exact=True)
            m.command("device_add", driver="usb-kbd", id="kbd", bus="x.0", port="2.3.1")
            m.expect(KBD % (port, "13"))
            m.settle(4 + n)
        m.key("a", False)
        m.key("s", True)
        m.key("s", False)
        m.expect("key 70016 down", "key 70016 up")
        yield "keyboard pulled with a key held and plugged in again, three times"

        m.command("device_del", id="hub")
        m.expect("-")
        for _ in range(3):
            m.expect("-")
        m.command("device_add", driver="usb-kbd", id="kbd2", bus="x.0", port="2")
        m.settle(7)
        m.key("q", True)
        m.key("q", False)
        m.expect("key 70014 down", "key 70014 up")
        yield "a hub pulled with a hub, a mouse and a keyboard below it; its port used again"
    finally:
        m.close()


def storage(images, arch, work, controller):
    """Disks at SuperSpeed and, behind a full-speed hub, at 12 Mb/s; hot plug; write protection."""
    p1, d1, a1 = disk(work, "one", 1)
    p2, d2, a2 = disk(work, "two", 2, 512 * 1024)
    p3, d3, _ = disk(work, "three", 3, 512 * 1024)
    m = Machine(images, arch, work, [
        "-device", controller + ",id=x", "-drive", "if=none,id=one,format=raw,file=" + p1, "-device", "usb-storage,id=s1,drive=one,bus=x.0,port=1",
        "-drive", "if=none,id=two,format=raw,file=" + p2, "-drive", "if=none,id=three,format=raw,readonly=on,file=" + p3, "-device", "usb-hub,bus=x.0,port=2,id=hub"])
    try:
        m.expect("disk 0: 2048 x 512 QEMU QEMU HARDDISK")
        exercised(m, 0, d1, a1)
        if not any("route 0 super QEMU USB HARDDRIVE" in l for l in m.lines):
            raise Failed("not at SuperSpeed")
        yield "SuperSpeed disk: read, written, flushed, read back"
        m.command("device_del", id="s1")
        m.expect("disk 0 gone", "-")
        m.command("device_add", driver="usb-storage", id="s2", drive="two", bus="x.0", port="2.1")
        m.expect("disk 0: 1024 x 512 QEMU QEMU HARDDISK")
        exercised(m, 0, d2, a2)
        if not any("route 1 full QEMU USB HARDDRIVE" in l for l in m.lines):
            raise Failed("not at full speed behind the hub")
        yield "full-speed disk behind a hub, plugged in while running"
        m.command("device_del", id="s2")
        m.expect("disk 0 gone", "-")
        m.command("device_add", driver="usb-storage", id="s3", drive="three", bus="x.0", port="1")
        m.expect("disk 0: 1024 x 512 ro QEMU QEMU HARDDISK")
        m.expect("disk 0: sha256 " + sha(d3), "disk 0: done")
        yield "write-protected disk recognised and read"
    finally:
        m.close()
    for path, want in ((p1, a1), (p2, a2), (p3, d3)):
        if open(path, "rb").read() != want:
            raise Failed("%s on the host is not what the guest wrote" % path)
    yield "the image files on the host hold what the guest wrote"


def faults(images, arch, work, controller):
    """Sectors that cannot be read, and a disk pulled out while it is busy."""
    p1, d1, a1 = disk(work, "one", 4)
    p2, _, _ = disk(work, "big", 5, 64 << 20)
    rules = os.path.join(work, "rules")
    open(rules, "w").write('[inject-error]\nevent = "read_aio"\nerrno = "5"\nsector = "1000"\nonce = "off"\n')
    m = Machine(images, arch, work, [
        "-device", controller + ",id=x", "-drive", "if=none,id=one,format=raw,rerror=report,file=blkdebug:%s:%s" % (rules, p1),
        "-drive", "if=none,id=big,format=raw,file=" + p2, "-device", "usb-storage,id=s1,drive=one,bus=x.0,port=1"])
    try:
        # The host's EIO reaches the guest as sense data. The command is retried and the read
        # then fails, with the blocks before the one that is bad accounted for.
        start = 128 * ((1000 - 384) // 128)
        with m.cond:
            m.cond.wait_for(lambda: any(l.startswith("disk 0: read at block") for l in m.lines), STEP_TIMEOUT)
        how = [l for l in m.lines if l.startswith("disk 0: read at block")]
        if not how or how[0].split()[-1] not in ("medium_error", "device_error"):
            raise Failed("the bad sector went unnoticed: %r" % m.lines)
        at = int(how[0].split()[5].rstrip(":"))
        if not start <= at <= 1000 < at + 128:
            raise Failed("wrong block: " + how[0])
        m.expect(how[0])
        yield "sector 1000 cannot be read: " + how[0][8:]
        m.command("device_del", id="s1")
        m.expect("disk 0 gone", "-")
        m.command("device_add", driver="usb-storage", id="s2", drive="big", bus="x.0", port="1")
        m.expect("disk 0: 131072 x 512 QEMU QEMU HARDDISK")
        m.command("device_del", id="s2")
        m.expect("disk 0 gone")
        end = time.time() + STEP_TIMEOUT
        while not any(l.startswith("disk 0: ") and l.endswith("gone") for l in m.lines[-6:]):
            if time.time() > end:
                raise Failed("the request in flight never came back: %r" % m.lines[-6:])
            time.sleep(0.05)
        yield "pulled out in the middle of a read: the request comes back"
        m.command("device_add", driver="usb-kbd", id="kbd", bus="x.0", port="1")
        m.settle(1)
        m.key("x", True)
        m.key("x", False)
        m.expect("key 7001b down", "key 7001b up")
        yield "and the port works afterwards"
    finally:
        m.close()


def rndis(images, arch, work, controller):
    """The same card, which offers RNDIS before ECM, in the image that takes what comes first."""
    return network(images, arch, work, controller, "-rndis")


def network(images, arch, work, controller, image=""):
    """A network card whose wire ends here: the image sends every frame back."""
    here, there = os.path.join(work, "here"), os.path.join(work, "there")
    wire = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    wire.bind(here)
    wire.settimeout(STEP_TIMEOUT)
    wire.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 20)
    rng, mine, card = random.Random(6), bytes.fromhex("020000000001"), bytes.fromhex("525400123456")
    m = Machine(images, arch, work, [
        "-device", controller + ",id=x", "-device", "usb-hub,bus=x.0,port=2,id=hub",
        "-netdev", "dgram,id=n,local.type=unix,local.path=%s,remote.type=unix,remote.path=%s" % (there, here),
        "-device", "usb-net,id=c0,netdev=n,mac=52:54:00:12:34:56,bus=x.0,port=1"], image)

    def frame(n):
        # In RNDIS this card does not end a transfer that fills its last packet: the frame would wait for the next.
        if image and (44 + n) % 64 == 0:
            n += 1
        return card + mine + b"\x88\xb5" + rng.randbytes(n - 14)

    def send(f):
        """macOS says at once that the other end is full, Linux waits."""
        end = time.time() + STEP_TIMEOUT
        while True:
            try:
                wire.sendto(f, there)
                return
            except OSError as e:
                if e.errno != errno.ENOBUFS:
                    raise
            if time.time() > end:
                raise Failed("the card takes no frame; the image said %r" % m.lines[-6:])
            time.sleep(0.001)

    def back(sent, what):
        try:
            got = wire.recv(4096)
        except socket.timeout:
            raise Failed("%s: nothing came back; the image said %r" % (what, m.lines[-6:]))
        if got != mine + card + sent[12:]:
            raise Failed("%s: %d bytes came back, and not the same" % (what, len(got)))

    def drain():
        wire.settimeout(1)
        try:
            while True:
                wire.recv(4096)
        except socket.timeout:
            wire.settimeout(STEP_TIMEOUT)

    try:
        m.expect("card 0: 525400123456")
        yield "the card %s, with the address it was given" % ("speaks RNDIS" if image else "in its second configuration")
        lengths = sorted({n + d for n in range(64, 1515, 64) for d in (-1, 0, 1)} | {60, 61, 1513, 1514})
        for n in lengths:
            f = frame(n)
            send(f)
            back(f, "%d bytes" % n)
        yield "%d lengths from 60 to 1514 bytes, around every full packet: each the same when it comes back" % len(lengths)
        waiting, total = [], 0
        for i in range(3000):
            f = frame(rng.randint(60, 1514))
            send(f)
            waiting.append(f)
            total += len(f)
            if len(waiting) == 4:
                back(waiting.pop(0), "frame %d" % (i - 3))
        for f in waiting:
            back(f, "the last ones")
        yield "3000 frames (%d bytes), four on their way at a time: none lost, order kept" % total
        for n in (1519, 1536, 2047, 2048):
            send(frame(n))
            f = frame(100)
            send(f)
            back(f, "after one of %d bytes" % n)
        yield "frames longer than Ethernet's are left out, and the ones after them are whole"
        for port in ("2.1", "1", "2.1"):
            for _ in range(20):
                send(frame(1514))
            m.command("device_del", id="c0")
            m.expect("card 0 gone", "-")
            drain()
            m.command("device_add", driver="usb-net", id="c0", netdev="n", mac="52:54:00:12:34:56", bus="x.0", port=port)
            m.expect("card 0: 525400123456")
            f = frame(777)
            send(f)
            back(f, "plugged in again at port " + port)
        yield "pulled out with frames on their way and plugged in again, behind a hub too, three times"
    finally:
        m.close()
        wire.close()


def run(job):
    images, arch, scenario, controller = job
    name = "%s %s %s" % (arch, controller, scenario.__name__)
    out, ok = [], True
    with tempfile.TemporaryDirectory(prefix="zu") as work:
        try:
            for check in scenario(images, arch, work, controller):
                out.append("ok    %s: %s" % (name, check))
        except Failed as e:
            ok = False
            out.append("FAIL  %s: %s" % (name, e))
    return ok, out


def main():
    images, archs = sys.argv[1], sys.argv[2:] or list(MACHINES)
    jobs = [(images, a, s, "qemu-xhci") for a in archs for s in (input_and_hubs, storage, faults, network, rndis)]
    jobs += [(images, a, s, "nec-usb-xhci") for a in archs for s in (input_and_hubs, network, rndis)]
    passed = failed = 0
    with concurrent.futures.ThreadPoolExecutor(2) as pool:
        for ok, out in pool.map(run, jobs):
            print("\n".join(out), flush=True)
            passed += sum(l.startswith("ok") for l in out)
            failed += not ok
    print("%d checks passed, %d scenarios failed" % (passed, failed))
    sys.exit(1 if failed else 0)


main()
