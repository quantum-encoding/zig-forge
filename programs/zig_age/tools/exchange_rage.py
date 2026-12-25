"""Files between zage and rage, in both directions: exchange_rage.py RAGE_DIR ZAGE_DIR WORKDIR.
The first two hold rage and rage-keygen, zage and zage-keygen; WORKDIR has to be new. The keys
are made here and thrown away."""
import concurrent.futures, os, pty, random, select, subprocess, sys, time

rage_dir, zage_dir, work = map(os.path.abspath, sys.argv[1:4])
os.mkdir(work)
RAGE, ZAGE = rage_dir + "/rage", zage_dir + "/zage"
r = random.Random(3)
failures = count = 0

def sh(argv, data=b""):
    env = {k: v for k, v in os.environ.items() if not k.startswith("AGE_")}
    p = subprocess.run(argv, cwd=work, input=data, capture_output=True, env=env, timeout=120, start_new_session=True)
    return p.returncode, p.stdout, p.stderr

def typing(argv, passphrase):
    """Types the passphrase whenever the terminal shows a prompt."""
    env = os.environ | {"PINENTRY_PROGRAM": "", "TERM": "dumb"}
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(work)
        os.execve(argv[0], argv, env)
    shown, answered, end = b"", 0, time.time() + 60
    while time.time() < end:
        if select.select([fd], [], [], 0.3)[0]:
            try: data = os.read(fd, 4096)
            except OSError: break
            if not data: break
            shown += data
        elif len(shown) > answered and shown.rstrip().endswith(b":"):
            os.write(fd, passphrase + b"\n")
            answered = len(shown) + 2
    else: os.kill(pid, 9)
    os.close(fd)
    return os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]), shown

def check(good, *what):
    global failures, count
    count += 1
    if not good: failures += 1; print("FAIL", *what, flush=True)

def must(argv):
    code, out, err = sh(argv)
    if code: sys.exit(f"{argv}: {err}")
    return out

must([rage_dir + "/rage-keygen", "-o", "rage.txt"])
if b"\nAGE-SECRET-KEY-PQ-1" not in open(work + "/rage.txt", "rb").read(): sys.exit("rage-keygen makes other keys now")
must([zage_dir + "/zage-keygen", "-pq=false", "-o", "zage.txt"])
must(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", "ssh"])
to = {k: must([zage_dir + "/zage-keygen", "-y", k + ".txt"]).decode().strip() for k in ("rage", "zage")}
to["ssh"] = open(work + "/ssh.pub").read().strip()
key = {"rage": "rage.txt", "zage": "zage.txt", "ssh": "ssh"}

def exchange(x):
    writer, reader, k, armor, data = x
    code, sealed, err = sh([writer, *armor, "-r", to[k]], data)
    if code: return check(False, "write", writer, k, err)
    code, plain, err = sh([reader, "-d", "-i", key[k]], sealed)
    check(code == 0 and plain == data, writer, "to", reader, k, armor, len(data), err)

todo = [(a, b, k, armor, r.randbytes(n)) for a, b in ((RAGE, ZAGE), (ZAGE, RAGE)) for k in to for armor in ([], ["-a"])
        for n in (0, 1, 47, 48, 49, 65535, 65536, 65537, 131072, 1000003)]
with concurrent.futures.ThreadPoolExecutor(4) as pool: list(pool.map(exchange, todo))

# rage-keygen makes post-quantum keys, which go with no others.
data = r.randbytes(100_000)
for a in (RAGE, ZAGE): check(sh([a, "-r", to["rage"], "-r", to["zage"]], data)[0] != 0, a, "mixes keys")

# One file for both classic keys, read with each.
for a, b in ((RAGE, ZAGE), (ZAGE, RAGE)):
    code, sealed, err = sh([a, "-r", to["zage"], "-r", to["ssh"]], data)
    check(code == 0, a, "for both keys", err)
    for k in ("zage", "ssh"):
        code, plain, err = sh([b, "-d", "-i", key[k]], sealed)
        check(code == 0 and plain == data, a, "to", b, "both, read with", k, err)

# Passphrases, and what is damaged or cut off.
open(work + "/input", "wb").write(data)
for a, b, n in ((RAGE, ZAGE, "1"), (ZAGE, RAGE, "2")):
    code, shown = typing([a, "-p", "-o", "p" + n, "input"], b"correct horse")
    check(code == 0, a, "-p", shown)
    code, shown = typing([b, "-d", "-o", "q" + n, "p" + n], b"correct horse")
    check(code == 0 and open(f"{work}/q{n}", "rb").read() == data, b, "-d with a passphrase", shown)
    code, sealed, err = sh([a, "-r", to["zage"]], data)
    for what, bad in (("cut", sealed[:-1]), ("cut to a chunk", sealed[:-(100_000 - 65536 + 16)]), ("longer", sealed + b"x"),
                      ("damaged", sealed[:-1] + bytes([sealed[-1] ^ 1]))):
        code, plain, err = sh([b, "-d", "-i", "zage.txt"], bad)
        check(code != 0 and data.startswith(plain), b, "accepts", what)
print(f"{count} checks, {failures} failures")
sys.exit(failures != 0)
