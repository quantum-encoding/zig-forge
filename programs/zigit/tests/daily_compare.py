#!/usr/bin/env python3
"""The commands of every day, done by git and by zigit in two folders that start the same.
   daily_compare.py ZIGIT

After each step the exit status, the output where zigit means to print the same, the config
files byte for byte, and what git says of the repository have to agree."""
import os, subprocess, sys
from work_folder import WorkFolder

ZIGIT = os.path.realpath(sys.argv[1])
work = WorkFolder("zigit-daily-")
env = {"PATH": os.environ["PATH"], "GIT_CONFIG_NOSYSTEM": "1", "LC_ALL": "C",
       "GIT_AUTHOR_DATE": "1700000000 +0000", "GIT_COMMITTER_DATE": "1700000000 +0000"}
failed = passed = 0


class Side:
    def __init__(self, name, program):
        self.home = os.path.join(work.path, name)
        self.dir = os.path.join(self.home, "repo")
        os.makedirs(self.dir)
        self.program = program
        # zigit reads the dates as plain numbers.
        self.env = dict(env, HOME=self.home)
        if program != "git": self.env.update(GIT_AUTHOR_DATE="1700000000", GIT_COMMITTER_DATE="1700000000")
        subprocess.run(["git", "init", "-q", "-b", "main"], cwd=self.dir, env=self.env, check=True)

    def run(self, args, program=None, cwd=None):
        r = subprocess.run([program or self.program, *args], cwd=cwd or self.dir, env=self.env, capture_output=True)
        return r.returncode, r.stdout

    def file(self, path):
        try:
            with open(os.path.join(self.home, path), "rb") as f: return f.read()
        except FileNotFoundError: return None


sides = [Side("g", "git"), Side("z", ZIGIT)]


def same(what, a, b):
    global failed, passed
    if a == b: passed += 1
    else:
        failed += 1
        print(f"DIFFERENT {what}\n  git:   {a!r}\n  zigit: {b!r}")


def step(*args, output=True, status=True):
    a, b = (s.run(args) for s in sides)
    what = " ".join(args)
    if status: same(what + " (status)", a[0], b[0])
    if output: same(what, a[1], b[1])
    for f in ("repo/.git/config", ".gitconfig"): same(f"{what} ({f})", *(s.file(f) for s in sides))
    for q in (["rev-parse", "-q", "--verify", "HEAD"], ["ls-files", "-s"], ["status", "--porcelain=v1", "-uall"]):
        same(f"{what} (git {' '.join(q)})", *(s.run(q, "git") for s in sides))


def write(path, text, mode=None):
    for s in sides:
        p = os.path.join(s.home, path)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w", newline="") as f: f.write(text)
        if mode: os.chmod(p, mode)


def take(path):
    for s in sides: work.take_out(os.path.join(s.home, path))


# Settings
step("config", "user.name")
step("config", "--global", "user.name", "Ann Example")
step("config", "--global", "user.email", "ann@example.com")
step("config", "user.name")
step("config", "--local", "user.name")
step("config", "user.name", "Local; Name #1")
for a in (["user.name"], ["--get", "user.name"], ["get", "user.name"], ["--global", "user.name"], ["--list"], ["--list", "--global"], ["--list", "--local"]): step("config", *(a[1:] + a[:1] if a[0] == "--list" and len(a) > 1 else a))
for v in ("", " lead", "trail ", 'quo"te', "back\\slash", "tab\there", "two\nlines", "a=b", "ünï", "[x]", "'single'"): step("config", "a.value", v); step("config", "a.value")
for k in ("nodot", "a.", ".a", "a.1b", "a.b_c", "a b.c", "A.B", "x.Sub.Case.key", "x.sub.case.key", 'x.q"u\\o.key', "url.https://h.example/.insteadOf"): step("config", k, "v"); step("config", k)
step("config", "--list", "--local")
for k in ("a.value", "a.b", "a.none", "x.Sub.Case.key", "user.name"): step("config", "--unset", k)
for s in sides: os.chmod(os.path.join(s.home, ".gitconfig"), 0o600)
step("config", "--global", "core.pager", "cat")
same("permissions", *(oct(os.stat(os.path.join(s.home, ".gitconfig")).st_mode) for s in sides))
odd = ("# top\n[core]\n\trepositoryformatversion = 0\n\tbare = false ; why\n[one] k = 1\n[two]\n# only a comment\n\n[Three \"S\"]\n\tflag\n\tlong = a \\\n b\n"
       "\n[three \"S\"]\n\tagain = \"x # y\"  # z\n[dup]\n\tk = 1\n\tk = 2\n[old.Style]\n\tk = v")
for args in (["--list", "--local"], ["three.S.flag"], ["three.S.long"], ["three.S.again"], ["dup.k"], ["old.style.k"],
             ["one.k", "2"], ["one.j", "2"], ["two.k", "2"], ["three.S.new", "2"], ["three.S.flag", "no"], ["three.S.long", "no"], ["dup.k", "3"], ["old.new", "1"], ["zz.k", "1"],
             ["--unset", "one.k"], ["--unset", "three.S.again"], ["--unset", "dup.k"], ["--unset", "three.S.long"], ["core.BARE", "true"]):
    write("repo/.git/config", odd)
    step("config", *args)
write("repo/.git/config", odd.replace("\n", "\r\n"))
step("config", "core.bare")
write("repo/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n")

# Commits
step("commit", "-m", "nothing yet", output=False)
write("repo/a", "one\n"); write("repo/d/b", "two\n"); write("repo/run", "#!/bin/sh\n", 0o755)
step("status", "--short")
step("status", "-sb")
step("add", ".")
step("status", "--short", "--branch")
step("commit", "-m", "first", output=False)
step("commit", "-m", "the same again", output=False)
step("commit", "-am", "the same again", output=False)
step("commit", "--allow-empty", "-m", "empty", output=False)
write("repo/a", "one\nmore\n"); write("repo/new", "x\n"); take("repo/d/b")
step("status", "--short"); step("status", "--porcelain=v1"); step("status", "-sb"); step("status", "-s", "-b")
step("commit", "-m", "nothing staged", output=False)
for a in ([], ["HEAD"], ["--cached"], ["HEAD", "--", "a"], ["--", "a"], ["d"], ["HEAD", "d/"]): step("diff", *a)
step("commit", "-am", "changed and gone", output=False)
step("log", "--oneline"); step("log", "-2", "--oneline"); step("log", "-n1", "--oneline"); step("log", "--max-count=1", "--oneline")
for s in sides: os.chmod(os.path.join(s.dir, "a"), 0o755)
step("commit", "-a", "-m", "mode", output=False)
for s in sides: work.take_out(os.path.join(s.dir, "run")); os.symlink("nowhere", os.path.join(s.dir, "run"))
step("commit", "--all", "--message=link", "-q")
write("repo/new", "y\n")
step("add", "new"); write("repo/new", "z\n")
step("status", "-s"); step("diff"); step("diff", "HEAD"); step("diff", "--staged")
step("commit", "-m", "title", "-m", "body one\nline two", "-m", "last", output=False)
step("commit", "-qam", "rest")
step("status", "-s")
write("repo/a", "again\n")
step("config", "user.email", "local@example.com")
step("commit", "-a", "-mglued", output=False)
for s in sides: same("author", b"Ann Example <local@example.com>\n", s.run(["log", "-1", "--format=%an <%ae>"], "git")[1])
# What neither takes, or zigit does not, has to fail and not look like "no changes".
for a in (["diff", "--nonsense"], ["diff", "no-such-path"], ["status", "--nonsense"], ["commit", "--nonsense"], ["log", "--nonsense"]):
    same(f"{a} fails", *(s.run(a)[0] != 0 for s in sides))
for a in (["diff", "--stat"], ["commit", "--amend", "-m", "x"], ["commit", "-m", "x", "a"]):
    same(f"zigit refuses {a}", 129, sides[1].run(a)[0])
step("status", "-s")
# Kinds of files
write("repo/bin", "a\0b"); write("repo/empty", ""); write("repo/deep/er/x", "1\n"); write("repo/deep/y", "1\n")
for u in ([], ["-uall"], ["-uno"], ["-unormal"], ["-u"]): step("status", "-s", *u)
step("add", "deep/y", "bin", "empty")
step("status", "-s"); step("diff", "--cached")
step("commit", "-qm", "kinds")
write("repo/bin", "a\0c"); take("repo/empty"); take("repo/deep/y")
for s in sides: os.chmod(os.path.join(s.dir, "new"), 0o755); os.mkdir(os.path.join(s.dir, "deep/y"))
step("status", "-s"); step("diff")
step("config", "core.fileMode", "false")
step("status", "-s"); step("diff"); step("commit", "-qam", "no modes")
step("config", "--unset", "core.filemode")
step("status", "-s"); step("diff")
# Ahead of its remote
for s in sides:
    s.run(["update-ref", "refs/remotes/origin/main", "HEAD~2"], "git")
    for k, v in (("remote.origin.url", "x"), ("remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"), ("branch.main.remote", "origin"), ("branch.main.merge", "refs/heads/main")): s.run(["config", k, v])
step("status", "-sb")
# A name that is a commit's and a file's or folder's: asked back, but not where only a commit can stand
for s in sides:
    for b in ("both", "onefile", "only"): s.run(["branch", b, "HEAD~1"], "git")
# Each with a content of its own: git shows a file that is like a deleted one as renamed, which zigit does not.
write("repo/both/f", "in both\n"); write("repo/onefile", "one file\n"); write("repo/sub/only", "only\n")
step("add", "both", "onefile", "sub"); step("commit", "-qm", "names twice"); write("repo/both/f", "2\n")


def asked(*args, cwd=""):
    """What is said of it, too."""
    r = [subprocess.run([s.program, *args], cwd=os.path.join(s.dir, cwd), env=s.env, capture_output=True) for s in sides]
    same(f"{' '.join(args)} in /{cwd}", (r[0].returncode, r[0].stdout, r[0].stderr.replace(b"'git ", b"'zigit ")), (r[1].returncode, r[1].stdout, r[1].stderr))


for a in (["both"], ["onefile"], ["HEAD", "both"], ["both", "HEAD"], ["--cached", "both"]): asked("diff", *a)
for a in (["both"], ["--soft", "onefile"], ["--hard", "both"]): asked("reset", *a)
asked("diff", "only", cwd="sub"); asked("reset", "only", cwd="sub")
for a in (["only"], ["both", "--"], ["--", "both"], ["HEAD", "--", "both"], ["HEAD..both"], ["HEAD", "both/f"]): step("diff", *a)
step("checkout", "onefile", output=False); step("checkout", "main", "--", output=False)
step("checkout", "both", "--", output=False); step("switch", "main", output=False)
step("reset", "--soft", "both", "--", output=False); step("reset", "onefile", "--", output=False)
print(f"{passed} the same, {failed} different")
work.done()
sys.exit(failed != 0)
