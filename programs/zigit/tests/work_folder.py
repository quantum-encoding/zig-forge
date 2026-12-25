"""A folder for test repositories. Nothing in it is deleted: what a test takes out of a
repository is moved beside it, and at the end the whole folder goes to the trash.

The tests run commands that throw work away. One wrong path would be enough to do that to
somebody's files, so they run only on a machine that nobody would miss."""
import os, shutil, stat, subprocess, sys, tempfile

VARIABLE = "ZIGIT_TESTS_ON_A_THROWAWAY_MACHINE"


class WorkFolder:
    def __init__(self, name):
        if os.environ.get(VARIABLE) != "yes":
            sys.exit(f"These tests throw work away. Run them on a machine that can be thrown away itself, with {VARIABLE}=yes.")
        self.path = os.path.realpath(tempfile.mkdtemp(prefix=name))
        self.check(new=True)
        self.made = self.identity()
        self.taken = os.path.join(self.path, "discarded")
        self.count = 0
        os.mkdir(self.taken)

    def take_out(self, path):
        """Move a file, link or directory out of the way. Links are not followed."""
        self.check()
        parent = os.path.realpath(os.path.dirname(path))
        if not (parent + os.sep).startswith(self.path + os.sep) or os.path.basename(path) in ("", ".", ".."):
            sys.exit(f"{path!r} is not in the work folder {self.path!r}")
        self.count += 1
        os.rename(path, os.path.join(self.taken, str(self.count)))

    def identity(self):
        s = os.lstat(self.path)
        return s.st_dev, s.st_ino

    def check(self, new=False):
        """That the folder is the one made here, and nobody's home or a folder around one."""
        s = os.lstat(self.path)
        home = os.path.realpath(os.path.expanduser("~"))
        bad = (not os.path.isabs(self.path) or not stat.S_ISDIR(s.st_mode) or s.st_uid != os.getuid()
               or (home + os.sep).startswith(self.path + os.sep) or len(self.path.split(os.sep)) < 3
               or (os.listdir(self.path) != [] if new else self.identity() != self.made))
        if bad: sys.exit(f"{self.path!r} is not a work folder made for this run")

    def done(self):
        self.check()
        for command in (["trash"], ["gio", "trash"]):
            if shutil.which(command[0]):
                if subprocess.run([*command, self.path]).returncode == 0: return
        print(f"left in {self.path}")


def need_git_without_renames(git, work, env):
    """Older versions of git look for renames in merges even when told not to (2.47 does,
    2.54 does not). Their answers cannot be compared with zigit's."""
    d = os.path.join(work.path, "probe"); os.mkdir(d)
    run = lambda *a: subprocess.run([git, "-c", "merge.renames=false", *a], cwd=d, env=env, capture_output=True)
    def commit(message): run("add", "-A"); run("commit", "-qm", message)
    def write(name, text):
        with open(os.path.join(d, name), "w") as f: f.write(text)
    lines = "".join(f"line {n}\n" for n in range(20))
    run("init", "-qb", "main"); write("old", lines); commit("base"); run("branch", "topic")
    os.rename(os.path.join(d, "old"), os.path.join(d, "new")); commit("moved")
    run("switch", "-q", "topic"); write("old", lines + "more\n"); commit("changed")
    if run("merge-tree", "--write-tree", "main", "topic").returncode != 1:
        work.done()
        sys.exit(f"{git} looks for renames although merge.renames is false; give a newer one with --git")
