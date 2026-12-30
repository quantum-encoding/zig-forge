#!/usr/bin/env python3
"""Make tests/vectors and tests/data.zig with programs other than zpkg.

    python3 -I tools/make-vectors.py GNU_TAR OPENSSL RFC8032.txt

GNU tar 1.35 writes gnu.tar, CPython's tarfile the hostile archives, CPython's glob the pattern
table, OpenSSL the signature, and the RFC's text is where the Ed25519 vectors are cut from. The
output is the same every time. Needs Python 3.13 or later (glob.translate).
"""
import glob
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(HERE, "tests", "vectors")
MANIFEST = ".zpkg/manifest.json"


def write(name, data):
    path = os.path.join(OUT, name)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)


def manifest(files, **info):
    doc = {"format": 1, "name": "sample", "version": "1.2.3", "arch": "any", "description": "A sample",
           "system": False, "depends": []}
    doc.update(info)
    doc["files"] = files
    return json.dumps(doc, indent=1, ensure_ascii=False).encode()


def file_entry(path, data, mode="644"):
    return {"path": path, "type": "file", "mode": mode, "size": len(data), "sha256": hashlib.sha256(data).hexdigest()}


def gnu(tar):
    long_dir = "share/" + "long-directory-name/" * 4 + "deep"
    long_file = long_dir + "/a-file-name-that-makes-the-path-longer-than-one-hundred-bytes.txt"
    tree = {
        "bin/hello": (b"#!/bin/sh\necho hello\n", 0o755),
        "bin/hi": "hello",
        "etc/hello.conf": (b"greeting = hello\n", 0o644),
        "share/block": (b"x" * 512, 0o644),
        "share/block-and-one": (b"y" * 513, 0o644),
        "share/empty": (b"", 0o644),
        "share/gr\u00fc\u00dfe": ("hall\u00f6\n".encode(), 0o644),
        "share/up": "../bin/hello",
        long_file: (b"deep\n", 0o644),
    }
    dirs = set()
    for path in tree:
        while "/" in path:
            path = path.rsplit("/", 1)[0]
            dirs.add(path)
    entries = []
    with tempfile.TemporaryDirectory() as tmp:
        for d in sorted(dirs):
            os.mkdir(os.path.join(tmp, d))
            os.chmod(os.path.join(tmp, d), 0o755)
            entries.append({"path": d, "type": "dir", "mode": "755"})
        for path, what in tree.items():
            full = os.path.join(tmp, path)
            if isinstance(what, str):
                os.symlink(what, full)
                entries.append({"path": path, "type": "link", "mode": "777", "target": what})
            else:
                with open(full, "wb") as f:
                    f.write(what[0])
                os.chmod(full, what[1])
                entries.append(file_entry(path, what[0], f"{what[1]:o}"))
        if hasattr(os, "lchmod"):
            for path, what in tree.items():
                if isinstance(what, str):
                    os.lchmod(os.path.join(tmp, path), 0o777)
        entries.sort(key=lambda e: e["path"].encode())
        os.mkdir(os.path.join(tmp, ".zpkg"))
        with open(os.path.join(tmp, MANIFEST), "wb") as f:
            f.write(manifest(entries, depends=[{"name": "libgreet", "version": ">=1.0.0,<2.0.0"}]))
        os.chmod(os.path.join(tmp, MANIFEST), 0o644)
        out = subprocess.run(
            [tar, "--format=ustar", "--numeric-owner", "--owner=0", "--group=0", "--mtime=@0", "-b1", "--no-recursion",
             "-cf", "-", MANIFEST] + [e["path"] for e in entries],
            cwd=tmp, check=True, stdout=subprocess.PIPE, env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"}).stdout
    write("gnu.tar", out)


# ---- hostile archives ----

def member(name, data=b"", type=tarfile.REGTYPE, mode=0o644, link="", format=tarfile.USTAR_FORMAT, **more):
    t = tarfile.TarInfo(name)
    t.type, t.mode, t.linkname, t.size = type, mode, link, len(data)
    for k, v in more.items():
        setattr(t, k, v)
    head = t.tobuf(format, "utf-8", "surrogateescape")
    return head + data + b"\0" * (-len(data) % 512)


def patched(block, at, value):
    """The header with some bytes replaced and its checksum right again."""
    h = bytearray(block[:512])
    h[at:at + len(value)] = value
    h[148:156] = b" " * 8
    h[148:156] = b"%06o\0 " % sum(h)
    return bytes(h) + block[512:]


END = b"\0" * 1024
DATA = b"payload\n"


def archive(entries, *members, tail=END):
    m = manifest(entries)
    return member(MANIFEST, m) + b"".join(members) + tail


def hostile():
    """name -> (archive, what the tar reader alone must say, or "ok" when only the manifest can tell)"""
    good = file_entry("good", DATA)
    ok = member("good", DATA)
    out = {}

    def path(case, name, expect="UnsafePath"):
        out[case] = (archive([file_entry(name, DATA)], member(name, DATA)), expect)

    path("absolute", "/etc/passwd")
    path("dotdot", "../escape")
    path("dotdot-inside", "a/../../escape")
    path("dot", "a/./b")
    path("empty-part", "a//b")
    path("backslash", "a\\..\\b")
    path("control", "a\x1b[31mb")
    path("newline", "a\nb")
    path("control-two-bytes", "a\u009b31mb")

    def link(case, name, target, expect="UnsafePath"):
        out[case] = (archive([{"path": name, "type": "link", "mode": "777", "target": target}],
                             member(name, type=tarfile.SYMTYPE, mode=0o777, link=target)), expect)

    link("link-absolute", "l", "/etc")
    link("link-dotdot", "l", "..")
    link("link-dotdot-deep", "a/l", "../../x")
    link("link-climbs-behind-a-name", "a/l", "b/../../../x")
    link("link-empty", "l", "")

    # d -> . , then d/d/../../x would leave the root if ".." were counted by name only.
    out["link-loop-climb"] = (archive(
        [{"path": "d", "type": "link", "mode": "777", "target": "."},
         {"path": "e", "type": "link", "mode": "777", "target": "d/d/../.."}],
        member("d", type=tarfile.SYMTYPE, mode=0o777, link="."),
        member("e", type=tarfile.SYMTYPE, mode=0o777, link="d/d/../..")), "UnsafePath")
    # d/x is the root, so d/l is above it, although no more ".." are written than directories.
    out["link-climbs-through-link"] = (archive(
        [{"path": "d/l", "type": "link", "mode": "777", "target": "x/.."},
         {"path": "d/x", "type": "link", "mode": "777", "target": ".."}],
        member("d/l", type=tarfile.SYMTYPE, mode=0o777, link="x/.."),
        member("d/x", type=tarfile.SYMTYPE, mode=0o777, link="..")), "UnsafePath")
    out["write-through-link"] = (archive(
        [{"path": "d", "type": "link", "mode": "777", "target": "e"}, file_entry("d/x", DATA)],
        member("d", type=tarfile.SYMTYPE, mode=0o777, link="e"), member("d/x", DATA)), "ok")
    out["write-below-file"] = (archive([good, file_entry("good/x", DATA)], ok, member("good/x", DATA)), "ok")

    for case, type in (("hard-link", tarfile.LNKTYPE), ("char-device", tarfile.CHRTYPE), ("block-device", tarfile.BLKTYPE),
                       ("fifo", tarfile.FIFOTYPE), ("contiguous", tarfile.CONTTYPE), ("old-type", tarfile.AREGTYPE)):
        out[case] = (archive([file_entry("x", b"")], member("x", type=type, link="good" if case == "hard-link" else "")), "Unsupported")
    out["device-numbers"] = (archive([file_entry("x", b"")], patched(member("x"), 329, b"0000001\0")), "BadHeader")
    out["setuid"] = (archive([file_entry("good", DATA, "755")], member("good", DATA, mode=0o4755)), "Unsupported")
    out["gnu-magic"] = (archive([good], member("good", DATA, format=tarfile.GNU_FORMAT)), "Unsupported")
    out["gnu-long-name"] = (archive([file_entry("n" * 120, DATA)], member("n" * 120, DATA, format=tarfile.GNU_FORMAT)), "Unsupported")
    out["pax-path"] = (archive([good], member("good", DATA, format=tarfile.PAX_FORMAT, pax_headers={"path": "../escape"})), "Unsupported")
    out["pax-global"] = (archive([good], tarfile.TarInfo.create_pax_global_header({"path": "../escape"}), ok), "Unsupported")

    out["bad-checksum"] = (archive([good], ok[:100] + b"0000755\0" + ok[108:]), "BadHeader")
    out["base256-size"] = (archive([good], patched(ok, 124, b"\x80" + b"\0" * 10 + b"\x08")), "BadHeader")
    out["negative-size"] = (archive([good], patched(ok, 124, b"\xff" * 12)), "BadHeader")
    out["minus-size"] = (archive([good], patched(ok, 124, b"-0000000010\0")), "BadHeader")
    out["huge-size"] = (archive([good], patched(ok, 124, b"77777777777\0")), "Unsupported")
    out["name-behind-nul"] = (archive([good], patched(ok, 5, b"evil")), "BadHeader")
    out["bytes-behind-header"] = (archive([good], patched(ok, 505, b"evil")), "BadHeader")
    out["padding"] = (archive([good], ok[:-1] + b"!"), "BadHeader")
    out["link-with-size"] = (archive([{"path": "l", "type": "link", "mode": "777", "target": "good"}],
                                     patched(member("l", type=tarfile.SYMTYPE, mode=0o777, link="good"), 124, b"00000000010\0") + DATA + b"\0" * 504), "BadHeader")
    out["file-with-target"] = (archive([good], patched(ok, 157, b"/etc")), "BadHeader")
    out["not-utf8"] = (archive([good], patched(ok, 0, b"g\xff\xfed")), "UnsafePath")

    out["cut-in-content"] = (archive([good], ok[:515], tail=b""), "Truncated")
    out["cut-in-header"] = (archive([good], ok[:300], tail=b""), "Truncated")
    out["no-end"] = (archive([good], ok, tail=b""), "Truncated")
    out["half-end"] = (archive([good], ok, tail=b"\0" * 512), "Truncated")
    out["trailing-byte"] = (archive([good], ok, tail=END + b"\0"), "TrailingData")
    out["trailing-archive"] = (archive([good], ok, tail=END + ok + END), "TrailingData")
    out["one-zero-block"] = (archive([good], ok, tail=b"\0" * 512 + member("evil", DATA) + END), "BadHeader")

    out["not-in-manifest"] = (archive([good], ok, member("hidden", DATA)), "ok")
    out["missing"] = (archive([file_entry("also", DATA), good], ok), "ok")
    out["twice"] = (archive([good], ok, ok), "ok")
    out["twice-in-manifest"] = (archive([good, good], ok, ok), "ok")
    out["other-order"] = (archive([file_entry("a", DATA), file_entry("b", DATA)], member("b", DATA), member("a", DATA)), "ok")
    out["unsorted-manifest"] = (archive([file_entry("b", DATA), file_entry("a", DATA)], member("b", DATA), member("a", DATA)), "ok")
    out["other-content"] = (archive([good], member("good", b"PAYLOAD\n")), "ok")
    out["other-mode"] = (archive([good], member("good", DATA, mode=0o755)), "ok")
    out["other-target"] = (archive([{"path": "l", "type": "link", "mode": "777", "target": "a"}],
                                   member("l", type=tarfile.SYMTYPE, mode=0o777, link="b")), "ok")
    out["other-kind"] = (archive([file_entry("x", b"")], member("x", type=tarfile.DIRTYPE)), "ok")
    out["no-parent"] = (archive([file_entry("a/b", DATA)], member("a/b", DATA)), "ok")
    out["replaces-manifest"] = (archive([file_entry(MANIFEST, DATA)], member(MANIFEST, DATA)), "ok")
    out["manifest-not-first"] = (ok + member(MANIFEST, manifest([good])) + END, "ok")
    out["no-manifest"] = (ok + END, "ok")
    out["empty"] = (b"", "Truncated")
    out["only-end"] = (END, "ok")
    return out


# ---- the rest ----

def globs():
    patterns = ["targets/*.tgz", "foo-version-?.tgz", "*.tgz", "*", "?", "*/*", "a*b*c", "*a", "a*", "?*", "**", "a/**/b",
                "a.b", "x+y", "*/a/*", "a?c/*", ""]
    paths = ["targets/foo.tgz", "targets/bar.tgz", "targets/foo.txt", "foo-version-2.tgz", "foo-version-a.tgz",
             "foo-version-alpha.tgz", "foo.tgz", "bar.tgz", "a", "ab", "abc", "aXbYc", "abcbc", "a/b", "a/b/c", "a/x/b", "axb",
             "a.b", "x+y", "xxy", "x/a/y", "x/a/y/z", "abc/", "a?c/x", "aac/x", "a/c/x", "", "/", "/a", "a/"]
    lines = []
    for p in patterns:
        rx = re.compile(glob.translate(p, recursive=False, include_hidden=True, seps="/"))
        for s in paths:
            # glob(7) works on names, and no name is empty: CPython wants one byte for a "*" that is a
            # whole part. TUF's targets are such paths too, so nothing is asked about empty parts.
            if "" in s.split("/") or "" in p.split("/"):
                continue
            lines.append(f"{p} {s} {1 if rx.match(s) else 0}\n")
    write("glob.txt", "".join(lines).encode())


def rfc8032(path):
    with open(path, encoding="utf-8") as f:
        text = f.read()
    text = text[text.index("\n7.1.  Test Vectors for Ed25519\n"):text.index("\n7.2.  Test Vectors for Ed25519ctx")]
    # Page breaks: footer, form feed, header.
    text = re.sub(r"\n+Josefsson[^\n]*\n\f?\n*RFC 8032[^\n]*\n+", "\n", text)
    lines = []
    for part in text.split("-----TEST ")[1:]:
        def field(name):
            m = re.search(name + r"[^\n]*:\n((?:[ \t]*[0-9a-f]+\n)*)", part)
            return re.sub(r"\s", "", m.group(1))
        name = part.split("\n")[0].strip().replace(" ", "-")
        lines.append(f"{name} {field('SECRET KEY')} {field('PUBLIC KEY')} {field('MESSAGE') or '-'} {field('SIGNATURE')}\n")
    if len(lines) != 5:
        sys.exit("RFC 8032: expected five vectors")
    write("rfc8032.txt", "".join(lines).encode())


def openssl(program):
    """A signed TUF document: canonical bytes by CPython, signature by OpenSSL, throwaway key."""
    seed = hashlib.sha256(b"zpkg throwaway test key").digest()
    der = bytes.fromhex("302e020100300506032b657004220420") + seed
    with tempfile.TemporaryDirectory() as tmp:
        key, msg, sig = (os.path.join(tmp, n) for n in ("key.der", "msg", "sig"))
        with open(key, "wb") as f:
            f.write(der)
        public = subprocess.run([program, "pkey", "-inform", "DER", "-in", key, "-pubout", "-outform", "DER"], check=True, stdout=subprocess.PIPE).stdout[-32:]
        k = {"keytype": "ed25519", "scheme": "ed25519", "keyval": {"public": public.hex()}}

        def canonical(v):
            return json.dumps(v, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
        keyid = hashlib.sha256(canonical(k)).hexdigest()
        role = {"keyids": [keyid], "threshold": 1}
        signed = {"_type": "root", "spec_version": "1.0.37", "version": 1, "expires": "2040-01-01T00:00:00Z", "consistent_snapshot": True,
                  "keys": {keyid: k}, "roles": {r: role for r in ("root", "timestamp", "snapshot", "targets")},
                  "x-note": "quotes \" and \\ and gr\u00fc\u00dfe"}
        with open(msg, "wb") as f:
            f.write(canonical(signed))
        subprocess.run([program, "pkeyutl", "-sign", "-keyform", "DER", "-inkey", key, "-rawin", "-in", msg, "-out", sig], check=True)
        with open(sig, "rb") as f:
            s = f.read().hex()
    write("openssl-root.json", json.dumps({"signatures": [{"keyid": keyid, "sig": s}], "signed": signed}, indent=2, ensure_ascii=False).encode())


def main():
    tar, ssl, rfc = sys.argv[1:]
    gnu(tar)
    globs()
    rfc8032(rfc)
    openssl(ssl)
    cases = hostile()
    lines = ["//! Written by tools/make-vectors.py.\n\n",
             "pub const Hostile = struct { name: []const u8, reader: []const u8, bytes: []const u8 };\n\n",
             'pub const gnu_tar = @embedFile("vectors/gnu.tar");\n', 'pub const globs = @embedFile("vectors/glob.txt");\n',
             'pub const rfc8032 = @embedFile("vectors/rfc8032.txt");\n', 'pub const openssl_root = @embedFile("vectors/openssl-root.json");\n',
             *(f'pub const {k}_fs = @embedFile("vectors/{k}.fs");\npub const {k}_files = @embedFile("vectors/{k}.txt");\n' for k in ("ext4", "ext2")),
             "\n/// What tar.Reader alone must say of each; the package reader refuses all of them.\npub const hostile = [_]Hostile{\n"]
    for name, (data, expect) in cases.items():
        write(f"hostile/{name}.tar", data)
        lines.append(f'    .{{ .name = "{name}", .reader = "{expect}", .bytes = @embedFile("vectors/hostile/{name}.tar") }},\n')
    lines.append("};\n")
    with open(os.path.join(HERE, "tests", "data.zig"), "w", encoding="utf-8") as f:
        f.writelines(lines)
    print(len(cases), "hostile archives")


main()
