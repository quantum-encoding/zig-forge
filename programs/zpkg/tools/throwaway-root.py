#!/usr/bin/env python3
"""A root for tests: drafted, signed by every root key at hand and published, with nobody looking at it.

    python3 -I tools/throwaway-root.py ZPKG-REPO REPO KEYS [SIGNERS]... [-- ROOT-OPTION...]

Every directory has to have a file THROWAWAY in it, so that this cannot be done with real keys by mistake.
KEYS is a directory of throwaway keys for a first root. SIGNERS are directories whose root*.key sign too,
as the old keys do when the keys change. The options are those of `zpkg-repo root`. Real roots are not made
like this: a person reads what sign-root shows, and each key stays on its own machine.
"""
import glob
import os
import re
import subprocess
import sys
import tempfile

args = sys.argv[1:]
more = args[args.index("--") + 1:] if "--" in args else []
tool, repo, *folders = args[:args.index("--")] if "--" in args else args
for d in folders:
    if not os.path.exists(f"{d}/THROWAWAY"):
        sys.exit(f"{d} has no file THROWAWAY: real keys sign one by one, with sign-root")
work = tempfile.mkdtemp(prefix="root-")
roots = glob.glob(f"{repo}/metadata/*.root.json")
last = max(roots, key=lambda p: int(os.path.basename(p).split(".")[0]), default=None)


def run(*a):
    p = subprocess.run([tool, *a], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if p.returncode != 0:
        sys.exit(f"zpkg-repo {a}: {p.stdout.decode()}")
    return p.stdout.decode()


at = f"{work}/0"
run("root", repo, at, "--keys", folders[0], *more)
for n, key in enumerate((k for d in folders for k in sorted(glob.glob(f"{d}/root*.key"))), 1):
    sign = ("sign-root", at, f"{work}/{n}", "--key", key, "--only", "--halves", folders[0], *(("--last", last) if last else ("--first",)))
    run(*sign, "--yes", re.search(r"--yes ([0-9a-f]{64})", run(*sign)).group(1))
    at = f"{work}/{n}"
run("publish", repo, "--root", at)
