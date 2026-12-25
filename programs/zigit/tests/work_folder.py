"""A folder for test repositories. Nothing in it is deleted: what a test takes out of a
repository is moved beside it, and at the end the whole folder goes to the trash."""
import os, shutil, subprocess, sys, tempfile


class WorkFolder:
    def __init__(self, name):
        self.path = tempfile.mkdtemp(prefix=name)
        self.taken = os.path.join(self.path, "discarded")
        self.count = 0
        os.mkdir(self.taken)

    def take_out(self, path):
        """Move a file, link or directory out of the way. Links are not followed."""
        self.count += 1
        os.rename(path, os.path.join(self.taken, str(self.count)))

    def done(self):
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
