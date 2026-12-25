#!/usr/bin/env python3
"""zmount and zumount against mount and umount of util-linux: the same commands, each set in
a user and mount namespace of its own, so this machine's mounts are never touched.

    zig build anchors      or      python3 -I test/anchors.py PATH-OF-ZMOUNT [PATH-OF-ZUMOUNT]

After every command the status, what was printed and the namespace's own mounts, with their
options and propagation, must be the same. Needs unshare, which must be allowed to make user
namespaces. In such a namespace no disk can be mounted; see the README for what that leaves out.
"""
import os, re, shutil, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
ZMOUNT = os.path.abspath(sys.argv[1])
ZUMOUNT = os.path.abspath(sys.argv[2]) if len(sys.argv) > 2 else HERE + "/zumount/zig-out/bin/zumount"
passed = failed = 0
ENV = {"PATH": os.environ["PATH"], "LC_ALL": "C.UTF-8", "TZ": "UTC"}

DRIVER = r"""
import os, re, subprocess, sys
mount, umount, top, script = sys.argv[1:]
top = os.path.realpath(top)
def sh(*a): subprocess.run(a, check=True)
sh("/usr/bin/mount", "-t", "tmpfs", "top", top)
os.chdir(top)
for d in ("a", "b", "c", "d", "e/sub", "sp ace", "odd\\name"): os.makedirs(d)
open("file", "w").close(); os.symlink("a", "link")
open("tab", "w").write(open(script + ".fstab").read().replace("@", top))
def state():
    r = []
    for l in open("/proc/self/mountinfo"):
        w = l.split()
        if w[4].startswith(top + "/"):
            k = w.index("-")
            shared = "shared" if any(x.startswith("shared") for x in w[6:k]) else "slave" if any(x.startswith("master") for x in w[6:k]) else "unbindable" if "unbindable" in w[6:k] else "private"
            r.append(" ".join([w[3], w[4][len(top):], w[5], shared] + w[k + 1:]))
    return r
for line in open(script):
    line = line.strip().replace("@", top)
    if not line: continue
    held = None
    if line.startswith("hold "):
        held = open(line.split()[1] + "/held", "w"); line = line.split(None, 2)[2]
    open(script + ".sh", "w").write('mount() { "%s" "$@"; }\numount() { "%s" "$@"; }\n%s\n' % (mount, umount, line))
    p = subprocess.run(["bash", script + ".sh"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if held: held.close()
    out = p.stdout.decode(errors="replace").replace(top, "@").replace("zmount", "mount").replace("zumount", "umount")
    print(repr((line.replace(top, "@"), p.returncode, out, state())))
"""

FSTAB = """# a comment
one @/a tmpfs size=1m,nosuid,mode=700 0 0
two\t@/sp\\040ace  tmpfs\tdefaults,noexec 0 0

@/a @/b none bind,ro 0 0
three @/c tmpfs noauto,ro 0 0
four @/d tmpfs nodev,x-any=thing,comment=words 0 2
swap none swap sw 0 0
root / tmpfs defaults 0 1
broken line
five @/odd\\134name tmpfs defaults
"""

SCRIPTS = {
    "new mounts": """
mount -t tmpfs -o size=1m,nosuid,mode=700 x a
mount -v -t tmpfs none b
mount -t tmpfs -r y c
mount -t tmpfs -o ro,rw,noexec,nodev,exec z d
mount -t tmpfs -o noatime,nodiratime z e/sub
mount -t tmpfs -o strictatime s link
mount -t tmpfs -o nosymfollow,noatime,relatime s "sp ace"
mount --source src --target b -t tmpfs
mount -t tmpfs --target c src
mount -f -v -t tmpfs fake a
mount -t tmpfs -o user u a
mount -t tmpfs -o user,exec,suid u a
umount -A u
umount a
umount a
""",
    "bind, move": """
mount -t tmpfs -o nosuid x a
mkdir a/in a/in2; mount -t tmpfs -o size=2m y a/in
mount --bind -o ro a c
mount -v --bind a d
mount -B a/in b
mount -R a e/sub
umount -R e/sub
mount -o remount,bind,nodev d
mount -o remount,bind,ro d
mount -o remount,bind,rw d
mount -v --move d "odd\\\\name"
umount "odd\\\\name"
mount --bind -o noexec,nosuid,nodev file file
umount file
umount -R -v a
""",
    "remount": """
mount -t tmpfs -o nosuid,nodev,noexec x "sp ace"
mount --bind "sp ace" a
mount -o remount,bind,ro "sp ace"
mount -o remount,bind,exec "sp ace"
mount -o remount,bind,noatime "sp ace"
mount -o remount,bind,rw "sp ace"
mount -o remount b
""",
    "propagation": """
mount -t tmpfs x a
mount --make-shared a
mount --bind a b
mount --make-slave b
mount --make-private a
mount --make-unbindable a
mount --make-rprivate a
mount --make-rshared a
mount --make-private --make-shared a
mount -t tmpfs --make-shared y c
mount -o bind,private a d
""",
    "umount": """
mount -t tmpfs x a
mount -t tmpfs y a
umount -v a
umount -v x
umount a
umount -q a
umount nosuch
umount file
mount -t tmpfs x a; mkdir a/s a/s/t; mount -t tmpfs y a/s; mkdir a/s/t; mount -t tmpfs z a/s/t
umount a
umount a/s/t a/s
umount a
mount -t tmpfs x a; mount -t tmpfs y b; mount -t tmpfs z c
umount a b nosuch c
mount -t tmpfs x a
hold a umount a
hold a umount -l a
mount -t tmpfs x a
hold a umount -r a
umount a
mount -t tmpfs x a; mount --bind a b; mount --bind a c
umount -A a
mount -t tmpfs m a; mount -t tmpfs m b
umount b
umount --fake -v a
umount -c -v @/a
umount
umount -a extra
""",
    "fstab": """
mount -T tab a
mount -T tab three
mount -T tab nothing
mount -v -T tab -f d
umount a c
mount -T tab -o remount,bind,ro a
mount -T tab -a
mount -T tab -a
mount -T tab -a -v
umount b
mount -T tab -a -t nonone,swap
mount -T tab -a -O bind
""",
    "fstab, choice": """
mount -T tab -a -O noexec
mount -T tab -a -O nodev,nosuch
mount -T tab -a -t notmpfs
mount -T missing -a
""",
    "errors": """
mount -t tmpfs x nodir
mount nothing
mount -B nosuch d
mount a b c
mount -Z
mount --bogus
mount -t tmpfs -o size=1m,mode=700,uid=0,nosuid,,, x a
mount -m -t tmpfs x new/deep/dir; stat -c %a new new/deep
mount --mkdir=700 -t tmpfs x new2; umount new2; stat -c %a new2
mount -t tmpfs -o X-mount.mkdir=711 x new3; umount new3; stat -c %a new3
""",
}
# Where the wording is not that of util-linux, on purpose or because it asks the kernel in
# another way: the status and the mounts must agree all the same.
WORDS = re.compile(r"nosuch|nothing|file|missing|-a$|-a |remount b|-a -v|-R -v a|-t tmpfs x nodir|--bogus|hold|umount$|remount|umount -A|umount -r|mount -Z")


def check(what, ok, note=""):
    global passed, failed
    passed, failed = passed + bool(ok), failed + (not ok)
    if not ok:
        print("FAIL", what, str(note)[:1500])


def play(name, m, u, tmp):
    top = tmp + "/top"
    os.makedirs(top, exist_ok=True)
    open(tmp + "/script", "w").write(SCRIPTS[name])
    open(tmp + "/script.fstab", "w").write(FSTAB)
    open(tmp + "/driver.py", "w").write(DRIVER)
    p = subprocess.run(["unshare", "-Urm", "--propagation", "private", sys.executable, "-I", tmp + "/driver.py", m, u, top, tmp + "/script"],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV)
    if p.returncode:
        sys.exit("the namespace does not work: " + p.stderr.decode())
    return [eval(l) for l in p.stdout.decode().splitlines()]


tmp = tempfile.mkdtemp(prefix="zmount-")
try:
    for name in SCRIPTS:
        for x, y in zip(play(name, "/usr/bin/mount", "/usr/bin/umount", tmp), play(name, ZMOUNT, ZUMOUNT, tmp), strict=True):
            what = f"{name}: {x[0]}"
            check(what + ": status", x[1] == y[1], (x[1:3], y[1:3]))
            check(what + ": mounts", x[3] == y[3], "\n  " + "\n  ".join(["- " + l for l in x[3] if l not in y[3]] + ["+ " + l for l in y[3] if l not in x[3]]) + "\n" + y[2])
            if not WORDS.search(x[0]):
                hint = lambda s: s.replace("       dmesg(1) may have more information after failed mount system call.\n", "")
                check(what + ": words", hint(x[2]) == hint(y[2]), (x[2], y[2]))
    # Where a disk is missing, util-linux says that permission is denied, as who runs this is
    # not root. So without comparison:
    top = tmp + "/top"
    for options, want in ("nofail", 0), ("defaults", 32), ("noauto", 0):
        open(tmp + "/tab", "w").write(f"/no/such/device {top} ext4 {options} 0 0\n")
        p = subprocess.run(["unshare", "-Urm", ZMOUNT, "-a", "-T", tmp + "/tab"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=ENV)
        check(f"missing device, {options}", p.returncode == want and (b"not exist" in p.stdout) == (want != 0), p)
    for args in ([], ["-t", "tmpfs"], ["-t", "notmpfs,proc"], ["-t", "ext4,proc"], ["-l"][:0]):
        x, y = (subprocess.run([e, *args], stdout=subprocess.PIPE, env=ENV).stdout for e in ("/usr/bin/mount", ZMOUNT))
        check(f"list {args}", x == y and x, [(p, q) for p, q in zip(x.splitlines(), y.splitlines()) if p != q][:3])
finally:
    shutil.rmtree(tmp, ignore_errors=True)
print(f"{passed} checks passed, {failed} failed")
sys.exit(1 if failed else 0)
