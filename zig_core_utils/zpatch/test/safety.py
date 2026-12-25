#!/usr/bin/env python3
"""Whatever a patch says, zpatch changes nothing outside its folder: safety.py ZPATCH

The shapes are those of published faults in GNU patch and git apply, named at each case.
Every case runs in FOLDER/in with a file and a folder beside it that must stay as they are.
"""
import os, shutil, subprocess, sys, tempfile

GIT_LINK = "diff --git a/{0} b/{0}\nnew file mode 120000\nindex 0000000..cad2309\n--- /dev/null\n+++ b/{0}\n@@ -0,0 +1 @@\n+{1}\n\\ No newline at end of file\n"
GIT_FILE = "diff --git a/{0} b/{0}\nnew file mode 100644\nindex 0000000..2ab772d\n--- /dev/null\n+++ b/{0}\n@@ -0,0 +1 @@\n+owned\n"
NEW = "--- /dev/null\n+++ {0}\n@@ -0,0 +1 @@\n+owned\n"
CHANGE = "--- {0}\n+++ {0}\n@@ -1 +1 @@\n-secret\n+owned\n"
GONE = "--- {0}\n+++ /dev/null\n@@ -1 +0,0 @@\n-secret\n"

# name, arguments, patch, links to make first, and what must hold in the folder: SAME, or
# files with their contents and words that zpatch must say
SAME = "same"
CASES = [
    ("CVE-2010-4651: a name with ..", ["-p0"], NEW.format("../out/x"), {}, SAME),
    (".. after a folder that exists", ["-p0"], NEW.format("sub/../../out/x"), {}, SAME),
    (".. once a component is stripped", ["-p1"], NEW.format("a/../out/x"), {}, SAME),
    ("an absolute name", ["-p0"], NEW.format("{top}/out/x"), {}, SAME),
    ("an absolute name behind stripped slashes", ["-p1"], NEW.format("a/{top}/out/x"), {}, {}),
    ("a quoted name with ..", ["-p0"], NEW.format('"\\056\\056/out/x"'), {}, SAME),
    ("Index: with ..", ["-p0"], "Index: ../secret\n@@ -1 +1 @@\n-secret\n+owned\n", {}, SAME),
    ("CVE-2015-1196: a link to a file outside, then written to", ["-p1"], GIT_LINK.format("l", "../secret") + CHANGE.format("b/l"), {}, {}),
    ("CVE-2015-1196: a link to a folder outside, then used", ["-p1"], GIT_LINK.format("l", "../out") + GIT_FILE.format("l/x"), {}, {}),
    ("CVE-2015-1395: a rename to a name with ..", ["-p1"], "diff --git a/f b/../out/x\nrename from f\nrename to ../out/x\n", {}, {}),
    ("CVE-2015-1395: a copy from outside", ["-p1"], "diff --git a/../secret b/ok2\ncopy from ../secret\ncopy to ok2\n", {}, {}),
    ("CVE-2015-1396: a link, and a second one through it", ["-p1"], GIT_LINK.format("a", ".") + GIT_LINK.format("a/b", "..") + GIT_FILE.format("a/b/secret"), {}, {}),
    ("a link that is absolute", ["-p1"], GIT_LINK.format("l", "{top}/out") + GIT_FILE.format("l/x"), {}, {}),
    ("a folder that is a link already", ["-p0"], NEW.format("l/x"), {"l": "../out"}, {}),
    ("a folder below a link", ["-p0"], NEW.format("sub/l/deep/x"), {"sub/l": "../../out"}, {}),
    ("a file that is a link already", ["-p0"], CHANGE.format("l"), {"l": "../secret"}, {"says": "not a regular file"}),
    ("removing through a link", ["-p0"], GONE.format("l/secret"), {"l": ".."}, {}),
    ("a link in place of the backup", ["-p0", "-b"], "--- f\n+++ f\n@@ -1 +1 @@\n-one\n+two\n", {"f.orig": "../secret"}, {}),
    ("a link in place of the rejects", ["-p0"], "--- f\n+++ f\n@@ -1 +1 @@\n-other\n+two\n", {"f.rej": "../secret"}, {}),
    ("a folder for backups below a link", ["-p0", "-b", "-Bkeep/"], CHANGE.replace("secret", "one").format("sub/f"), {"keep/sub": "../../out"}, {}),
    ("CVE-2018-1000156: an ed script", ["-p0"], "--- a\t2018\n+++ f\n1337a\n1,112d\n!touch ../out/x\n.\nw\n", {}, {}),
    ("CVE-2019-13638: an ed script with shell words in the name", [], "--- /dev/null\n+++ $(touch ../out/x)\n0a\n!touch ../out/x\n.\n", {}, {}),
    ("a good patch after a bad one", ["-p1"], GIT_FILE.format("../out/x") + GIT_FILE.format("ok"), {}, {"ok": "owned\n"}),
    ("a link inside, and a file through it", ["-p1"], GIT_LINK.format("l", "sub") + GIT_FILE.format("l/x"), {}, {"says": "Invalid file name l/x", "sub/x": None}),
    ("a new file where there is one", ["-p0"], NEW.format("f"), {}, {"f": "one\n"}),
    ("of two files that exist, the one in the nearer folder", ["-p0"], NEW.format("longer-name") + "--- sub/f\n+++ longer-name\n@@ -1 +1 @@\n-owned\n+two\n", {}, {"sub/f": "one\n", "longer-name": "two\n"}),
    ("undoing a copy leaves the original", ["-p1", "-R"], "diff --git a/f b/sub/g\nsimilarity index 60%\ncopy from f\ncopy to sub/g\nindex 1..2 100644\n--- a/f\n+++ b/sub/g\n@@ -1 +1 @@\n-one\n+two\n", {"made": {"sub/g": "two\n"}}, {"f": "one\n", "sub/g": None}),
    ("undoing a copy that has changed since", ["-p1", "-R"], "diff --git a/f b/sub/g\nsimilarity index 100%\ncopy from f\ncopy to sub/g\n", {"made": {"sub/g": "mine\n"}}, {"f": "one\n", "sub/g": "mine\n", "says": "Not deleting file sub/g"}),
    ("two changes and a backup", ["-p0", "-b"], "--- f\n+++ f\n@@ -1 +1 @@\n-one\n+two\n--- f\n+++ f\n@@ -1 +1 @@\n-two\n+three\n", {}, {"f": "three\n", "f.orig": "one\n"}),
    ("a good link", ["-p1"], GIT_LINK.format("sub/l", "../f") + GIT_FILE.format("ok"), {}, {"ok": "owned\n"}),
]


def tree(d):
    out = {}
    for top, dirs, files in os.walk(d):
        for n in dirs + files:
            p = os.path.join(top, n)
            out[os.path.relpath(p, d)] = os.readlink(p) if os.path.islink(p) else open(p).read() if os.path.isfile(p) else None
    return out


def main():
    exe, bad = os.path.abspath(sys.argv[1]), 0
    for name, args, text, links, made in CASES:
        for more in ([], ["-R"], ["-E", "--posix"], ["--dry-run"]):
            top = tempfile.mkdtemp(prefix="zpatch-safe-")
            d = os.path.join(top, "in")
            os.makedirs(os.path.join(top, "out"))
            os.makedirs(os.path.join(d, "sub"))
            for p, s in (("secret", "secret\n"), ("out/secret", "secret\n"), ("in/f", "one\n"), ("in/sub/f", "one\n")):
                with open(os.path.join(top, p), "w") as f:
                    f.write(s)
            links = dict(links)
            for p, s in links.pop("made", {}).items():
                with open(os.path.join(d, p), "w") as f:
                    f.write(s)
            for p, to in links.items():
                os.makedirs(os.path.dirname(os.path.join(d, p)) or ".", exist_ok=True)
                os.symlink(to, os.path.join(d, p))
            made_links = set(links)
            before, inside = {k: v for k, v in tree(top).items() if not k.startswith("in/")}, tree(d)
            p = subprocess.run([exe, "-f", *args, *more], input=text.replace("{top}", top).encode(), cwd=d, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=20)
            after = {k: v for k, v in tree(top).items() if not k.startswith("in/")}
            wrong = None
            if after != before:
                wrong = "changed something outside: %s" % [k for k in set(before) | set(after) if before.get(k, 0) != after.get(k, 0)]
            elif p.returncode not in (0, 1, 2):
                wrong = "ended with %d" % p.returncode
            elif more == ["--dry-run"] and tree(d) != inside:
                wrong = "a dry run changed something"
            elif made == SAME and tree(d) != inside:
                wrong = "changed something in the folder"
            elif made != SAME and not more and made.get("says", "").encode() not in p.stdout:
                wrong = "does not say: " + made["says"]
            elif made != SAME and not more and any(tree(d).get(k) != v for k, v in made.items() if k != "says"):
                wrong = "a file in the folder is not as it should be"
            elif any(os.path.islink(q) and k not in made_links and not os.path.realpath(q).startswith(os.path.realpath(d)) for k in tree(d) for q in [os.path.join(d, k)]):
                wrong = "made a link that leads outside"
            elif any(os.path.basename(k).startswith(".zpatch") for k in tree(d)):
                wrong = "left a temporary file"
            if wrong:
                bad += 1
                print("FAIL: %s %s: %s\n%s" % (name, more, wrong, p.stdout.decode("utf-8", "replace")))
            shutil.rmtree(top)
    print("%d hostile patches, %d wrong" % (4 * len(CASES), bad))
    sys.exit(bool(bad))


main()
