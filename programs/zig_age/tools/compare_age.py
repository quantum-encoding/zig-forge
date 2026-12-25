"""Compares zage with age: compare_age.py AGE_DIR ZAGE_DIR WORKDIR. The first two hold age and
age-keygen, zage and zage-keygen; WORKDIR has to be new. Every case runs with both, in a
directory of its own, and has to end with the same exit code, standard output, files and file
modes, and with an error, a warning or neither on standard error. Then each reads what the
other wrote. The keys are made here and thrown away."""
import concurrent.futures, os, pty, random, re, select, shutil, signal, subprocess, sys, time

age_dir, zage_dir, work = map(os.path.abspath, sys.argv[1:4])
os.mkdir(work)
os.umask(0o022)
TOOLS = {"age": {"AGE": age_dir + "/age", "KEYGEN": age_dir + "/age-keygen"},
         "zage": {"AGE": zage_dir + "/zage", "KEYGEN": zage_dir + "/zage-keygen"}}
failures = count = 0

def fail(what, *detail):
    global failures
    failures += 1
    print("FAIL", what, *detail, flush=True)

def run(argv, cwd, stdin=b"", env={}, typed=None, tty_in=False, tty_out=False):
    """typed: lines for the prompts, given one at a time when a prompt shows up on the terminal
    that the program gets. Returns code, stdout, stderr, what the terminal showed."""
    e = {k: v for k, v in os.environ.items() if not k.startswith("AGE_")} | env
    if typed is None and not tty_out:
        # No terminal at all, not even /dev/tty.
        given = {"input": stdin} if isinstance(stdin, bytes) else {"stdin": stdin}
        p = subprocess.run(argv, cwd=cwd, **given, capture_output=True, env=e, start_new_session=True, timeout=60)
        return p.returncode, p.stdout, p.stderr, b""
    master, slave = pty.openpty()
    def own():
        import fcntl, termios
        fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
    p = subprocess.Popen(argv, cwd=cwd, stdin=slave if tty_in else subprocess.PIPE, stdout=slave if tty_out else subprocess.PIPE,
                         stderr=subprocess.PIPE, env=e, start_new_session=True, preexec_fn=own, pass_fds=(slave,))
    os.close(slave)
    if not tty_in:
        try: p.stdin.write(stdin); p.stdin.close()
        except BrokenPipeError: pass
    shown, out, err, asked = b"", b"", b"", 0
    typed = list(typed or [])
    streams = {master: "tty", p.stderr.fileno(): "err"}
    if not tty_out: streams[p.stdout.fileno()] = "out"
    if tty_in and stdin: os.write(master, stdin)
    end = time.time() + 60
    while time.time() < end and streams:
        ready, _, _ = select.select(list(streams), [], [], 0.2)
        for fd in ready:
            try: data = os.read(fd, 65536)
            except OSError: data = b""
            if not data: del streams[fd]; continue
            if streams[fd] == "tty": shown += data
            elif streams[fd] == "err": err += data
            else: out += data
        prompts = len(re.findall(rb"(?:Enter|Confirm) passphrase[^\r\n]*: ", shown))
        if prompts > asked:
            asked = prompts
            time.sleep(0.05)
            os.write(master, typed.pop(0) if typed else b"\x03")
        if p.poll() is not None and set(streams.values()) <= {"tty"} and not ready: break
    if p.poll() is None:
        if time.time() >= end: p.kill(); fail("hangs", argv)
        p.wait()
    os.close(master)
    return p.returncode, out, err, shown

def tree(d):
    r = {}
    for base, dirs, files in os.walk(d):
        for f in files:
            path = os.path.join(base, f)
            s = os.lstat(path)
            r[os.path.relpath(path, d)] = (oct(s.st_mode), open(path, "rb").read() if os.path.isfile(path) else None)
    return r

def case(name, *args, tool="AGE", random_files=(), random_out=False, stderr=None, code=None, stdin_file=None, only_code=False, **kw):
    """random_files: files whose content differs from run to run. only_code: age leaves a file or
    a header behind where zage does not."""
    global count
    count += 1
    seen = {}
    for who, tools in TOOLS.items():
        d = f"{work}/{count}-{who}"
        shutil.copytree(base, d, symlinks=True)
        argv = [tools[tool], *args]
        if stdin_file: kw["stdin"] = open(f"{d}/{stdin_file}", "rb")
        rc, out, err, shown = run(argv, d, **kw)
        t = tree(d)
        for f in random_files:
            if f in t: t[f] = (t[f][0], "random")
        kind = "error" if b"error:" in err or b"not defined" in err or b"needs an argument" in err or b"invalid boolean" in err or b"bad flag" in err else "warning" if b"warning:" in err else "usage" if b"Usage:" in err else "key" if b"Public key:" in err else "" if not err else "other"
        seen[who] = (rc, "random" if random_out else out, t, kind)
        if stderr and stderr not in err: fail(name, who, "stderr has no", stderr, err[:300])
        if code is not None and rc != code: fail(name, who, "exit", rc, err[:300])
        if who == "zage" and b"panic" in err: fail(name, "panic", err[:600])
        shutil.rmtree(d)
    if only_code: seen = {who: (s[0], b"", {}, s[3]) for who, s in seen.items()}
    if seen["age"] != seen["zage"]:
        for i, part in enumerate(["exit code", "stdout", "files", "stderr"]):
            a, z = seen["age"][i], seen["zage"][i]
            if part == "files": a, z = ({k: v for k, v in x.items() if y.get(k) != v} for x, y in ((a, z), (z, a)))
            if a != z: fail(name, part, str(a)[:200], "|", str(z)[:200])

# Files for every case, made by age.
base = work + "/base"
os.makedirs(base + "/dir")
def sh(cmd, **kw): return subprocess.run(cmd, cwd=base, check=True, capture_output=True, **kw).stdout
A, K = TOOLS["age"]["AGE"], TOOLS["age"]["KEYGEN"]
open(base + "/input", "wb").write(b"some text\n")
open(base + "/empty", "wb").close()
open(base + "/binary", "wb").write(bytes(range(256)))
for n in ("classic", "other"): sh([K, "-pq=false", "-o", n + ".txt"])
for n in ("pq", "pq2"): sh([K, "-o", n + ".txt"])
for n in ("classic", "other", "pq", "pq2"): sh([K, "-y", "-o", n + ".pub", n + ".txt"])
classic, pq = (open(f"{base}/{n}.pub").read().strip() for n in ("classic", "pq"))
for n in ("classic", "pq"):
    sh([A, "-R", n + ".pub", "-o", n + ".age", "input"])
    sh([A, "-a", "-R", n + ".pub", "-o", n + ".asc", "input"])
    sh([A, "-R", n + ".pub", "-o", n + "-empty.age", "empty"])
    sh([A, "-R", n + ".pub", "-o", n + "-binary.age", "binary"])
bad = bytearray(open(base + "/pq.age", "rb").read()); bad[-1] ^= 1
open(base + "/bad.age", "wb").write(bad)
big = random.Random(1).randbytes(200000)
sh([A, "-R", "pq.pub", "-o", "big.age"], input=big)
b = bytearray(open(base + "/big.age", "rb").read()); b[-100] ^= 1
open(base + "/bigbad.age", "wb").write(b)
open(base + "/cut.age", "wb").write(b[:100000])
open(base + "/comments.txt", "w").write("# a comment\r\n\r\n" + open(base + "/classic.txt").read().replace("\n", "\r\n"))
open(base + "/two.txt", "w").write(open(base + "/pq2.txt").read() + open(base + "/pq.txt").read())
open(base + "/broken.txt", "w").write("AGE-SECRET-KEY-1QQQQ\n")
open(base + "/longline.pub", "w").write("a" * 9000 + "\n")
open(base + "/latin.pub", "wb").write(b"\xe9\n")
open(base + "/unknown.age", "w").write("age-encryption.org/v1\n-> X\n\n--- " + "A" * 43 + "\n" + "a" * 40)
open(base + "/v2.age", "w").write("age-encryption.org/v2\n-> X\n\n--- " + "A" * 43 + "\n" + "a" * 40)
os.symlink("input", base + "/link"); os.symlink("dir", base + "/dirlink"); os.symlink("nothing", base + "/dangling")
shutil.copy(base + "/input", base + "/dir/input")
os.chmod(base + "/pq2.txt", 0o644)
assert run([A, "-p", "-o", "pass.age", "input"], base, typed=[b"password\n"] * 2)[0] == 0
assert run([A, "-p", "-a", "-o", "keys.age", "pq.txt"], base, typed=[b"secret\n"] * 2)[0] == 0
assert run([A, "-p", "-o", "notkeys.age", "input"], base, typed=[b"secret\n"] * 2)[0] == 0

for n, pw in (("ssh", ""), ("sshpw", "secret")): sh(["ssh-keygen", "-q", "-t", "ed25519", "-N", pw, "-C", "a comment", "-f", n])
sh(["ssh-keygen", "-q", "-t", "ecdsa", "-N", "", "-f", "ecdsa"])
for n in ("ssh", "sshpw"): sh([A, "-R", n + ".pub", "-o", n + ".age", "input"])
sh([A, "-R", "ssh.pub", "-R", "sshpw.pub", "-R", "classic.pub", "-o", "mixed.age", "input"])
ssh_key = open(base + "/ssh.pub").read().strip()
open(base + "/github.pub", "w").write("# keys\n" + ssh_key + "\n" + open(base + "/ecdsa.pub").read())

out = dict(random_files=["out"])
# Options.
case("no arguments")
case("help", "-h", code=0); case("help 2", "--help", code=0)
case("unknown option", "-x", "input", code=2); case("option without value", "-d", "-o", code=2)
case("boolean with value", "-d=true", "-i", "pq.txt", "pq.age"); case("boolean with a bad value", "-d=maybe", code=2)
case("two dashes", "--decrypt", "--identity=pq.txt", "--output=out", "pq.age"); case("one dash, long", "-decrypt", "-identity", "pq.txt", "pq.age")
case("--", "-d", "-i", "pq.txt", "--", "pq.age"); case("-", "-d", "-i", "pq.txt", "-", stdin=open(base + "/pq.age", "rb").read())
case("options after the input", "pq.age", "-d", "-i", "pq.txt"); case("two inputs", "-r", pq, "input", "empty")
case("no combined options", "-di", "pq.txt", "pq.age", code=2); case("---", "---d", code=2)
for a in (["-e"], ["-a"], ["-p"], ["-r", pq], ["-R", "pq.pub"]): case(f"-d {a[0]}", "-d", *a, "-i", "pq.txt", "pq.age", code=1)
for a in (["-r", pq], ["-R", "pq.pub"], ["-i", "pq.txt"]): case(f"-p {a[0]}", "-e", "-p", *a, "input", code=1)
case("-i without -e", "-i", "pq.txt", "input", stderr=b"did you forget"); case("no recipients", "input", stderr=b"missing recipients")
case("no recipients, -e", "-e", "input", code=1)
# Encryption: that it can be read is seen further down.
case("encrypt", "-r", pq, "-o", "out", "input", **out, code=0); case("encrypt, classic", "-r", classic, "-o", "out", "input", **out, code=0)
case("encrypt to stdout", "-r", pq, "input", random_out=True, code=0); case("from stdin", "-r", pq, stdin=b"abc", random_out=True, code=0)
case("encrypt with identity", "-e", "-i", "two.txt", "-o", "out", "input", **out, code=0)
case("kinds mixed", "-r", pq, "-r", classic, "-o", "out", "input", code=1); case("the same recipient twice", "-r", pq, "-r", pq, "-o", "out", "input", **out, stderr=b"duplicate")
case("bad recipient", "-r", "age1abc", "-o", "out", "input", code=1); case("unknown recipient", "-r", "BAD", "-o", "out", "input", code=1)
case("bad checksum", "-r", classic[:-1] + "q", "-o", "out", "input", code=1); case("upper case", "-r", classic.upper(), "input", code=1)
case("github", "-r", "github:x", "input", code=1); case("identity as recipient", "-r", open(base + "/classic.txt").read().split("\n")[2], "input", code=1)
for f in ("classic.txt", "empty", "missing", "latin.pub", "longline.pub", "dir", "input"): case("recipients file " + f, "-R", f, "-o", "out", "input", code=1)
case("recipients from stdin", "-R", "-", "-o", "out", "input", stdin=(pq + "\n").encode(), **out, code=0); case("stdin twice", "-R", "-", "-o", "out", stdin=(pq + "\n").encode(), code=1)
case("missing input", "-r", pq, "-o", "out", "missing", code=1); case("directory as input", "-r", pq, "-o", "out", "dir", code=1, only_code=True)
case("output in a missing directory", "-r", pq, "-o", "x/out", "input", code=1); case("output is a directory", "-r", pq, "-o", "dir", "input", code=1)
# Decryption.
for n in ("classic", "pq"):
    for f in (".age", ".asc", "-empty.age", "-binary.age"):
        case("decrypt " + n + f, "-d", "-i", n + ".txt", n + f, code=0); case("decrypt to file " + n + f, "-d", "-i", n + ".txt", "-o", "out", n + f, code=0)
    case("wrong identity " + n, "-d", "-i", "other.txt", "-o", "out", n + ".age", code=1); case("no identity " + n, "-d", "-o", "out", n + ".age", stderr=b"not passphrase-encrypted")
case("several identity files", "-d", "-i", "other.txt", "-i", "two.txt", "pq.age", code=0); case("twice the same identity file", "-d", "-i", "pq.txt", "-i", "pq.txt", "pq.age", stderr=b"duplicate")
case("comments and CR LF", "-d", "-i", "comments.txt", "classic.age", code=0); case("identity from stdin", "-d", "-i", "-", "pq.age", stdin=open(base + "/pq.txt", "rb").read(), code=0)
for f in ("broken.txt", "pq.pub", "empty", "missing", "input", "dir"): case("identity file " + f, "-d", "-i", f, "-o", "out", "pq.age", code=1)
case("damaged, new output", "-d", "-i", "pq.txt", "-o", "out", "bad.age", stderr=b"failed to decrypt and authenticate"); case("damaged, existing output", "-d", "-i", "pq.txt", "-o", "binary", "bad.age", code=1)
case("damaged later", "-d", "-i", "pq.txt", "-o", "out", "bigbad.age", code=1); case("damaged later, stdout", "-d", "-i", "pq.txt", "bigbad.age", code=1); case("cut off", "-d", "-i", "pq.txt", "-o", "out", "cut.age", code=1)
case("large", "-d", "-i", "pq.txt", "-o", "out", "big.age", code=0)
for f in ("input", "empty", "unknown.age", "v2.age", "missing", "dir"): case("no age file: " + f, "-d", "-i", "pq.txt", "-o", "out", f, code=1)
case("empty content, output cannot be made", "-d", "-i", "pq.txt", "-o", "x/out", "pq-empty.age", code=1)
crlf = open(base + "/pq.asc", "rb").read().replace(b"\n", b"\r\n")
case("armor with CR LF", "-d", "-i", "pq.txt", stdin=crlf, code=0); case("spaces around the armor", "-d", "-i", "pq.txt", stdin=b" \n\t\r\n" + crlf + b"\n \n", code=0)
case("PowerShell, CR LF", "-d", "-i", "pq.txt", stdin=open(base + "/pq.age", "rb").read().replace(b"\n", b"\r\n"), stderr=b"PowerShell")
case("PowerShell, UTF-16", "-d", "-i", "pq.txt", stdin=b"\xff\xfe" + open(base + "/pq.age", "rb").read().decode("latin1").encode("utf-16-le"), stderr=b"PowerShell")
# The output is one of the inputs.
same = dict(stderr=b"input and output file are the same", code=1)
case("same file", "-r", pq, "-o", "input", "input", **same); case("same, other name", "-r", pq, "-o", "./dir/../input", "input", **same)
case("same through a link", "-r", pq, "-o", "link", "input", **same); case("same through a linked directory", "-r", pq, "-o", "dirlink/input", "dir/input", **same)
case("over the identity", "-d", "-i", "pq.txt", "-o", "pq.txt", "pq.age", **same); case("over the recipients", "-R", "pq.pub", "-o", "pq.pub", "input", **same)
case("same from stdin", "-r", pq, "-o", "input", stdin_file="input", **same); case("same identity from stdin", "-d", "-i", "-", "-o", "pq.txt", "pq.age", stdin_file="pq.txt", **same)
case("dangling link", "-d", "-i", "pq.txt", "-o", "dangling", "pq.age", code=0); case("other existing file", "-d", "-i", "pq.txt", "-o", "binary", "pq.age", code=0)
case("identity from a pipe", "-d", "-i", "/dev/stdin", "pq.age", stdin=open(base + "/pq.txt", "rb").read(), code=0)
# Passphrases.
P = [b"password\n"]
case("passphrase", "-p", "-o", "out", "input", typed=P * 2, **out, code=0); case("passphrases differ", "-p", "-o", "out", "input", typed=[b"a\n", b"b\n"], stderr=b"didn't match")
case("made-up passphrase", "-p", "-o", "out", "input", typed=[b"\n"], **out, code=0)
case("decrypt with passphrase", "-d", "pass.age", typed=P, code=0); case("wrong passphrase", "-d", "-o", "out", "pass.age", typed=[b"x\n"], stderr=b"incorrect passphrase")
case("passphrase with a correction", "-d", "pass.age", typed=[b"passz\x7fword\n"], code=0); case("identity for a passphrase file", "-d", "-i", "pq.txt", "pass.age", stderr=b"file is passphrase-encrypted")
case("no terminal", "-d", "pass.age", stderr=b"could not read passphrase"); case("no terminal, encrypt", "-p", "-o", "out", "input", code=1)
case("content from stdin", "-d", stdin=open(base + "/pass.age", "rb").read(), typed=P, code=0)
case("encrypted identity", "-d", "-i", "keys.age", "pq.age", typed=[b"secret\n"], code=0); case("encrypted identity, wrong passphrase", "-d", "-i", "keys.age", "pq.age", typed=[b"x\n"], code=1)
case("encrypted identity not needed", "-d", "-i", "pq.txt", "-i", "keys.age", "pq.age", code=0); case("encrypted identity of another", "-d", "-i", "keys.age", "classic.age", typed=[b"secret\n"], stderr=b"didn't match file's recipients")
case("encrypted, but no identity", "-d", "-i", "notkeys.age", "pq.age", typed=[b"secret\n"], code=1); case("identity encrypted to a key", "-d", "-i", "pq.age", "pq.age", stderr=b"not with a passphrase")
case("encrypt to an encrypted identity", "-e", "-i", "keys.age", "-o", "out", "input", typed=[b"secret\n"], **out, code=0)
# SSH keys.
case("ssh", "-R", "ssh.pub", "-o", "out", "input", **out, code=0); case("ssh argument", "-r", ssh_key, "-o", "out", "input", **out, code=0); case("ssh without a comment", "-r", ssh_key.rsplit(" ", 2)[0], "-o", "out", "input", **out, code=0)
case("ssh with others", "-r", classic, "-R", "ssh.pub", "-o", "out", "input", **out, code=0); case("ssh with post-quantum", "-r", pq, "-R", "ssh.pub", "-o", "out", "input", code=1)
case("other SSH keys are left out", "-R", "github.pub", "-o", "out", "input", **out, stderr=b"ignoring unsupported SSH key", code=0); case("only other SSH keys", "-R", "ecdsa.pub", "-o", "out", "input", code=1)
case("ssh key cut off", "-r", ssh_key[:60], "input", code=1); case("ssh private key as recipients file", "-R", "ssh", "input", code=1); case("ecdsa identity", "-d", "-i", "ecdsa", "ssh.age", code=1)
case("decrypt with ssh", "-d", "-i", "ssh", "ssh.age", code=0); case("encrypt to the ssh identity", "-e", "-i", "ssh", "-o", "out", "input", **out, code=0)
case("ssh, mixed", "-d", "-i", "ssh", "mixed.age", code=0); case("ssh, public key as identity", "-d", "-i", "ssh.pub", "ssh.age", code=1)
case("ssh, encrypted", "-d", "-i", "sshpw", "sshpw.age", typed=[b"secret\n"], code=0); case("ssh, wrong passphrase", "-d", "-i", "sshpw", "sshpw.age", typed=[b"x\n"], code=1)
case("ssh, encrypted, another's file", "-d", "-i", "sshpw", "ssh.age", code=1); case("ssh, passphrase not needed", "-d", "-i", "sshpw", "-i", "ssh", "ssh.age", code=0); case("encrypt to an encrypted ssh key", "-e", "-i", "sshpw", "-o", "out", "input", **out, code=0)
# Terminals.
case("binary to a terminal", "-r", pq, "input", tty_out=True, stderr=b"refusing to output binary"); case("decrypted binary to a terminal", "-d", "-i", "pq.txt", "pq-binary.age", tty_out=True, stderr=b"refusing to output binary")
case("text to a terminal", "-d", "-i", "pq.txt", "pq.age", tty_out=True, code=0); case("binary to a terminal, forced", "-d", "-i", "pq.txt", "-o", "-", "pq-binary.age", tty_out=True, code=0)
case("armor to a terminal", "-a", "-r", pq, "input", tty_out=True, code=0)
case("armor typed", "-d", "-i", "pq.txt", stdin=open(base + "/pq.asc", "rb").read(), tty_in=True, typed=[], code=0)
# The policy.
for req in ("YES", "ALLOW_ONLY_DECRYPT", "ALLOW_INSECURE", "NO", ""):
    for warn in ("", "VERBOSE", "SILENCE_I_KNOW_ITS_NOT_SAFE", "1"):
        env = {"AGE_PQC_REQUIRED": req, "AGE_PQC_WARNINGS": warn}
        for n in ("classic", "pq"):
            case(f"policy {req} {warn} encrypt {n}", "-R", n + ".pub", "-o", "out", "input", env=env, **out); case(f"policy {req} {warn} decrypt {n}", "-d", "-i", n + ".txt", "-o", "out", n + ".age", env=env)
# age-keygen.
kg = dict(tool="KEYGEN", random_out=True)
case("keygen", **kg, code=0); case("keygen to a file", "-o", "out", tool="KEYGEN", **out, code=0); case("keygen -pq=false", "-pq=false", "-o", "out", tool="KEYGEN", **out, code=0)
case("keygen over a file", "-o", "input", tool="KEYGEN", code=1); case("keygen with an argument", "x", tool="KEYGEN", code=1); case("keygen -h", "-h", tool="KEYGEN", code=0)
for f in ("classic.txt", "pq.txt", "two.txt", "comments.txt"): case("keygen -y " + f, "-y", f, tool="KEYGEN", code=0)
for f in ("empty", "input", "missing", "pq.pub", "keys.age"): case("keygen -y " + f, "-y", f, tool="KEYGEN", code=1)
case("keygen -y -o", "-y", "-o", "out", "pq.txt", tool="KEYGEN", code=0); case("keygen -y, stdin", "-y", tool="KEYGEN", stdin=open(base + "/pq.txt", "rb").read(), code=0); case("keygen -y -pq", "-y", "-pq", "pq.txt", tool="KEYGEN", code=1)

# Each reads the other's.
made = f"{work}/made"; os.mkdir(made)
for who, tools in TOOLS.items():
    for kind, flags in (("pq", []), ("classic", ["-pq=false"])):
        subprocess.run([tools["KEYGEN"], *flags, "-o", f"{made}/{who}-{kind}.txt"], check=True, capture_output=True)
        text = open(f"{made}/{who}-{kind}.txt").read()
        if not re.fullmatch(r"# created: \d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(Z|[+-]\d\d:\d\d)\n# public key: age1\w+\nAGE-SECRET-KEY-[\w-]+\n", text): fail("key file", who, kind)
r = random.Random(2)
exchanges = [(writer, reader, armor, key, r.randbytes(size))
    for size in (0, 1, 15, 47, 48, 49, 65535, 65536, 65537, 131072, 131073, 1000003)
    for writer, reader in (("age", "zage"), ("zage", "age")) for armor in ([], ["-a"])
    for key in (*(f"{made}/{owner}-{kind}.txt" for owner in TOOLS for kind in ("pq", "classic")), base + "/ssh")]

def exchange(x):
    writer, reader, armor, key, data = x
    rc, sealed, err, _ = run([TOOLS[writer]["AGE"], "-e", "-i", key, *armor], made, stdin=data)
    if rc: return fail("exchange", writer, err)
    rc, plain, err, _ = run([TOOLS[reader]["AGE"], "-d", "-i", key], made, stdin=sealed)
    if rc or plain != data: fail("exchange", writer, reader, len(data), armor, key, err)

with concurrent.futures.ThreadPoolExecutor(os.cpu_count()) as pool: list(pool.map(exchange, exchanges))
exchanged = len(exchanges)
for writer, reader in (("age", "zage"), ("zage", "age")):
    pw = "pässword €".encode() + b"\n"
    f = f"{made}/{writer}-pass"
    if run([TOOLS[writer]["AGE"], "-p", "-o", f], made, stdin=b"abc", typed=[pw, pw])[0]: fail("passphrase", writer)
    if run([TOOLS[reader]["AGE"], "-d", f], made, typed=[pw])[1] != b"abc": fail("passphrase exchange", writer)
    exchanged += 1
print(f"{count} cases compared, {exchanged} files exchanged, {failures} failures")
sys.exit(failures > 0)
