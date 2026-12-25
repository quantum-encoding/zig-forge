"""Breaks the code in one place at a time and says which tests notice:
mutate.py ZIG WORKDIR [JOBS [PATTERN]]. WORKDIR has to be new.

Every check that refuses input ("if (...) return error.") is switched off, and the changes
of mutations.txt are made: file, text and new text, separated by " ==> "."""
import concurrent.futures as cf, os, re, shutil, subprocess, sys, threading

zig, work = sys.argv[1], os.path.abspath(sys.argv[2])
jobs = int(sys.argv[3]) if len(sys.argv) > 3 else 4
pattern = re.compile(sys.argv[4] if len(sys.argv) > 4 else "")
root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")

FILES = ["bech32", "wrap", "header", "armor", "x25519", "hybrid", "scrypt", "ssh_ed25519", "file"]

KEYS = {"ssh-key": "openssh/ed25519_1", "ssh-key-pw": "openssh/ed25519_1_pw", "ssh-key.pub": "openssh/ed25519_1.pub", "ssh-key-gcm": "keygen/ed25519_gcm", "ssh-key-gcm.pub": "keygen/ed25519_gcm.pub"}

def checks(name):
    path = f"{root}/src/{name}.zig"
    text = open(path).read()
    for m in re.finditer(r"\) return error\.(\w+)", text):
        depth, i = 0, m.start()
        while True:
            depth += {")": 1, "(": -1}.get(text[i], 0)
            if depth == 0: break
            i -= 1
        if text[i - 3:i] != "if ": continue
        cond = text[i + 1:m.start()]
        yield name, text.count("\n", 0, i) + 1, " ".join(cond.split()) + " -> " + m[1], text[:i + 1] + "false and (" + cond + ")" + text[m.start():]

def chosen():
    for l in open(root + "/tools/mutations.txt"):
        if not l.strip() or l[0] == "#": continue
        name, old, new = (x.replace("<LF>", "\n") for x in l.rstrip("\n").split(" ==> "))
        text = open(f"{root}/src/{name}.zig").read()
        assert text.count(old) == 1, (name, old, text.count(old))
        yield name, text.count("\n", 0, text.index(old)) + 1, f"{old} => {new}", text.replace(old, new)

os.mkdir(work)
local = threading.local()
ids = iter(range(1000))

def attempt(m):
    name, line, what, text = m
    if not hasattr(local, "dir"):
        local.dir = f"{work}/{next(ids)}"
        shutil.copytree(root, local.dir, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
    path = f"{local.dir}/src/{name}.zig"
    before = open(path).read()
    open(path, "w").write(text)
    # With safety checks `undefined` overwrites the stack too, and would hide what `secret` leaves.
    cmd = [zig, "test", "-OReleaseFast" if name == "secret" else "-OReleaseSafe", "-fllvm"]
    for d in ["ml_kem", "ssh_key_file", "vectors", "guard", "hpke-pq", "spec-hybrid-key", "age140"]: cmd += ["--dep", d]
    cmd += ["-Mroot=src/tests.zig", f"-Mml_kem={root}/../zig-quantum-encryption/src/ml_kem_api.zig", f"-Mssh_key_file={root}/../zig_ssh/src/key_file.zig", "-Mvectors=testdata/vectors.zig", "-Mguard=tools/guard.zig", "-Mhpke-pq=testdata/hpke-pq-mlkem768x25519.json", "-Mspec-hybrid-key=testdata/spec-hybrid-key.txt", "-Mage140=testdata/age-1.4.0/files.zig", "--cache-dir", local.dir + "/.zig-cache"]
    for n, f in KEYS.items():
        cmd[4:4] = ["--dep", n]
        cmd.append(f"-M{n}={root}/../zig_ssh/testdata/{f}")
    try:
        r = subprocess.run(cmd, cwd=local.dir, capture_output=True, encoding="utf-8", errors="replace", timeout=400)
        out = r.stdout + r.stderr
        if r.returncode == 0: verdict = "SURVIVED"
        elif "error: " in out and "...FAIL" not in out and "panic" not in out and "tests" not in out and "/tests" not in out:
            verdict = "BUILD " + out[:300].replace("\n", " ")
        else:
            t = re.findall(r"\d+/\d+ (?:\w+\.test\.)?(.*?)\.\.\.(?!OK)", out)
            verdict = "; ".join(dict.fromkeys(x for x in t)) or "crash"
    except subprocess.TimeoutExpired:
        verdict = "endless"
    open(path, "w").write(before)
    return name, line, what, verdict

todo = [m for n in FILES for m in checks(n)] + list(chosen())
todo = [m for m in todo if pattern.search(f"{m[0]}:{m[1]} {m[2]}")]
survived = 0
with cf.ThreadPoolExecutor(jobs) as pool:
    for name, line, what, verdict in pool.map(attempt, todo):
        survived += verdict == "SURVIVED"
        print(f"{name}:{line} | {what} | {verdict}", flush=True)
print(f"{len(todo)} mutations, {survived} survived")
