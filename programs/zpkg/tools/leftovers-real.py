#!/usr/bin/env python3
"""The zpkg program on a real, small ext4, killed at random system calls, with real power cuts and a real full disk.

    sudo unshare -m python3 -I tools/leftovers-real.py BIN WORKDIR SECONDS [SEED [OLDBIN]]

Linux only, as root, in a mount namespace of its own. The kernel's word is a file of procfs that says "checked"
(the name of a process, bound to where zpkg looks), so the program runs as it is. Before each command `may_go` says from
the raw files what may be deleted: DECISIONS.md section 6 once more, sharing nothing with zpkg. A power cut is the
image as the disk has it, without what the page cache still held. With OLDBIN, an older zpkg does some of the commands.
Needs strace, dmsetup and e2fsprogs.
"""
import hashlib, json, os, random, re, shutil, struct, subprocess, sys, time

BIN, WORK, SECONDS = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2]), int(sys.argv[3])
SEED = int(sys.argv[4]) if len(sys.argv) > 4 else 1
OLD = os.path.abspath(sys.argv[5]) if len(sys.argv) > 5 else None
R = random.Random(SEED)
TAG = f"zpkg{os.getpid()}"
IMG, MNT, REPO = f"{WORK}/disk.img", f"{WORK}/mnt", f"{WORK}/repo"
CALLS = "mkdirat,unlinkat,fsync,symlinkat,pwrite64,pwritev,openat,fchmod,rmdir,mkdir,unlink,symlink"
tally = dict.fromkeys("runs killed cuts full freed exact stayed old".split(), 0)


def sh(*a, ok=True):
    p = subprocess.run(a, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if ok and p.returncode:
        sys.exit(f"{a}: {p.stdout.decode(errors='replace')}")
    return p.stdout.decode(errors="replace").strip()


class Disk:
    def mount(self):
        self.loop = sh("losetup", "--find", "--show", IMG)
        n = int(sh("blockdev", "--getsz", self.loop))
        sh("dmsetup", "create", TAG, "--table", f"0 {n} linear {self.loop} 0")
        sh("mount", f"/dev/mapper/{TAG}", MNT)
        d = os.stat(MNT).st_dev
        word = f"/proc/fs/ext4/{os.major(d)}:{os.minor(d)}"
        os.makedirs(word, exist_ok=True)
        if not os.path.exists(word + "/maps"):
            open(word + "/maps", "w").close()
            sh("mount", "--bind", f"/proc/{HOLDER.pid}/comm", word + "/maps")

    def unmount(self):
        sh("umount", MNT)
        sh("dmsetup", "remove", "--retry", TAG)
        sh("losetup", "-d", self.loop)

    def cut(self):
        sh("dmsetup", "suspend", "--noflush", "--nolockfs", TAG)
        shutil.copyfile(IMG, IMG + ".cut")
        sh("dmsetup", "resume", TAG)
        self.unmount()
        os.replace(IMG + ".cut", IMG)
        self.mount()


def number(s):
    return int(s) if re.fullmatch(r"[1-9][0-9]*", s) and int(s) < 1 << 64 else None


def state():
    best, fine = None, 0
    for i in "01":
        try:
            b = open(f"{MNT}/zpkg/state.{i}", "rb").read()
        except OSError:
            continue
        if len(b) != 4096 or b[:8] != b"ZPKGSLOT":
            continue
        seq, n = struct.unpack("<QQ", b[8:24])
        if hashlib.sha256(b[:24] + b[56:56 + n]).digest() == b[24:56]:
            fine += 1
            if best is None or seq > best[0]:
                best = seq, b[56:56 + n]
    p = best[1]
    q = lambda o: struct.unpack("<Q", p[o:o + 8])[0]
    h = int.from_bytes(p[3:8], "little")
    return dict(highest=h if h < 1 << 39 and fine == 2 else 0, trial=p[1], target=q(8), good=q(250), booted=q(492), failed=q(500), config=q(508), plan=q(516))


def database(n):
    try:
        o = json.loads(open(f"{MNT}/zpkg/gen/{n}/db.json", "rb").read())
    except (OSError, ValueError):
        return None
    return o


def may_go(old=False):
    s = state()
    if s["trial"]:
        return set()
    top, broken, used = max(s[k] for k in ("target", "good", "booted", "failed", "config")), [], set()
    link = f"{MNT}/run/zpkg/current"
    runs = os.readlink(link).split("/")[3] if os.path.islink(link) else ""
    go = set()
    if old:
        s["highest"] = 0
    top = max(top, s["highest"])
    for name in os.listdir(f"{MNT}/zpkg/gen"):
        n = number(name)
        if n is None:
            return set()
        if not old and not os.listdir(f"{MNT}/zpkg/gen/{n}"):
            go.add(f"gen/{n}")
            continue
        db = database(n)
        if db is None:
            broken.append(n)
            continue
        if db["format"] != 1 or db["number"] != n:
            return set()
        if s["highest"] and n > s["highest"] and name != runs:
            go.add(f"gen/{n}")
            continue
        for p in db["packages"]:
            if not os.path.isdir(f"{MNT}/zpkg/store/{p['store']}"):
                return set()
            used.add(p["store"])
        top = max(top, n)
    if any(n <= top for n in broken):
        return set()
    go |= {f"gen/{n}" for n in broken}
    go |= {f"dl/{x}" for x in os.listdir(f"{MNT}/zpkg/dl") if x.endswith(".zpk") and number(x[:-4])}
    go |= {f"store/{x}" for x in os.listdir(f"{MNT}/zpkg/store") if x not in used and number(x.split("-")[0])}
    return go


def digest(path):
    h = hashlib.sha256()
    if os.path.islink(path):
        h.update(os.readlink(path).encode())
    elif os.path.isdir(path):
        for x in sorted(os.listdir(path)):
            h.update(x.encode() + b"\0" + digest(f"{path}/{x}"))
    else:
        h.update(open(path, "rb").read())
    return h.digest()


def tops():
    return {f"{d}/{x}": (os.lstat(f"{MNT}/zpkg/{d}/{x}").st_ctime_ns, digest(f"{MNT}/zpkg/{d}/{x}")) for d in ("dl", "gen", "store") for x in os.listdir(f"{MNT}/zpkg/{d}")}


def wrong(*what):
    print("WRONG", f"seed {SEED}", *what, state(), sorted(tops()), flush=True)
    disk.unmount()
    sys.exit(1)


def setup():
    tool = lambda *a: sh(f"{BIN}/zpkg-repo", *a)
    os.makedirs(f"{WORK}/keys")
    os.makedirs(f"{WORK}/pkg")
    for k in ("root", "targets", "snapshot", "timestamp"):
        tool("keygen", f"{WORK}/keys/{k}.key")
    with open(f"{WORK}/keys/THROWAWAY", "w"):
        pass
    sh(sys.executable, "-I", os.path.join(os.path.dirname(os.path.abspath(__file__)), "throwaway-root.py"), f"{BIN}/zpkg-repo", REPO, f"{WORK}/keys", "--", "--name", "test")
    packs = []
    for name, size in ("small", 3000), ("large", 700_000), ("many", 200):
        for v in range(1, 7):
            src = f"{WORK}/src/{name}-{v}"
            os.makedirs(f"{src}/etc")
            os.makedirs(f"{src}/share/{name}")
            for i in range(60 if name == "many" else 2):
                with open(f"{src}/share/{name}/{i}", "wb") as f:
                    f.write(R.randbytes(size))
            with open(f"{src}/etc/{name}.conf", "w") as f:
                f.write(f"{name} {v}\n" * 50)
            tool("pack", src, f"{WORK}/pkg", "--name", name, "--version", f"{v}.0.0", "--arch", "any")
            packs.append(f"{WORK}/pkg/{name}-{v}.0.0-any.zpk")
    tool("publish", REPO, "--keys", f"{WORK}/keys", *packs)


def life(first):
    global disk
    with open(IMG, "wb") as f:
        f.truncate(R.choice((5, 6, 8, 12)) << 20)
    sh("mkfs.ext4", "-q", "-F", "-m", "0", "-N", "3000", IMG)
    disk.mount()
    sh(f"{BIN}/zpkg", "--root", MNT, "init", f"{REPO}/metadata/1.root.json")
    os.makedirs(f"{MNT}/etc", exist_ok=True)
    sh("sync", "-f", MNT)
    for _ in range(25):
        op = R.choice(["install"] * 6 + ["upgrade"] * 3 + ["remove"] * 2 + ["rollback", "gc"])
        name = R.choice(("small", "large", "many"))
        args = {"install": [f"{name}={R.randint(1, 6)}.0.0"], "remove": [name]}.get(op, [])
        go, before = may_go() if op in ("install", "upgrade") else set(), tops()
        s = state()
        # One that knows nothing of the highest number.
        older = OLD and R.random() < 0.3
        if older and op in ("install", "upgrade"):
            go |= may_go(old=True)
        command = [f"{OLD if older else BIN}/zpkg", "--root", MNT, "--repo", f"file://{REPO}", op, *args]
        kill = R.random() < 0.6
        if kill:
            command = ["strace", "-f", "-qq", "-o", "/dev/null", "-e", f"inject={CALLS}:signal=KILL:when={R.randint(1, R.choice((30, 150, 600)))}", *command]
        p = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        out = p.stdout.decode(errors="replace")
        killed = p.returncode not in (0, 1)
        tally["runs"] += 1
        tally["killed"] += killed
        full = "the disk is full" in out
        tally["full"] += full
        tally["old"] += bool(older)
        after, then = tops(), state()
        if full and not killed and not older and op != "gc" and (s["target"], s["plan"]) == (then["target"], then["plan"]) and set(after) - set(before):
            wrong(op, args, "left on a full disk:", set(after) - set(before), out)
        if op != "gc":
            for k, v in before.items():
                if k not in go and after.get(k) != v:
                    wrong(op, args, k, "was not to go:", out)
            gone = [k for k in go if after.get(k, (0,))[0] != before[k][0]]
            tally["freed"] += len(gone)
            if not killed and not older and "stay" in out and go:
                wrong(op, args, "stayed:", out)
            if not killed and not older and len(gone) != len(go):
                wrong(op, args, "should have gone:", go, out)
            tally["exact"] += bool(go) and not killed
        tally["stayed"] += "stay" in out
        known = ("the disk is full", "is not installed", "nothing to do", "no such generation", "no version of", "generation ", "deleted", "is needed by")
        if not killed and not any(k in out for k in known):
            wrong(op, args, "said:", p.returncode, out)
        if killed and R.random() < 0.5 or R.random() < 0.05:
            # Committed generations and their packages are flushed; what a killed command left need not be.
            old = [n for n in map(number, os.listdir(f"{MNT}/zpkg/gen")) if n and n <= s["target"] and database(n)]
            keep = {f"gen/{n}" for n in old} | {f"store/{p['store']}" for n in old for p in database(n)["packages"]}
            safe = {} if op == "gc" else {k: v[1] for k, v in before.items() if k in keep}
            disk.cut()
            tally["cuts"] += 1
            now = tops()
            for k, v in safe.items():
                if k not in now or now[k][1] != v:
                    wrong("after a power cut:", op, args, k)
        sh(f"{BIN}/zpkg", "--root", MNT, "activate", ok=False)
        v = subprocess.run([f"{BIN}/zpkg", "--root", MNT, "verify"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if v.returncode:
            wrong(op, args, "verify:", v.stdout.decode(errors="replace"), out)
        if full and R.random() < 0.7:
            q = subprocess.run([f"{BIN}/zpkg", "--root", MNT, "gc"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            if q.returncode and b"still full" not in q.stdout:
                wrong("gc after a full disk:", q.stdout)
    disk.unmount()
    e = subprocess.run(["e2fsck", "-fn", IMG], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if e.returncode:
        sys.exit("e2fsck: " + e.stdout.decode(errors="replace"))


HOLDER = subprocess.Popen([sys.executable, "-c", "open('/proc/self/comm','w').write('checked'); print(flush=True); import time; time.sleep(1e6)"], stdout=subprocess.PIPE)
HOLDER.stdout.readline()
disk = Disk()
try:
    os.makedirs(MNT)
    sh("mount", "-t", "tmpfs", "none", "/proc/fs/ext4")
    setup()
    end, n = time.time() + SECONDS, 0
    while time.time() < end:
        life(n == 0)
        n += 1
    print(f"{n} lives, seed {SEED}, clean: {tally}")
finally:
    HOLDER.kill()
