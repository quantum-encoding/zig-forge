#!/usr/bin/env python3
"""zpkg on a tmpfs without a free inode or block. Called by end-to-end.py, as root of a mount namespace.

    unshare -rm python3 -I tools/full-disk.py ZPKG ROOT REPO WORKDIR

ROOT is a set-up system to copy; REPO has `conf` 1.0.0 and 2.0.0: 2.0.0 changes etc/a.conf and adds etc/b.conf.
"""
import fcntl
import os
import subprocess
import sys

zpkg, source, repo, work = sys.argv[1:]
real = open("/proc/self/uid_map").read().split() == ["0", "0", "4294967295"]
owner = (1234, 4321) if real else (0, 0)
bad = 0


def check(what, ok, detail=""):
    global bad
    bad += not ok
    print(("ok    " if ok else "FAIL  ") + what + ("" if ok else f"\n      {detail}"), flush=True)


def sh(*a):
    subprocess.run(a, check=True)


def run(*a):
    p = subprocess.run([zpkg, "--root", at, "--repo", f"file://{repo}", *a], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    return p.returncode, p.stdout.decode()


def names_free(n):
    """Take every inode, and give n back."""
    os.makedirs(f"{at}/fill", exist_ok=True)
    try:
        while True:
            names_free.made += 1
            open(f"{at}/fill/{names_free.made}", "w").close()
    except OSError:
        pass
    for f in os.listdir(f"{at}/fill")[:n]:
        os.unlink(f"{at}/fill/{f}")


names_free.made = 0


def read(path):
    try:
        with open(f"{at}/{path}", "rb") as f:
            return f.read()
    except FileNotFoundError:
        return None


for n in range(1, 60):
    at = f"{work}/n{n}"
    os.mkdir(at)
    sh("mount", "-t", "tmpfs", "-o", "size=8m,nr_inodes=600", "none", at)
    sh("cp", "-a", f"{source}/.", at)
    code, out = run("install", "conf=1.0.0")
    assert code == 0, out
    names_free(n)
    code, out = run("install", "conf=2.0.0")
    if "configuration is not finished" in out:
        break
    assert code == 0 or "the disk is full" in out, out
    sh("umount", at)
else:
    sys.exit("configuration was never due")
check("a disk without inodes is called full, and the configuration due", code == 1 and "the disk is full" in out and "e2fsck" in out, out)
check("each file is whole", read("etc/a.conf") in (b"a 1\n", b"a 2, longer\n") and read("etc/b.conf") is None, (read("etc/a.conf"), read("etc/b.conf")))
code, out = run("status")
check("status says so", "configuration not finished" in out, out)
with open(f"{at}/etc/a.conf", "wb") as f:
    f.write(b"mine\n")
os.chown(f"{at}/etc/a.conf", *owner)
os.chmod(f"{at}/etc/a.conf", 0o640)
names_free(0)
code, out = run("activate")
check("what cannot be saved is not replaced", code == 1 and read("etc/a.conf") == b"mine\n", out)
code, out = run("gc")
check("gc works without a free inode", "deleted" in out and "e2fsck" in out, out)
names_free(100)
code, more = run("activate")
out += more
saved = [os.path.join(d, f) for d, _, fs in os.walk(f"{at}/var/lib/zpkg/saved") for f in fs]
check("then it is finished", read("etc/a.conf") == b"a 2, longer\n" and read("etc/b.conf") == b"b\n", out)
check("a person's version is kept, and its place is said", len(saved) == 1 and open(saved[0], "rb").read() == b"mine\n" and saved[0][len(at):] in out, (saved, out))
st = os.stat(saved[0])
check(f"with its owner {owner} and mode", (st.st_uid, st.st_gid) == owner and st.st_mode & 0o777 == 0o640, st)
check("in a folder for root only", os.stat(f"{at}/var/lib/zpkg/saved").st_mode & 0o777 == 0o700)
code, out = run("status")
check("status counts it", "1 files that people changed" in out and "not finished" not in out, out)
check("no lock file was made", not os.path.exists(f"{at}/zpkg/lock"))
with open(f"{at}/zpkg/lock", "w") as f:
    fcntl.flock(f, fcntl.LOCK_EX)
    code, out = run("gc")
    check("an older zpkg's lock counts", code == 1 and "another zpkg is running" in out, out)
fd = os.open(f"{at}/zpkg/dl", os.O_RDONLY)
fcntl.flock(fd, fcntl.LOCK_EX)
code, out = run("gc")
check("and so does this one's", code == 1 and "another zpkg is running" in out, out)
os.close(fd)
code, out = run("gc", "--no-such")
check("gc knows one option", code == 1 and "unknown option" in out, out)
code, out = run("gc", "--even-if-damaged")
check("with it nothing is warned of", code == 0 and "e2fsck" not in out, out)
code, out = run("verify")
check("all is whole", code == 0, out)
# No block left either.
with open(f"{at}/fill/blocks", "wb", 0) as f:
    try:
        while f.write(bytes(4096)):
            pass
    except OSError:
        pass
code, out = run("gc")
check("gc works without a free block", code == 0, out)
code, out = run("install", "large")
check("and an install says that the disk is full", code == 1 and "the disk is full" in out, out)
code, out = run("verify")
check("all is still whole", code == 0, out)
os.unlink(f"{at}/fill/blocks")
names_free(5)
# In this namespace only.
sh("mount", "-t", "tmpfs", "none", "/proc")
with open(f"{at}/zpkg/dl/99.zpk", "wb"):
    pass
code, out = run("gc")
check("where /proc is empty gc refuses, and names e2fsck", code == 1 and "e2fsck" in out and os.path.exists(f"{at}/zpkg/dl/99.zpk"), out)
code, out = run("gc", "--even-if-damaged")
check("unless a person insists", code == 0 and not os.path.exists(f"{at}/zpkg/dl/99.zpk"), out)
sys.exit(1 if bad else 0)
