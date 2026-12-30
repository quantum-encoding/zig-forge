#!/usr/bin/env python3
"""The commands, on a real filesystem, over real HTTP, judged by other programs.

    python3 -I tools/end-to-end.py WORKDIR OPENSSL [GNU_TAR]

Makes a repository with throwaway keys in WORKDIR (a new directory), serves it on 127.0.0.1, and
installs from it into WORKDIR/root. OpenSSL verifies every signature zpkg-repo makes, over
canonical JSON by CPython; GNU tar reads the packages and writes them again. Build first with
`zig build`. Prints one line for each check; exit 1 if any fails.
"""
import calendar
import functools
import hashlib
import http.server
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.join(HERE, "zig-out", "bin")
work, openssl = os.path.abspath(sys.argv[1]), sys.argv[2]
gnu_tar = sys.argv[3] if len(sys.argv) > 3 else None
passed = failed = 0


def check(what, ok, detail=""):
    global passed, failed
    if ok:
        passed += 1
    else:
        failed += 1
    print(("ok    " if ok else "FAIL  ") + what + ("" if ok else f"\n      {detail}"))


def run(*args):
    p = subprocess.run([str(a) for a in args], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60)
    return p.returncode, p.stdout.decode()


def repo_tool(*args):
    code, out = run(os.path.join(BIN, "zpkg-repo"), *args)
    if code != 0:
        sys.exit(f"zpkg-repo {args}: {out}")


def make_root(*args):
    for d in args[1:]:
        if d == "--":
            break
        with open(f"{d}/THROWAWAY", "w"):
            pass
    code, out = run(sys.executable, "-I", f"{HERE}/tools/throwaway-root.py", f"{BIN}/zpkg-repo", *args)
    if code != 0:
        sys.exit(out)


def shown(*args):
    """What a signer is shown, and the --yes that goes with it."""
    code, out = run(f"{BIN}/zpkg-repo", *args)
    digest = re.search(r"--yes ([0-9a-f]{64})", out)
    if code != 0 or not digest:
        sys.exit(f"zpkg-repo {args}: {out}")
    return out, ("--yes", digest.group(1))


def refused(what, word, *args):
    code, out = run(os.path.join(BIN, "zpkg-repo"), *args)
    check(what, code == 1 and word in out, f"exit {code}: {out}")


def put(path, data, mode=0o644):
    path = os.path.join(work, path)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)
    os.chmod(path, mode)


def canonical(v):
    return json.dumps(v, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()


def signatures(name, doc, keys):
    """OpenSSL's opinion of every signature in a document."""
    good = 0
    with open(os.path.join(work, "msg"), "wb") as f:
        f.write(canonical(doc["signed"]))
    for s in doc["signatures"]:
        key = keys[s["keyid"]]
        check(f"{name}: the key id is the digest of the key", hashlib.sha256(canonical(key)).hexdigest() == s["keyid"])
        with open(os.path.join(work, "pub.der"), "wb") as f:
            f.write(bytes.fromhex("302a300506032b6570032100" + key["keyval"]["public"]))
        with open(os.path.join(work, "sig"), "wb") as f:
            f.write(bytes.fromhex(s["sig"]))
        code, _ = run(openssl, "pkeyutl", "-verify", "-pubin", "-keyform", "DER", "-inkey", f"{work}/pub.der", "-rawin", "-in", f"{work}/msg", "-sigfile", f"{work}/sig")
        good += code == 0
    check(f"{name}: OpenSSL verifies {len(doc['signatures'])} signature(s)", good == len(doc["signatures"]) > 0)


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


def apart():
    """The targets key on a machine of its own, and a root key that is not there when the root is made."""
    here = f"{work}/apart"
    day, now = 86400, int(time.time())
    for d in ("all", "halves", "online", "signer"):
        os.makedirs(f"{here}/{d}")
    for role in ("root-a", "root-b", "root-c", "targets", "snapshot", "timestamp"):
        repo_tool("keygen", f"{here}/all/{role}.key")
    for role, place in ("targets", "signer"), ("snapshot", "online"), ("timestamp", "online"):
        shutil.copy(f"{here}/all/{role}.key", f"{here}/{place}/{role}.key")
    for role in ("root-a", "root-b", "root-c", "targets", "snapshot", "timestamp"):
        repo_tool("public", f"{here}/all/{role}.key", f"{here}/halves/{role}.pub")
    repo, online, signer = f"{here}/repo", ("--keys", f"{here}/online"), f"{here}/signer"
    halves, mine = ("--keys", f"{here}/halves"), ("--halves", f"{here}/halves")
    refused("a first root without a name", "usage", "root", repo, f"{here}/r0", *halves, "--threshold", "2")
    refused("three root keys and no word of how many sign", "NoThreshold", "root", repo, f"{here}/r0", *halves, "--name", "stable")
    repo_tool("root", repo, f"{here}/r0", *halves, "--threshold", "2", "--name", "stable")

    def key(name):
        return "--key", f"{here}/all/{name}.key"
    # The server drafts a root with a key of its own where the signer's should be.
    for d, role in ("false1", "targets"), ("false2", "root-c"):
        shutil.copytree(f"{here}/halves", f"{here}/{d}")
        repo_tool("keygen", f"{here}/{d}.key")
        os.unlink(f"{here}/{d}/{role}.pub")
        repo_tool("public", f"{here}/{d}.key", f"{here}/{d}/{role}.pub")
        repo_tool("root", repo, f"{here}/{d}-draft", "--keys", f"{here}/{d}", "--threshold", "2", "--name", "stable")
        refused(f"a {role} key that is not the signer's", "NotYourKeys", "sign-root", f"{here}/{d}-draft", f"{here}/r1", *key("root-a"), *mine, "--first", "--only")
    refused("a first root without the signer's own halves", "NoHalves", "sign-root", f"{here}/r0", f"{here}/r1", *key("root-a"), "--first", "--only")
    shutil.copytree(f"{here}/halves", f"{here}/twice")
    shutil.copy(f"{here}/twice/timestamp.pub", f"{here}/twice/targets.pub")
    refused("a key with two roles", "TwoRoles", "root", repo, f"{here}/twice-draft", "--keys", f"{here}/twice", "--threshold", "2", "--name", "stable")
    # One key after the other, each in a command of its own.
    out, yes = shown("sign-root", f"{here}/r0", f"{here}/r1", *key("root-a"), *mine, "--first", "--only")
    check("a signer sees name and threshold, and nothing is signed", "stable, root 1" in out and "root: 2 of 3" in out and "targets.pub" in out and not os.path.exists(f"{here}/r1"), out)
    refused("a signer says whether there are other repositories", "usage", "sign-root", f"{here}/r0", f"{here}/r1", *key("root-a"), *mine, "--first", *yes)
    refused("a root is signed by the digest shown only", "NotWhatWasShown", "sign-root", f"{here}/r0", f"{here}/r1", *key("root-a"), *mine, "--first", "--only", "--yes", "0" * 64)
    refused("a key that is no root key", "NotARootKey", "sign-root", f"{here}/r0", f"{here}/r1", *key("targets"), *mine, "--first", "--only", *yes)
    repo_tool("sign-root", f"{here}/r0", f"{here}/r1", *key("root-a"), *mine, "--first", "--only", *yes)
    refused("one signature of two", "Unsigned", "publish", repo, "--root", f"{here}/r1")
    repo_tool("sign-root", f"{here}/r1", f"{here}/r1-again", *key("root-a"), *mine, "--first", "--only", *yes)
    refused("the same key twice is one signature", "Unsigned", "publish", repo, "--root", f"{here}/r1-again")
    repo_tool("sign-root", f"{here}/r1", f"{here}/r2", *key("root-b"), *mine, "--first", "--only", *yes)
    repo_tool("publish", repo, "--root", f"{here}/r2")

    def load(path):
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    root = load(f"{repo}/metadata/1.root.json")
    keys = root["signed"]["keys"]
    check("a root names three root keys, two of which signed", len(root["signed"]["roles"]["root"]["keyids"]) == 3 and len(root["signatures"]) == 2)
    signatures("a root signed by one key after the other", root, keys)
    shutil.copy(f"{repo}/metadata/1.root.json", f"{signer}/root.json")
    own = ("--keys", signer, "--root", f"{signer}/root.json")
    lib, one, two = (f"{work}/pkg/{n}-any.zpk" for n in ("libgreet-1.0.0", "hello-1.0.0", "hello-2.0.0"))

    repo_tool("propose", repo, f"{here}/p1", lib, one)
    check("a proposal has no signature", load(f"{here}/p1")["signatures"] == [])
    refused("an unsigned list is not published", "Unsigned", "publish", repo, *online, "--targets", f"{here}/p1")
    refused("a signer says whether it has signed before", "usage", "sign", f"{here}/p1", f"{here}/s1", *own, lib, one)
    refused("a package that the signer does not have", "NotInHand", "sign", f"{here}/p1", f"{here}/s1", *own, "--first", lib)
    refused("a package that was not proposed", "NotProposed", "sign", f"{here}/p1", f"{here}/s1", *own, "--first", lib, one, two)
    out, yes = shown("sign", f"{here}/p1", f"{here}/s1", *own, "--first", lib, one)
    with open(one, "rb") as f:
        digest = hashlib.sha256(f.read()).hexdigest()
    check("what is to be signed is shown, with what it needs", digest in out and "hello 1.0.0" in out and "needs libgreet >=1.0.0,<2.0.0" in out and not os.path.exists(f"{here}/s1"), out)
    refused("a list is signed by the digest shown only", "NotWhatWasShown", "sign", f"{here}/p1", f"{here}/s1", *own, "--first", "--yes", "0" * 64, lib, one)
    repo_tool("sign", f"{here}/p1", f"{here}/s1", *own, "--first", *yes, lib, one)
    signatures("a list signed apart", load(f"{here}/s1"), keys)
    ends = calendar.timegm(time.strptime(load(f"{here}/s1")["signed"]["expires"], "%Y-%m-%dT%H:%M:%SZ"))
    check("a list is good for 90 days", 0 <= ends - now - 90 * day < 600)

    with open(one, "rb") as f:
        stored = f"{repo}/targets/hello/{hashlib.sha256(f.read()).hexdigest()}.hello-1.0.0-any.zpk"
    os.rename(stored, f"{here}/aside")
    refused("a list whose package is not on the server", "PackageMissing", "publish", repo, *online, "--targets", f"{here}/s1")
    check("nobody was led to it", not os.path.exists(f"{repo}/metadata/timestamp.json"))
    os.rename(f"{here}/aside", stored)
    # As a power cut during the publication leaves it.
    with open(f"{repo}/metadata/1.targets.json", "wb") as f:
        f.write(b"{")
    repo_tool("publish", repo, *online, "--targets", f"{here}/s1")
    with open(f"{repo}/metadata/1.targets.json", "rb") as f, open(f"{here}/s1", "rb") as g:
        check("the signed list is published as it was signed", f.read() == g.read())

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=repo))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    put("apart/machine/etc/zpkg/repo", f"http://127.0.0.1:{server.server_port}\n".encode())

    def machine(what, word, *args):
        code, out = run(f"{BIN}/zpkg", "--root", f"{here}/machine", *args)
        check(what, code == 0 and word in out, f"exit {code}: {out}")
    machine("a machine is set up with that root, and says whose it is", "repository: stable", "init", f"{signer}/root.json")
    machine("and installs from that list", "+ hello 1.0.0", "install", "hello")

    repo_tool("propose", repo, f"{here}/p2", two)
    good = load(f"{here}/p2")
    path = next(p for p in good["signed"]["targets"] if "hello-1" in p)
    last = ("--last", f"{here}/s1", two)

    def spoilt(what, word, change):
        doc = json.loads(json.dumps(good))
        change(doc["signed"])
        put("apart/spoilt", json.dumps(doc).encode())
        refused(what, word, "sign", f"{here}/spoilt", f"{here}/s2", *own, *last)
    spoilt("a published package that has become another", "TargetChanged", lambda s: s["targets"][path]["hashes"].update(sha256="0" * 64))
    spoilt("a published package that is gone", "TargetRemoved", lambda s: s["targets"].pop(path))
    spoilt("a key slipped in", "NotPlain", lambda s: s.update(delegations={"keys": {}, "roles": []}))
    check("none of them was signed", not os.path.exists(f"{here}/s2"))
    out, yes = shown("sign", f"{here}/p2", f"{here}/s2", *own, *last)
    check("the version before is shown", "was 1.0.0" in out, out)
    # Between looking and signing the list on the stick becomes another: the same package with other words.
    repo_tool("pack", f"{work}/src/hello2", f"{here}", "--name", "hello", "--version", "2.0.0", "--arch", "any", "--description", "Says other things")
    repo_tool("propose", repo, f"{here}/p2-other", f"{here}/hello-2.0.0-any.zpk")
    refused("a list that is not the one shown", "NotWhatWasShown", "sign", f"{here}/p2-other", f"{here}/s2", *own, "--last", f"{here}/s1", *yes, f"{here}/hello-2.0.0-any.zpk")
    repo_tool("sign", f"{here}/p2", f"{here}/s2", *own, *last, *yes)
    repo_tool("publish", repo, *online, "--targets", f"{here}/s2")
    refused("the list before is not published again", "OldTargets", "publish", repo, *online, "--targets", f"{here}/s1")
    machine("the next list is taken", "hello 1.0.0 -> 2.0.0", "upgrade")

    # Another repository, with the same root keys and its own online keys.
    os.mkdir(f"{here}/other")
    for role in ("root-a", "root-b"):
        shutil.copy(f"{here}/all/{role}.key", f"{here}/other/{role}.key")
    for role in ("targets", "snapshot", "timestamp"):
        repo_tool("keygen", f"{here}/other/{role}.key")
    repo_tool("root", f"{here}/repo2", f"{here}/o0", "--keys", f"{here}/other", "--threshold", "2", "--name", "testing")
    refused("a key that another repository has is refused", "SharedKey", "sign-root", f"{here}/o0", f"{here}/o1", *key("root-a"), "--halves", f"{here}/other", "--first", "--other", f"{signer}/root.json")
    make_root(f"{here}/repo2", f"{here}/other", "--", "--threshold", "2", "--name", "testing")
    refused("a repository does not change its name", "OtherRepository", "root", f"{here}/repo2", f"{here}/o2", "--name", "stable")
    repo_tool("root", f"{here}/repo2", f"{here}/o3")
    at = f"{here}/o3"
    for name in "root-a", "root-b":
        renewal = ("sign-root", at, f"{at}-{name}", *key(name), "--last", f"{here}/repo2/metadata/1.root.json", "--only")
        out, yes = shown(*renewal)
        check("a renewal without a word changes no key and no threshold", "root: 2 of 2" in out and not any(w in out for w in ("NEW", "GONE", "WAS")), out)
        repo_tool(*renewal, *yes)
        at = f"{at}-{name}"
    repo_tool("publish", f"{here}/repo2", "--root", at)
    check("a root keeps its repository's name", load(f"{here}/repo2/metadata/2.root.json")["signed"]["x-zpkg-repository"] == "testing")
    shutil.copy(f"{here}/repo2/metadata/2.root.json", f"{repo}/metadata/2.root.json")
    code, out = run(f"{BIN}/zpkg", "--root", f"{here}/machine", "update")
    check("the other repository's next root is refused", code == 1 and "for another repository" in out, out)
    os.unlink(f"{repo}/metadata/2.root.json")
    machine("and the machine goes on with its own", "", "update")

    # The targets key is lost. Two root keys name another, and the list goes on under it.
    os.makedirs(f"{here}/signer2")
    os.makedirs(f"{here}/half2")
    repo_tool("keygen", f"{here}/signer2/targets.key")
    repo_tool("public", f"{here}/signer2/targets.key", f"{here}/half2/targets.pub")
    refused("keys are not replaced without a word", "usage", "root", repo, f"{here}/n0", "--keys", f"{here}/half2")
    repo_tool("root", repo, f"{here}/n0", "--keys", f"{here}/half2", "--replace", "targets")
    at = f"{here}/n0"
    shutil.copytree(f"{here}/halves", f"{here}/mine2")
    shutil.copy(f"{here}/half2/targets.pub", f"{here}/mine2/targets.pub")
    for name in "root-a", "root-c":
        change = ("sign-root", at, f"{at}-{name}", *key(name), "--halves", f"{here}/mine2", "--last", f"{signer}/root.json", "--other", f"{here}/repo2/metadata/2.root.json")
        if name == "root-a":
            refused("the other repository has root keys in common here", "SharedKey", *change)
        change = (*change[:-2], "--only")
        out, yes = shown(*change)
        check("a new key and the one that goes are shown", out.count("NEW") == out.count("GONE") == 1 and "root: 2 of 3\n" in out, out)
        repo_tool(*change, *yes)
        at = f"{at}-{name}"
    repo_tool("publish", repo, "--root", at)
    refused("status sees a list that only the old key signed", "targets: signed by no key of root 2", "status", repo)
    later = ("--keys", f"{here}/signer2", "--root", at, "--last", f"{here}/s2")
    repo_tool("propose", repo, f"{here}/p3")
    refused("the last list has the old key's signature", "Unsigned", "sign", f"{here}/p3", f"{here}/s3", *later)
    later = (*later, "--last-root", f"{signer}/root.json")
    refused("what the old key signed is not taken on trust", "NotInHand", "sign", f"{here}/p3", f"{here}/s3", *later)
    later = (*later, lib, one, two)
    out, yes = shown("sign", f"{here}/p3", f"{here}/s3", *later)
    check("every package of it is shown again", all(w in out for w in ("3 new", "libgreet 1.0.0", "hello 1.0.0", "hello 2.0.0")), out)
    repo_tool("sign", f"{here}/p3", f"{here}/s3", *later, *yes)
    repo_tool("publish", repo, *online, "--targets", f"{here}/s3")
    machine("a machine takes the next list, by the new key", "3 packages, targets version 3", "update")
    keys = {**keys, **load(at)["signed"]["keys"]}

    # New online keys, and nothing new to publish: the weekly timestamp has to make it whole.
    os.makedirs(f"{here}/online2")
    for role in ("snapshot", "timestamp"):
        repo_tool("keygen", f"{here}/online2/{role}.key")
    before = at
    at = f"{here}/m0"
    repo_tool("root", repo, at, "--keys", f"{here}/online2", "--replace", "snapshot", "--replace", "timestamp")
    for name in "root-a", "root-b":
        change = ("sign-root", at, f"{at}-{name}", *key(name), "--last", before, "--only")
        repo_tool(*change, *shown(*change)[1])
        at = f"{at}-{name}"
    repo_tool("publish", repo, "--root", at)
    refused("status sees what only the old online keys signed", "snapshot: signed by no key of root 3", "status", repo)
    online = ("--keys", f"{here}/online2")
    repo_tool("timestamp", repo, *online)
    code, out = run(f"{BIN}/zpkg-repo", "status", repo)
    check("and is content after the timestamp", code == 0 and "RENEW" not in out, out)
    machine("a machine follows to the new online keys", "3 packages, targets version 3", "update")
    keys = {**keys, **load(at)["signed"]["keys"]}

    # The snapshot ends after 30 days and the list after 90: the weekly timestamp has to carry on between.
    timestamp = lambda: load(f"{repo}/metadata/timestamp.json")["signed"]["meta"]["snapshot.json"]["version"]
    repo_tool("timestamp", repo, *online, "--now", now + 7 * day)
    check("a timestamp alone while the snapshot is good", timestamp() == 4)
    for days in range(14, 64, 7):
        repo_tool("timestamp", repo, *online, "--now", now + days * day)
        doc = load(f"{repo}/metadata/{timestamp()}.snapshot.json")
        ends = calendar.timegm(time.strptime(doc["signed"]["expires"], "%Y-%m-%dT%H:%M:%SZ"))
        check(f"day {days}: the snapshot outlives the timestamp", ends >= now + (days + 7) * day)
        signatures(f"day {days}: snapshot", doc, keys)
    code, out = run(f"{BIN}/zpkg-repo", "status", repo, "--now", now + 64 * day)
    check("status is content with 26 days left", code == 0 and "RENEW" not in out, out)
    refused("status fails when the list ends within 21 days", "targets ends", "status", repo, "--now", now + 69 * day + 700)
    refused("status fails when the timestamp has ended", "timestamp ended", "status", repo, "--now", now + 78 * day)
    server.shutdown()
    server.server_close()


def main():
    os.mkdir(work)
    os.mkdir(f"{work}/keys")
    for role in ("root-a", "root-b", "targets", "snapshot", "timestamp"):
        repo_tool("keygen", f"{work}/keys/{role}.key")
    check("keys are readable by their owner only", all(os.stat(f"{work}/keys/{k}").st_mode & 0o77 == 0 for k in os.listdir(f"{work}/keys")))

    put("src/lib1/lib/greet", b"one\n")
    put("src/hello1/bin/hello", b"#!/bin/sh\necho hello 1\n", 0o755)
    put("src/hello1/etc/hello.conf", b"conf 1\n")
    put("src/hello2/bin/hello", b"#!/bin/sh\necho hello 2\n", 0o755)
    put("src/hello2/etc/hello.conf", b"conf 2\n")
    os.symlink("hello", f"{work}/src/hello2/bin/hi")
    os.mkdir(f"{work}/pkg")
    repo_tool("pack", f"{work}/src/lib1", f"{work}/pkg", "--name", "libgreet", "--version", "1.0.0", "--arch", "any")
    for v in ("1", "2"):
        repo_tool("pack", f"{work}/src/hello{v}", f"{work}/pkg", "--name", "hello", "--version", f"{v}.0.0", "--arch", "any", "--description", "Says hello",
                  "--depends", "libgreet >=1.0.0,<2.0.0")
    shutil.copytree(f"{work}/src", f"{work}/src-copy", symlinks=True)
    os.mkdir(f"{work}/pkg2")
    old = os.umask(0o077)
    repo_tool("pack", f"{work}/src-copy/hello2", f"{work}/pkg2", "--name", "hello", "--version", "2.0.0", "--arch", "any", "--description", "Says hello",
              "--depends", "libgreet >=1.0.0,<2.0.0")
    os.umask(old)
    with open(f"{work}/pkg/hello-2.0.0-any.zpk", "rb") as a, open(f"{work}/pkg2/hello-2.0.0-any.zpk", "rb") as b:
        check("a package built twice is the same, byte for byte", a.read() == b.read())
    if gnu_tar:
        z = f"{work}/pkg/hello-2.0.0-any.zpk"
        code, names = run(gnu_tar, "tf", z)
        os.mkdir(f"{work}/x")
        code2, _ = run(gnu_tar, "xpf", z, "-C", f"{work}/x")
        check("GNU tar reads the package", code == code2 == 0 and os.readlink(f"{work}/x/bin/hi") == "hello", names)
        subprocess.run([gnu_tar, "--format=ustar", "--numeric-owner", "--owner=0", "--group=0", "--mtime=@0", "-b1", "--no-recursion", "-C", f"{work}/x", "-cf", f"{work}/again.tar"]
                       + [n.rstrip("/") for n in names.split("\n") if n], check=True)
        with open(z, "rb") as a, open(f"{work}/again.tar", "rb") as b:
            ours, theirs = bytearray(a.read()), bytearray(b.read())
        # Before 1.35 it writes "0000000" where a file that is no device has no device number; the checksum follows.
        old_tar = tuple(map(int, re.search(r"(\d+)\.(\d+)", run(gnu_tar, "--version")[1]).groups())) < (1, 35)
        if old_tar and len(ours) == len(theirs):
            for at in range(0, len(theirs), 512):
                if theirs[at + 257:at + 262] == b"ustar" and theirs[at + 329:at + 345] == b"0000000\0" * 2 and ours[at + 329:at + 345] == bytes(16):
                    theirs[at + 329:at + 345] = bytes(16)
                    theirs[at + 148:at + 156] = b"%06o\0 " % (sum(theirs[at:at + 148]) + 8 * 32 + sum(theirs[at + 156:at + 512]))
        check("GNU tar writes the same bytes from the unpacked files", ours == theirs)

    repo = f"{work}/repo"
    make_root(repo, f"{work}/keys", "--", "--threshold", "2", "--name", "test")
    repo_tool("publish", repo, "--keys", f"{work}/keys", f"{work}/pkg/libgreet-1.0.0-any.zpk", f"{work}/pkg/hello-1.0.0-any.zpk")

    def load(name):
        with open(f"{repo}/metadata/{name}", encoding="utf-8") as f:
            return json.load(f)
    keys = load("1.root.json")["signed"]["keys"]
    for name in ("1.root.json", "1.targets.json", "1.snapshot.json", "timestamp.json"):
        signatures(name, load(name), keys)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=repo))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    root = f"{work}/root"
    os.makedirs(f"{root}/etc/zpkg")
    put("root/etc/zpkg/repo", f"http://127.0.0.1:{server.server_port}\n".encode())

    def zpkg(*args):
        return run(os.path.join(BIN, "zpkg"), "--root", root, *args)

    def expect(what, args, code, *words):
        got, out = zpkg(*args)
        check(what, got == code and all(w in out for w in words), f"exit {got}: {out}")

    def content(path):
        with open(f"{root}/{path}", "rb") as f:
            return f.read()

    def live(path):
        # The link is absolute, for a system whose root is /.
        with open(f"{root}{os.readlink(f'{root}/run/zpkg/current')}/{path}", "rb") as f:
            return f.read()
    expect("nothing works before init", ["list"], 1, "not set up")
    expect("init", ["init", f"{repo}/metadata/1.root.json"], 0)
    expect("init again is refused", ["init", f"{repo}/metadata/1.root.json"], 1, "already set up")
    expect("update", ["update"], 0, "2 packages")
    expect("search", ["search", "HELLO"], 0, "hello 1.0.0  Says hello")
    old = os.umask(0o077)
    expect("install brings the dependency", ["install", "hello"], 0, "+ hello 1.0.0", "+ libgreet 1.0.0")
    os.umask(old)
    check("what is locked is its owner's only", os.stat(f"{root}/zpkg/dl").st_mode & 0o777 == 0o700, oct(os.stat(f"{root}/zpkg/dl").st_mode))
    places = [d for top in ("store", "gen") for d, _, _ in os.walk(f"{root}/zpkg/{top}")]
    check("programs are for every user, whatever the umask", all(os.stat(p).st_mode & 0o777 == 0o755 for p in places) and len(places) > 6)
    expect("list", ["list"], 0, "hello 1.0.0\n", "libgreet 1.0.0 (dependency)")
    check("the program is found through the link", live("bin/hello") == b"#!/bin/sh\necho hello 1\n")
    check("and is executable", os.stat(f"{root}{os.readlink(f'{root}/run/zpkg/current')}/bin/hello").st_mode & 0o777 == 0o755)
    expect("verify", ["verify"], 0, "2 packages verified")
    put("root/etc/hello.conf", b"mine\n")
    # As an interrupted publication leaves it: metadata that nothing leads to, and half a package.
    with open(f"{work}/pkg/hello-2.0.0-any.zpk", "rb") as f:
        whole = f.read()
    half = f"{repo}/targets/hello/{hashlib.sha256(whole).hexdigest()}.hello-2.0.0-any.zpk"
    for path, data in ((f"{repo}/metadata/2.targets.json", b"{"), (f"{repo}/metadata/2.snapshot.json", b"{"), (half, whole[:700])):
        with open(path, "wb") as f:
            f.write(data)
    code, out = run(os.path.join(BIN, "zpkg-repo"), "publish", repo, "--keys", f"{work}/keys", f"{work}/pkg/hello-2.0.0-any.zpk")
    check("publish after one that was interrupted", code == 0, out)
    with open(half, "rb") as f:
        check("the package is whole", f.read() == whole)
    expect("upgrade keeps edited configuration", ["upgrade"], 0, "~ hello 1.0.0 -> 2.0.0", "kept your /etc/hello.conf")
    check("both configurations are there", content("etc/hello.conf") == b"mine\n" and content("etc/hello.conf.zpkg-new") == b"conf 2\n")
    expect("rollback", ["rollback"], 0, "~ hello 2.0.0 -> 1.0.0")
    check("the old program is back", live("bin/hello") == b"#!/bin/sh\necho hello 1\n")
    expect("a package in use stays", ["remove", "libgreet"], 1, "libgreet is needed by hello")
    expect("remove", ["remove", "hello"], 0, "- hello 1.0.0", "- libgreet 1.0.0")
    expect("gc", ["gc"], 0, "deleted")
    os.unlink(f"{root}/etc/hello.conf")
    os.unlink(f"{root}/etc/hello.conf.zpkg-new")
    os.mkdir(f"{root}/etc/hello.conf")
    os.symlink("elsewhere", f"{root}/etc/hello.conf.zpkg-new")
    expect("a configuration file that has no place is left out, and said", ["install", "hello"], 0, "left out /etc/hello.conf.zpkg-new")
    check("the link in its place is not followed", not os.path.lexists(f"{root}/etc/elsewhere"))
    expect("the system is whole all the same", ["verify"], 0, "2 packages verified")
    expect("remove again", ["remove", "hello"], 0, "- hello 2.0.0")
    os.unlink(f"{root}/etc/hello.conf.zpkg-new")
    os.rmdir(f"{root}/etc/hello.conf")
    if os.getuid() != 0:
        os.chmod(f"{root}/zpkg/dl", 0)
        expect("without permission", ["gc"], 1, "not permitted")
        os.chmod(f"{root}/zpkg/dl", 0o700)
    expect("an unknown package", ["install", "nothing"], 1, "no version of nothing")

    put("root/zpkg/dl/99.zpk", b"half a package")
    expect("an install where the kernel says nothing of the disk", ["install", "hello"], 0, "+ hello 2.0.0")
    check("leaves the leftovers alone", os.path.exists(f"{root}/zpkg/dl/99.zpk"))
    expect("and gc does not", ["gc"], 0, "deleted")
    check("so that they are gone", not os.path.exists(f"{root}/zpkg/dl/99.zpk"))
    expect("remove once more", ["remove", "hello"], 0, "- hello 2.0.0")

    # A disk that is really full: a tmpfs of 1 MiB, in a namespace of its own.
    put("src/large/share/large", bytes(3 << 20))
    repo_tool("pack", f"{work}/src/large", f"{work}/pkg", "--name", "large", "--version", "1.0.0", "--arch", "any")
    repo_tool("publish", repo, "--keys", f"{work}/keys", f"{work}/pkg/large-1.0.0-any.zpk")
    os.mkdir(f"{work}/small")
    space = ["unshare", "-m"] if os.getuid() == 0 else ["unshare", "-rm"]
    # zig-lens-ignore: SHELL-CHILD the script is fixed; paths are its arguments
    inside = [*space, "sh", "-c", 'mount -t tmpfs -o size=1m none "$1" && cp -a "$2/." "$1" && shift 2 && exec "$@"', "sh", f"{work}/small", root]
    if shutil.which("unshare") and run(*inside, "true")[0] == 0:
        code, out = run(*inside, os.path.join(BIN, "zpkg"), "--root", f"{work}/small", "install", "large")
        check("a full disk is called that, and gc and e2fsck are named", code == 1 and "the disk is full" in out and "zpkg gc" in out and "e2fsck" in out, out)
        for v, files in ("1", {"a": b"a 1\n"}), ("2", {"a": b"a 2, longer\n", "b": b"b\n"}):
            for name, data in files.items():
                put(f"src/conf{v}/etc/{name}.conf", data)
            repo_tool("pack", f"{work}/src/conf{v}", f"{work}/pkg", "--name", "conf", "--version", f"{v}.0.0", "--arch", "any")
        repo_tool("publish", repo, "--keys", f"{work}/keys", f"{work}/pkg/conf-1.0.0-any.zpk", f"{work}/pkg/conf-2.0.0-any.zpk")
        os.mkdir(f"{work}/tmpfs")
        code, out = run(*space, sys.executable, "-I", f"{HERE}/tools/full-disk.py", f"{BIN}/zpkg", root, repo, f"{work}/tmpfs")
        for line in out.splitlines():
            check(line[6:], line.startswith("ok    "), line) if line[:6] in ("ok    ", "FAIL  ") else print(line)
        check("the full disks were tried to the end", code == 0, out)
    else:
        print("      no namespaces here: the full disk was not tried")

    apart()

    # New keys for everything; the old root keys vouch for the new root.
    os.mkdir(f"{work}/keys2")
    for role in ("root-c", "root-d", "targets", "snapshot", "timestamp"):
        repo_tool("keygen", f"{work}/keys2/{role}.key")
    make_root(repo, f"{work}/keys2", f"{work}/keys", "--", *(x for role in ("root", "targets", "snapshot", "timestamp") for x in ("--replace", role)))
    signatures("2.root.json", load("2.root.json"), {**keys, **load("2.root.json")["signed"]["keys"]})
    repo_tool("publish", repo, "--keys", f"{work}/keys2")
    expect("a change of all keys is followed", ["install", "hello"], 0, "+ hello 2.0.0")
    expect("verify after it", ["verify"], 0)

    store = max((d for d in os.listdir(f"{root}/zpkg/store") if "hello-2" in d), key=lambda d: int(d.split("-")[0]))
    put(f"root/zpkg/store/{store}/bin/hello", b"#!/bin/sh\necho hello 3\n", 0o755)
    expect("verify finds an altered file", ["verify"], 1, "changed", "bin/hello")
    with open(f"{repo}/metadata/timestamp.json", "r+b") as f:
        data = f.read()
        version = json.loads(data)["signed"]["version"]
        assert data.count(b'"version": %d,\n  "expires"' % version) == 1
        data = data.replace(b'"version": %d,\n  "expires"' % version, b'"version": %d,\n  "expires"' % (version + 1))
        f.seek(0)
        f.write(data)
    expect("altered metadata is refused", ["update"], 1, "without enough valid signatures")
    server.shutdown()
    server.server_close()
    expect("no server", ["update"], 1, "download failed")
    print(f"{passed} passed, {failed} failed")
    return 1 if failed else 0


sys.exit(main())
