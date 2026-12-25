#!/usr/bin/env python3
"""Make ext4.fs and ext2.fs, with their .txt, in a new directory, with e2fsprogs.

    python3 -I tools/make-images.py E2FSPROGS_SBIN NEW_DIRECTORY

They are regular files of 2 MB; no device is touched. mke2fs fills them, e2fsck indexes the
directories, and debugfs says which blocks each file has. The .txt lists path, size, SHA-256 (CPython),
first and last block, and is the same every time; the images differ in their inodes' change times.
tests/vectors has a copy of one run.
"""
import hashlib
import os
import struct
import subprocess
import sys
import tempfile

sbin, out_dir = sys.argv[1], os.path.abspath(sys.argv[2])
ENV = {"PATH": "/usr/bin:/bin", "E2FSPROGS_FAKE_TIME": "1000000000", "SOURCE_DATE_EPOCH": "1000000000",
       "MKE2FS_CONFIG": "/dev/null", "E2FSCK_CONFIG": "/dev/null"}
KINDS = {
    "ext4": (4096, "2M", 120, "none,64bit,metadata_csum,extent,flex_bg,dir_index,filetype,sparse_super,large_file,huge_file,dir_nlink,extra_isize"),
    "ext2": (1024, "1500K", 700, "none,dir_index,filetype,sparse_super,large_file"),
}


def tool(name, *args, codes=(0,)):
    p = subprocess.run([os.path.join(sbin, name), *args], env=ENV, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode not in codes:
        sys.exit(f"{name}: exit {p.returncode}: {p.stderr.decode()}{p.stdout.decode()}")
    return p.stdout.decode()


def contents(block, holes):
    files = {
        "zpkg/state.0": b"\1" * 4096,
        "zpkg/state.1": b"\2" * 4096,
        "zpkg/store/1-base-1.0.0/boot/kernel": bytes(i * 7 % 251 for i in range(50000)),
        "zpkg/store/2-base-2.0.0/boot/kernel": bytes(i * 11 % 241 for i in range(61000)),
        "empty": b"",
        # A file that reads as a directory in which "root" is inode 2.
        "posing": struct.pack("<IHBB", 2, block, 4, 2) + b"root" + b"\0" * (block - 12),
        # Every other block is a hole: more extents than an inode has room for, and in ext2 blocks
        # behind two levels of pointers.
        "holes": b"".join((b"\0" if i % 2 else bytes([65 + i % 26])) * block for i in range(holes)) + b"end",
    }
    for i in range(200):
        files[f"many/a-file-with-a-name-of-some-length-{i:04}"] = b""
    return files


def main():
    os.mkdir(out_dir)
    for kind, (block, size, holes, features) in KINDS.items():
        files = contents(block, holes)
        img = os.path.join(out_dir, kind + ".fs")
        with tempfile.TemporaryDirectory() as tree:
            for path, data in files.items():
                full = os.path.join(tree, path)
                os.makedirs(os.path.dirname(full), exist_ok=True)
                with open(full, "wb") as f:
                    f.write(data)
            os.symlink("zpkg", os.path.join(tree, "link"))
            for top, dirs, names in os.walk(tree, topdown=False):
                for n in names + dirs:
                    os.utime(os.path.join(top, n), (1e9, 1e9), follow_symlinks=False)
            tool("mke2fs", "-q", "-b", str(block), "-I", "256", "-N", "256", "-m", "0",
                 "-U", "5a504b47-0000-4000-8000-000000000001",
                 "-E", "hash_seed=5a504b47-0000-4000-8000-000000000002,root_owner=0:0", "-O", features, "-d", tree, img, size)
        tool("e2fsck", "-fyD", img, codes=(0, 1))
        tool("e2fsck", "-fn", img)

        def block_of(path, n):
            return tool("debugfs", "-R", f"bmap {path} {n}", img).split()[0]
        with open(os.path.join(out_dir, kind + ".txt"), "x", encoding="utf-8") as f:
            for path, data in files.items():
                if path.startswith("many/") and not path.endswith("0"):
                    continue
                first, last = (block_of(path, 0), block_of(path, (len(data) - 1) // block)) if data else ("0", "0")
                f.write(f"{path} {len(data)} {hashlib.sha256(data).hexdigest()} {first} {last}\n")


main()
