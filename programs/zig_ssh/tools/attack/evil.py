"""evil.py BIN OPENSSH SECONDS: zscp and zsftp against evil_sftp.py. Nothing outside of the target, no signal, no control characters, no end that does not come."""
import collections, os, pathlib, random, resource, shutil, subprocess, sys, tempfile, threading, time
B, O, end = pathlib.Path(sys.argv[1]).resolve(), pathlib.Path(sys.argv[2]).resolve(), time.time() + float(sys.argv[3])
D = pathlib.Path(tempfile.mkdtemp(prefix="evil.")); H = pathlib.Path(__file__).resolve().parent
for k in "host", "user": subprocess.run([O / "bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", D / k], check=True)
user = subprocess.check_output(["id", "-un"], text=True).strip(); bad, count = [], collections.Counter()
def work(n):
    port = 22100 + n; c = D / f"c{n}"
    c.write_text(f"ListenAddress 127.0.0.1\nPort {port}\nHostKey {D}/host\nPidFile none\nAuthorizedKeysFile {D}/user.pub\nStrictModes no\nPerSourcePenalties no\nMaxStartups 100\nSubsystem sftp {sys.executable} {H}/evil_sftp.py {D}/seeds{n}\n")
    q = subprocess.Popen([O / "sbin/sshd", "-D", "-e", "-f", c], stderr=subprocess.DEVNULL); time.sleep(.5)
    known = D / f"k{n}"; known.write_text(f"[127.0.0.1]:{port} " + (D / "host.pub").read_text())
    i = 0
    while time.time() < end:
        i += 1; top = D / f"w{n}"; top.mkdir(); box = top / "p/q/box"; box.mkdir(parents=True)
        opts = ["--batch", "--no-agent", "-p", str(port), "-i", D / "user", "--known-hosts", known]
        kind = random.choice(["zscp", "zscp", "zscpc", "zsftp"])
        if kind == "zsftp": argv, data = [B / "zsftp", *opts, "-b", f"{user}@127.0.0.1"], random.choice([b"get -r x\n", b"ls\nls -l\nls -l a\ncd a\npwd\nget *\n", b"get -r *\nls */x\n"])
        else: argv, data = [B / "zscp", *opts, "-r", *(["-c"] if kind == "zscpc" else []), f"{user}@127.0.0.1:" + random.choice(["x", "*", "a*", "."]), random.choice(["t", "."])], b""
        p = subprocess.Popen([str(a) for a in argv], cwd=box, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env={"HOME": str(top / "p"), "USER": user},
            preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_AS, (1 << 30, 1 << 30)))
        try: out, err = p.communicate(data, timeout=25)
        except subprocess.TimeoutExpired: p.kill(); out, err = p.communicate(); bad.append(("SLOW", kind, open(f"{D}/seeds{n}").read().split()[-1], err[-300:]))
        count[(kind, p.returncode)] += 1; count[err[-60:].split(b":")[-1].strip()[:50]] += 1
        outside = [str(x) for x in top.rglob("*") if box not in x.parents and x not in (box, top / "p", top / "p/q")] + [x for x in ("/tmp/evil-out", "/tmp/out") if os.path.lexists(x)]
        links = [str(x) for x in box.rglob("*") if x.is_symlink()]
        special = [str(x) for x in box.rglob("*") if x.lstat().st_mode & 0o7000]
        if p.returncode < 0 and p.returncode != -9 or outside or links or special or any(ch < 32 and ch not in (10, 9) for ch in out + err) or b"panic" in err:
            bad.append((kind, p.returncode, outside, links, special, open(f"{D}/seeds{n}").read().split()[-1], err[-500:], out[-200:]))
        subprocess.run(["chmod", "-R", "u+rwx", top]); shutil.rmtree(top)
    q.kill()
ts = [threading.Thread(target=work, args=(n,)) for n in range(16)]; [t.start() for t in ts]; [t.join() for t in ts]
print(sum(v for k, v in count.items() if isinstance(k, tuple)), "runs"); [print(v, k) for k, v in count.most_common(24)]
print(len(bad), "BAD"); [print(b) for b in bad[:12]]
