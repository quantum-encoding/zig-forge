#!/usr/bin/env python3
"""What libarchive or CPython finds in an archive, one line for each entry, in the form that
src/listing.zig gives:

    KIND MODE UID GID UNAME GNAME SIZE SECONDS.NANOSECONDS SHA256 NAME LINK

usage: judge.py libarchive|tarfile FILE...     prints "== NAME" before each, and "!! WHY" where
                                               the judge stops
"""
import ctypes, ctypes.util, hashlib, sys, tarfile

EMPTY = "-"


def esc(b):
    if b is None or b == b"":
        return EMPTY
    return "".join(chr(c) if 0x21 <= c <= 0x7E and c != 0x5C else "\\x%02x" % c for c in b)


def line(kind, mode, uid, gid, uname, gname, size, sec, ns, sha, name, link):
    return "%s %o %d %d %s %s %d %d.%09d %s %s %s" % (kind, mode, uid, gid, esc(uname), esc(gname), size, sec, ns, sha or EMPTY, esc(name), esc(link))


def libarchive(path):
    la = ctypes.CDLL(ctypes.util.find_library("archive"))
    P, I64 = ctypes.c_void_p, ctypes.c_int64
    for f, res, args in (
        ("archive_read_new", P, []), ("archive_read_support_format_tar", ctypes.c_int, [P]), ("archive_read_support_format_cpio", ctypes.c_int, [P]),
        ("archive_read_support_format_zip_seekable", ctypes.c_int, [P]), ("archive_read_support_filter_all", ctypes.c_int, [P]),
        ("archive_read_open_filename", ctypes.c_int, [P, ctypes.c_char_p, ctypes.c_size_t]), ("archive_read_next_header", ctypes.c_int, [P, ctypes.POINTER(P)]),
        ("archive_read_data", ctypes.c_ssize_t, [P, P, ctypes.c_size_t]), ("archive_error_string", ctypes.c_char_p, [P]), ("archive_read_free", ctypes.c_int, [P]),
        ("archive_entry_pathname", ctypes.c_char_p, [P]), ("archive_entry_symlink", ctypes.c_char_p, [P]), ("archive_entry_hardlink", ctypes.c_char_p, [P]),
        ("archive_entry_uname", ctypes.c_char_p, [P]), ("archive_entry_gname", ctypes.c_char_p, [P]), ("archive_entry_filetype", ctypes.c_uint, [P]),
        ("archive_entry_perm", ctypes.c_uint, [P]), ("archive_entry_uid", I64, [P]), ("archive_entry_gid", I64, [P]), ("archive_entry_size", I64, [P]),
        ("archive_entry_mtime", I64, [P]), ("archive_entry_mtime_nsec", ctypes.c_long, [P]),
    ):
        getattr(la, f).restype, getattr(la, f).argtypes = res, args
    a = la.archive_read_new()
    la.archive_read_support_format_tar(a)
    la.archive_read_support_format_cpio(a)
    la.archive_read_support_format_zip_seekable(a)
    out, why = [], None
    if la.archive_read_open_filename(a, path.encode(), 65536) != 0:
        why = "open"
    e, buf = P(), ctypes.create_string_buffer(65536)
    while why is None:
        r = la.archive_read_next_header(a, ctypes.byref(e))
        if r == 1:
            break
        if r < 0:  # a warning is taken for a refusal
            why = (la.archive_error_string(a) or b"?").decode(errors="replace")
            break
        hard = la.archive_entry_hardlink(e)
        kind = "hard_link" if hard else {0o100000: "file", 0o120000: "symlink", 0o040000: "dir", 0o020000: "char_device", 0o060000: "block_device", 0o010000: "fifo", 0o140000: "socket"}.get(la.archive_entry_filetype(e), "other")
        size, sha, n = 0, hashlib.sha256(), 0
        while kind == "file":
            n = la.archive_read_data(a, buf, len(buf))
            if n <= 0:
                break
            sha.update(buf.raw[:n])
            size += n
        if n < 0:
            why = (la.archive_error_string(a) or b"?").decode(errors="replace")
            break
        out.append(line(kind, la.archive_entry_perm(e), la.archive_entry_uid(e), la.archive_entry_gid(e), la.archive_entry_uname(e), la.archive_entry_gname(e), size,
                        la.archive_entry_mtime(e), la.archive_entry_mtime_nsec(e), sha.hexdigest() if kind == "file" else None,
                        (la.archive_entry_pathname(e) or b"").rstrip(b"/") or b"/", hard or la.archive_entry_symlink(e)))
    la.archive_read_free(a)
    return out, why


def python(path):
    kinds = {b"0": "file", b"\0": "file", b"7": "file", b"S": "file", b"1": "hard_link", b"2": "symlink", b"3": "char_device", b"4": "block_device", b"5": "dir", b"6": "fifo"}
    out = []
    enc = lambda s: s.encode("utf-8", "surrogateescape")
    try:
        with tarfile.open(path, "r:", encoding="utf-8", errors="surrogateescape") as t:
            for m in t:
                kind, sha = kinds.get(m.type, "other"), None
                if kind == "file":
                    h, f = hashlib.sha256(), t.extractfile(m)
                    while b := f.read(65536):
                        h.update(b)
                    sha = h.hexdigest()
                # As a float the time has lost digits. The record has them.
                text = m.pax_headers.get("mtime", str(int(m.mtime)))
                s, _, f = text.partition(".")
                sec, ns = int(s), int((f + "0" * 9)[:9])
                if text.startswith("-") and ns:
                    sec, ns = sec - 1, 10**9 - ns
                out.append(line(kind, m.mode & 0o7777, m.uid, m.gid, enc(m.uname), enc(m.gname), m.size if kind == "file" else 0, sec, ns, sha, enc(m.name).rstrip(b"/") or b"/", enc(m.linkname) if kind in ("symlink", "hard_link") else None))
    except Exception as e:
        return out, "%s: %s" % (type(e).__name__, e)
    return out, None


if __name__ == "__main__":
    judge = {"libarchive": libarchive, "tarfile": python}[sys.argv[1]]
    for path in sys.argv[2:]:
        out, why = judge(path)
        print("==", path.rsplit("/", 1)[-1])
        for x in out:
            print(x)
        if why:
            print("!!", why)
