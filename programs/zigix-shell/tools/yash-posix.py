#!/usr/bin/env python3
"""Run the POSIX part of the Yash test suite (tests/*-p.tst) against a shell, on Linux.

    yash-posix.py --work DIR --shell SHELL [--jobs N] [--limit SECONDS] [--expect FILE] [test...]

The suite is GPL-2.0 and is not part of this repository: it is fetched into DIR, checked
against the SHA-256 below and built there (a C compiler and make are needed), because its
runner is itself a script for yash. With --expect, the failures must be exactly those the
file lists. Counts are of the suite's own result lines.
"""
import argparse, collections, concurrent.futures, glob, hashlib, os, re, shutil, signal, subprocess, sys, tarfile, urllib.request

VERSION = "2.62"
URL = f"https://github.com/magicant/yash/releases/download/{VERSION}/yash-{VERSION}.tar.gz"
SHA256 = "4ee4871dd041fe73e269351d68c1fccecfc892d99ef125473c30335f6df0d3ee"


def prepare(work, jobs):
    src = os.path.join(work, f"yash-{VERSION}")
    if not os.path.exists(os.path.join(src, "tests", "ptwrap")):
        os.makedirs(work, exist_ok=True)
        tar = os.path.join(work, f"yash-{VERSION}.tar.gz")
        if not os.path.exists(tar):
            urllib.request.urlretrieve(URL, tar)
        with open(tar, "rb") as f:
            got = hashlib.sha256(f.read()).hexdigest()
        if got != SHA256:
            sys.exit(f"{tar}: SHA-256 is {got}, not {SHA256}")
        with tarfile.open(tar) as t:
            t.extractall(work, filter="data")
        subprocess.run(["./configure", "--disable-lineedit", "--disable-nls", "--disable-doc"], cwd=src, check=True, stdout=subprocess.DEVNULL)
        subprocess.run(["make", f"-j{jobs}", "yash"], cwd=src, check=True, stdout=subprocess.DEVNULL)
        subprocess.run(["make", "ptwrap", "checkfg", "resetsig"], cwd=os.path.join(src, "tests"), check=True, stdout=subprocess.DEVNULL)
    return src


def one(src, run, shell, test, limit):
    with open(os.path.join(run, test), errors="replace") as f:
        tty = "%REQUIRETTY%" in f.read()
    cmd = (["./ptwrap"] if tty else []) + ["./resetsig", os.path.join(src, "yash"), "./run-test.sh", shell, test]
    env = {**os.environ, "LANG": "C.UTF-8"}
    p = subprocess.Popen(cmd, cwd=run, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    try:
        p.wait(limit)
        return None
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        p.wait()
        return test


def main():
    a = argparse.ArgumentParser()
    a.add_argument("--work", required=True)
    a.add_argument("--shell", required=True)
    a.add_argument("--jobs", type=int, default=4)
    a.add_argument("--limit", type=int, default=400, help="seconds for one file")
    a.add_argument("--expect")
    a.add_argument("tests", nargs="*")
    o = a.parse_args()
    work = os.path.abspath(o.work)
    src = prepare(work, o.jobs)
    shell = os.path.abspath(o.shell)
    run = os.path.join(work, "run-" + re.sub(r"\W", "_", shell))
    os.makedirs(run, exist_ok=True)
    for old in glob.glob(os.path.join(glob.escape(run), "*.trs")):
        os.unlink(old)
    for pat in ("*-p.tst", "*.sh", "ptwrap", "checkfg", "resetsig"):
        for f in glob.glob(os.path.join(glob.escape(src), "tests", pat)):
            shutil.copy2(f, run)
    tests = o.tests or sorted(os.path.basename(f) for f in glob.glob(os.path.join(glob.escape(run), "*-p.tst")))
    with concurrent.futures.ThreadPoolExecutor(o.jobs) as ex:
        late = [t for t in ex.map(lambda t: one(src, run, shell, t, o.limit), tests) if t]
    n = collections.Counter()
    bad = []
    for t in tests:
        path = os.path.join(run, t[:-4] + ".trs")
        if not os.path.exists(path):
            continue
        with open(path, errors="replace") as f:
            for l in f:
                if l.startswith("%%% "):
                    n[re.match(r"%%% (\w+(\[\w+\])?)", l).group(1)] += 1
                    if l.startswith("%%% ERROR"):
                        bad.append(re.sub(r"^%%% ERROR\[(\w+)\]: ", r"\1 ", l.strip()))
    print(f"{len(tests)} files, {n['START']} tests: {n['OK[PASSED]']} passed, {len(bad)} not as required, "
          f"{n['OK[FAILED_AS_EXPECTED]']} failed as the suite expects, {n['SKIPPED']} skipped")
    for t in late:
        print(f"out of time: {t}")
    if o.expect:
        with open(o.expect) as f:
            want = {l.strip() for l in f if l.strip() and not l.startswith("#")}
        want = {w for w in want if w.split()[1].split(":")[0] in tests}
        for x in sorted(set(bad) - want):
            print("new failure:", x)
        for x in sorted(want - set(bad)):
            print("no longer fails:", x)
        return 1 if late or set(bad) != want else 0
    for x in bad:
        print(x)
    return 1 if late or bad else 0


if __name__ == "__main__":
    sys.exit(main())
