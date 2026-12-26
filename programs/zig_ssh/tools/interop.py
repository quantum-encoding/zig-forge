#!/usr/bin/env python3
"""Our programs against OpenSSH and asyncssh, on 127.0.0.1.

interop.py BIN_DIR OPENSSH_PREFIX [-k TEXT]

An ordinary user, high ports, and a HOME and keys made for this run: nothing is read from or
written to ~/.ssh. Tests that need asyncssh are skipped, by name, without it.
"""
import argparse, atexit, os, pathlib, pty, re, select, shutil, signal, socket, subprocess, sys, tempfile, termios, threading, time, fcntl, struct

p = argparse.ArgumentParser()
p.add_argument("bin", type=pathlib.Path); p.add_argument("openssh", type=pathlib.Path); p.add_argument("-k", default="")
a = p.parse_args()
BIN, O = a.bin.resolve(), a.openssh.resolve()
D = pathlib.Path(tempfile.mkdtemp(prefix="zig-ssh-interop.")).resolve()
HOME = D / "home"; HOME.mkdir()
USER = os.environ.get("USER") or subprocess.check_output(["id", "-un"], text=True).strip()
ENV = {"HOME": str(HOME), "USER": USER, "PATH": os.environ["PATH"], "TERM": "xterm-256color"}
procs = []
atexit.register(lambda: [q.kill() for q in procs if q.poll() is None])


def run(argv, input=b"", env=None, timeout=60, **kw):
    r = subprocess.run([str(x) for x in argv], input=input, capture_output=True, env={**ENV, **(env or {})}, timeout=timeout, **kw)
    return r.returncode, r.stdout, r.stderr.decode(errors="replace")


def spawn(argv, log, env=None):
    q = subprocess.Popen([str(x) for x in argv], stdout=open(D / log, "wb"), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, env={**ENV, **(env or {})})
    procs.append(q)
    return q


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def wait_port(port):
    for _ in range(100):
        try:
            socket.create_connection(("127.0.0.1", port), 1).close()
            return
        except OSError:
            time.sleep(0.05)
    raise RuntimeError("no server")


def keygen(name, *extra, passphrase=""):
    subprocess.run([O / "bin/ssh-keygen", "-q", "-t", "ed25519", "-N", passphrase, "-C", name, "-f", D / name, *extra], check=True)
    return D / name


host, user = keygen("host"), keygen("user")
other = keygen("other")
locked = keygen("locked", "-a", "4", passphrase="open sesame")
locked_gcm = keygen("locked_gcm", "-a", "4", "-Z", "aes256-gcm@openssh.com", passphrase="open sesame")
(D / "authorized").write_text("".join((D / f"{k}.pub").read_text() for k in ("user", "locked", "locked_gcm")))


def sshd(*options, key=host):
    port = free_port()
    config = D / f"sshd.{port}"
    config.write_text("\n".join([f"ListenAddress 127.0.0.1", f"Port {port}", f"HostKey {key}", "PidFile none", f"AuthorizedKeysFile {D}/authorized",
        "StrictModes no", "PasswordAuthentication no", "KbdInteractiveAuthentication no", f"Subsystem sftp {O}/libexec/sftp-server", "LogLevel DEBUG1", *options]) + "\n")
    spawn([O / "sbin/sshd", "-D", "-e", "-f", config], f"sshd.{port}.log")
    wait_port(port)
    return port


def known(port, key=host, name="known"):
    f = D / f"{name}.{port}"
    f.write_text(f"[127.0.0.1]:{port} " + " ".join((key.parent / (key.name + ".pub")).read_text().split()[:2]) + "\n")
    return f


def zssh(port, *args, key=user, hosts=None, **kw):
    return run([BIN / "zssh", "--batch", "--no-agent", "-p", port, "-i", key, "--known-hosts", hosts or known(port), f"{USER}@127.0.0.1", *args], **kw)


class Terminal:
    """A program on a pseudo-terminal."""
    def __init__(self, argv, env=None, size=(24, 80)):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", *size, 0, 0))
            os.execvpe(str(argv[0]), [str(x) for x in argv], {**ENV, **(env or {})})
        self.out = b""

    def expect(self, text, timeout=20):
        end = time.time() + timeout
        while text not in self.out:
            if not select.select([self.fd], [], [], max(0, end - time.time()))[0]:
                raise AssertionError(f"no {text!r} in {self.out[-600:]!r}")
            try:
                more = os.read(self.fd, 65536)
            except OSError:
                more = b""
            if not more:
                raise AssertionError(f"ended without {text!r}: {self.out[-600:]!r}")
            self.out += more
        at = self.out.index(text) + len(text)
        seen, self.out = self.out[:at], self.out[at:]
        return seen

    def type(self, text):
        os.write(self.fd, text)

    def resize(self, rows, cols):
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

    def finish(self, timeout=20):
        end = time.time() + timeout
        while time.time() < end:
            if select.select([self.fd], [], [], 0.05)[0]:
                try:
                    self.out += os.read(self.fd, 65536)
                except OSError:
                    pass
            pid, st = os.waitpid(self.pid, os.WNOHANG)
            if pid:
                os.close(self.fd)
                return os.waitstatus_to_exitcode(st)
        os.kill(self.pid, signal.SIGKILL)
        raise AssertionError(f"does not end: {self.out[-600:]!r}")


tests = []
def test(f):
    tests.append(f)
    return f


def eq(got, want):
    if got != want:
        raise AssertionError(f"{str(got)[:900]} instead of {str(want)[:300]}")


def has(text, part):
    if part not in text:
        raise AssertionError(f"no {part!r} in {text[-900:]!r}")


@test
def command_output_and_status():
    port = sshd()
    eq(zssh(port, "echo out; echo err >&2; exit 7"), (7, b"out\n", "err\n"))
    eq(zssh(port, "cat", input=b"in\x00\xffput")[:2], (0, b"in\x00\xffput"))
    eq(zssh(port, "true")[0], 0)
    code, _, err = zssh(port, "kill -TERM $$")
    eq(code, 255); has(err, "signal TERM")


@test
def algorithms():
    for kex in ("mlkem768x25519-sha256", "curve25519-sha256", "curve25519-sha256@libssh.org"):
        for cipher in ("chacha20-poly1305@openssh.com", "aes256-gcm@openssh.com"):
            port = sshd(f"KexAlgorithms {kex}", f"Ciphers {cipher}")
            eq(zssh(port, "echo ok")[:2], (0, b"ok\n"))
            log = (D / f"sshd.{port}.log").read_text()
            has(log, f"kex: algorithm: {kex}"); has(log, f"cipher: {cipher}")
    port = sshd("KexAlgorithms ecdh-sha2-nistp256")
    code, _, err = zssh(port, "echo ok")
    eq(code, 255); has(err, "none of the algorithms")


@test
def much_data_both_ways_with_new_keys():
    port = sshd("RekeyLimit 1M")
    data = os.urandom(1 << 20) * 24
    code, out, err = zssh(port, "cat", input=data)
    eq((code, len(out), out == data, err), (0, len(data), True, ""))
    if (D / f"sshd.{port}.log").read_text().count("rekey") < 10:
        raise AssertionError("the server changed no keys")


@test
def keys_with_a_passphrase():
    port = sshd()
    for k in (locked, locked_gcm):
        t = Terminal([BIN / "zssh", "--no-agent", "-p", port, "-i", k, "--known-hosts", known(port), f"{USER}@127.0.0.1", "echo in"])
        t.expect(b"assphrase"); t.type(b"wrong\n")
        t.expect(b"Wrong. Passphrase"); t.type(b"open sesame\n")
        t.expect(b"in\r\n"); eq(t.finish(), 0)
        code, _, err = zssh(port, "true", key=k)
        eq(code, 255); has(err, "has a passphrase")


@test
def a_key_the_server_does_not_know():
    code, out, err = zssh(sshd(), "echo in", key=other)
    eq((code, out), (255, b"")); has(err, "not logged in")


@test
def agent():
    sock = D / "agent.sock"
    q = spawn([O / "bin/ssh-agent", "-D", "-a", sock], "agent.log")
    while not sock.exists():
        time.sleep(0.02)
    env = {"SSH_AUTH_SOCK": str(sock)}
    subprocess.run([O / "bin/ssh-keygen", "-q", "-t", "rsa", "-N", "", "-f", D / "rsa"], check=True)
    for k in ("rsa", "other", "user"):
        eq(run([O / "bin/ssh-add", "-q", D / k], env=env)[0], 0)
    port = sshd()
    argv = [BIN / "zssh", "--batch", "-p", port, "--known-hosts", known(port), f"{USER}@127.0.0.1", "echo in"]
    eq(run(argv, env=env)[:2], (0, b"in\n"))
    eq(run([O / "bin/ssh-add", "-q", "-D"], env=env)[0], 0)
    eq(run(argv, env=env)[0], 255)
    q.kill()


@test
def host_keys():
    port = sshd()
    f = D / "fresh" / "known_hosts"
    argv = [BIN / "zssh", "--no-agent", "-p", port, "-i", user, "--known-hosts", f, f"{USER}@127.0.0.1", "echo in"]
    # Unknown: nothing goes on without a yes.
    code, out, err = run([argv[0], "--batch", *argv[1:]])
    eq((code, out, f.exists()), (255, b"", False)); has(err, "is not known")
    fingerprint = subprocess.check_output([O / "bin/ssh-keygen", "-lf", D / "host.pub"], text=True).split()[1].encode()
    t = Terminal(argv); t.expect(fingerprint); t.expect(b"Type yes"); t.type(b"no\n"); eq(t.finish(), 255); eq(f.exists(), False)
    t = Terminal(argv); t.expect(b"Type yes"); t.type(b"yes\n"); t.expect(b"in\r\n"); eq(t.finish(), 0)
    # OpenSSH reads what was written, and it is enough the next time.
    has(subprocess.check_output([O / "bin/ssh-keygen", "-F", f"[127.0.0.1]:{port}", "-f", f], text=True), "found: line 1")
    eq(run([argv[0], "--batch", *argv[1:]])[:2], (0, b"in\n"))
    # Changed: no option and no answer gets past it.
    f.write_text(known(port, key=other, name="wrong").read_text())
    before = f.read_bytes()
    for extra in ([], ["--accept-new"], ["--batch"], ["--batch", "--accept-new"]):
        t = Terminal([argv[0], *extra, *argv[1:]])
        t.expect(b"STOP"); t.expect(fingerprint)
        eq(t.finish(), 255)
        eq(b"in\r\n" in t.out or b"Type yes" in t.out, False)
    eq(f.read_bytes(), before)
    # Revoked.
    f.write_text("@revoked * " + (D / "host.pub").read_text() + known(port).read_text())
    code, _, err = run([argv[0], "--accept-new", *argv[1:]])
    eq(code, 255); has(err, "revoked")
    # Hashed by ssh-keygen.
    f.write_text(known(port).read_text())
    eq(run([O / "bin/ssh-keygen", "-H", "-f", f])[0], 0)
    has(f.read_text(), "|1|")
    eq(run([argv[0], "--batch", *argv[1:]])[:2], (0, b"in\n"))
    f.write_text("")
    eq(run([argv[0], "--batch", "--accept-new", *argv[1:]])[:2], (0, b"in\n"))
    # Known by an RSA key only: no option adds the new kind, a person may.
    subprocess.run([O / "bin/ssh-keygen", "-q", "-t", "rsa", "-N", "", "-f", D / "rsa_host"], check=True)
    f.write_text(known(port, key=D / "rsa_host", name="rsa").read_text())
    before = f.read_bytes()
    code, out, err = run([argv[0], "--batch", "--accept-new", *argv[1:]])
    eq((code, out, f.read_bytes()), (255, b"", before)); has(err, "CAREFUL")
    t = Terminal([argv[0], "--accept-new", *argv[1:]]); t.expect(b"CAREFUL"); t.expect(b"Type yes"); t.type(b"no\n"); eq(t.finish(), 255); eq(f.read_bytes(), before)
    t = Terminal(argv); t.expect(b"CAREFUL"); t.expect(b"Type yes"); t.type(b"yes\n"); t.expect(b"in\r\n"); eq(t.finish(), 0)
    eq(f.read_bytes().startswith(before) and f.read_bytes() != before, True)


@test
def terminal_session():
    port = sshd()
    t = Terminal([BIN / "zssh", "--no-agent", "-p", port, "-i", user, "--known-hosts", known(port), f"{USER}@127.0.0.1"], size=(33, 101), env={"TERM": "vt100"})
    t.type(b"PS1='> '; echo $((40+2))-$TERM; stty size\n")
    t.expect(b"42-vt100\r\n33 101\r\n")
    t.resize(44, 122); time.sleep(0.3)
    t.type(b"stty size\n"); t.expect(b"44 122\r\n")
    # Ctrl-C goes to the command there.
    t.type(b"sleep 1000; echo after=$?\n"); time.sleep(0.5); t.type(b"\x03")
    t.type(b"echo alive-$((1+1))\n"); t.expect(b"alive-2\r\n")
    t.type(b"exit 5\n"); eq(t.finish(), 5)
    t = Terminal([BIN / "zssh", "--no-agent", "-p", port, "-i", user, "--known-hosts", known(port), f"{USER}@127.0.0.1"])
    t.type(b"echo ready-$((1+1))\n"); t.expect(b"ready-2\r\n")
    t.type(b"\r~."); t.expect(b"ended here"); eq(t.finish(), 255)


@test
def lost_connection():
    port = sshd()
    q = subprocess.Popen([str(x) for x in [BIN / "zssh", "--batch", "--no-agent", "-p", port, "-i", user, "--known-hosts", known(port), f"{USER}@127.0.0.1", "echo go; sleep 0.5; kill -9 $PPID; sleep 60"]],
        env=ENV, stdout=subprocess.PIPE, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL)
    out, err = q.communicate(timeout=20)
    eq((q.returncode, out), (255, b"go\n"))
    has(err.decode(), "clos")


@test
def servers_that_are_none():
    for text, said in ((b"HTTP/1.1 400 Bad Request\r\n\r\n", "closed"), (b"SSH-1.5-old\r\n", "not an SSH 2 server"), (b"", "closed")):
        s = socket.create_server(("127.0.0.1", 0))
        def serve():
            c, _ = s.accept(); c.sendall(text); c.shutdown(socket.SHUT_WR); time.sleep(0.3); c.close()
        threading.Thread(target=serve, daemon=True).start()
        code, _, err = zssh(s.getsockname()[1], "true", hosts=D / "authorized")
        eq(code, 255); has(err, said)


ASYNCSSH = r'''
import asyncio, asyncssh, sys
D, port, mode = sys.argv[1], int(sys.argv[2]), sys.argv[3]
class Server(asyncssh.SSHServer):
    def connection_made(self, conn): self.conn = conn; self.round = 0
    def begin_auth(self, user):
        self.conn.send_auth_banner("Welcome \x1b[31mred\x07\r\nsecond line\r\n")
        return True
    def password_auth_supported(self): return mode == "password"
    def validate_password(self, user, password): return password == "correct horse"
    def public_key_auth_supported(self): return False
    def kbdint_auth_supported(self): return mode == "interactive"
    def get_kbdint_challenge(self, user, lang, sub): return ("Name\x1b[2J", "Instruction", "", [("Token: ", True), ("PIN: ", False)])
    def validate_kbdint_response(self, user, responses):
        self.round += 1
        if self.round == 1 and responses == ["123", "456"]: return ("", "", "", [])
        return self.round == 2 and responses == []
async def handle(process):
    process.stdout.write("in as " + process.get_extra_info("username") + "\n"); process.exit(3)
async def main():
    await asyncssh.create_server(Server, "127.0.0.1", port, server_host_keys=[D + "/host"], process_factory=handle)
    await asyncio.sleep(120)
asyncio.run(main())
'''


def asyncssh(mode):
    port = free_port()
    (D / "server.py").write_text(ASYNCSSH)
    spawn([sys.executable, D / "server.py", D, port, mode], f"asyncssh.{port}.log")
    wait_port(port)
    return port


@test
def asyncssh_password():
    port = asyncssh("password")
    argv = [BIN / "zssh", "--no-agent", "-p", port, "--known-hosts", known(port), "someone@127.0.0.1", "x"]
    t = Terminal(argv)
    # The banner cannot reach the terminal's controls.
    seen = t.expect(b"Password for someone@127.0.0.1: ")
    has(seen.decode(), "Welcome \\x1b[31mred\\x07\r\nsecond line"); eq(b"\x1b" in seen, False)
    t.type(b"wrong\n"); t.expect(b"Password"); t.type(b"correct horse\n")
    seen = t.expect(b"in as someone\r\n"); eq(b"horse" in seen, False)
    eq(t.finish(), 3)
    t = Terminal(argv)
    for _ in range(3):
        t.expect(b"Password for"); t.type(b"wrong\n")
    t.expect(b"not logged in"); eq(t.finish(), 255)
    t = Terminal(argv); t.expect(b"Password for"); t.type(b"abc\x03"); eq(t.finish(), 255)
    eq(run([argv[0], "--batch", *argv[1:]])[0], 255)


@test
def asyncssh_interactive():
    port = asyncssh("interactive")
    t = Terminal([BIN / "zssh", "--no-agent", "-p", port, "--known-hosts", known(port), "someone@127.0.0.1", "x"])
    # What the server asks is marked as the server's.
    seen = t.expect(b"(someone@127.0.0.1) Token: "); has(seen.decode(), "Name\\x1b[2J"); t.type(b"123\n")
    t.expect(b"(someone@127.0.0.1) PIN: "); t.type(b"456\n")
    seen = t.expect(b"in as someone\r\n"); eq(b"456" in seen, False); eq(t.finish(), 3)


def serve():
    q = subprocess.Popen([str(x) for x in (BIN / "zig-ssh-serve", host, D / "user.pub", "correct horse")], stdout=subprocess.PIPE, stderr=open(D / "serve.log", "ab"), env=ENV)
    procs.append(q)
    return int(q.stdout.readline())


def openssh(port, *args, key=user, options=(), **kw):
    extra = [x for o in options for x in ("-o", o)]
    return [O / "bin/ssh", "-F", "none", "-p", port, "-i", key, "-o", "IdentitiesOnly=yes", "-o", f"UserKnownHostsFile={known(port)}", "-o", "GlobalKnownHostsFile=none",
        "-o", "StrictHostKeyChecking=yes", *extra, "me@127.0.0.1", *args]


@test
def openssh_logs_in_to_our_server():
    port = serve()
    batch = ["BatchMode=yes"]
    for kex in ("mlkem768x25519-sha256", "curve25519-sha256"):
        for cipher in ("chacha20-poly1305@openssh.com", "aes256-gcm@openssh.com"):
            eq(run(openssh(port, "echo hello", options=batch + [f"KexAlgorithms={kex}", f"Ciphers={cipher}"])), (0, b"hello\n", ""))
    eq(run(openssh(port, "exit 9", options=batch))[0], 9)
    code, _, err = run(openssh(port, "echo x", key=other, options=batch))
    eq(code, 255); has(err, "Permission denied (publickey,password)")
    eq(run(openssh(port, "-s", "nothing", options=batch))[0] != 0, True)
    data = os.urandom(1 << 20) * 24
    code, out, err = run(openssh(port, "cat", options=batch + ["RekeyLimit=2M"]), input=data)
    eq((code, len(out), out == data, err), (0, len(data), True, ""))
    eq(zssh(port, "cat", input=data)[1] == data, True)


@test
def openssh_password_and_terminal():
    port = serve()
    t = Terminal(openssh(port, options=["PubkeyAuthentication=no"]), size=(31, 99))
    t.expect(b"password:"); t.type(b"wrong\n"); t.expect(b"password:"); t.type(b"correct horse\n")
    t.expect(b"size 31 99\r\n"); t.type(b"\x03"); t.expect(b"<3>")
    t.resize(40, 120); t.expect(b"size 40 120\r\n")
    t.type(b"q"); eq(t.finish(), 5)


@test
def openssh_many_sessions_on_one_connection():
    port = serve()
    sock = D / "mux"
    q = spawn(openssh(port, "-N", options=["BatchMode=yes", "ControlMaster=yes", f"ControlPath={sock}"]), "mux.log")
    for _ in range(200):
        if sock.exists():
            break
        time.sleep(0.05)
    results = [None] * 8
    def go(i):
        data = os.urandom(300_000 + i)
        results[i] = run(openssh(port, "cat", options=["BatchMode=yes", f"ControlPath={sock}"]), input=data)[:2] == (0, data)
    threads = [threading.Thread(target=go, args=(i,)) for i in range(8)]
    [t.start() for t in threads]; [t.join() for t in threads]
    eq(results, [True] * 8)
    q.terminate()


@test
def asyncssh_logs_in_to_our_server():
    port = serve()
    script = f"""
import asyncio, asyncssh
async def main():
    kw = dict(username='me', known_hosts={str(known(port))!r}, config=None, agent_path=None)
    async with asyncssh.connect('127.0.0.1', {port}, client_keys=[{str(user)!r}], **kw) as c:
        r = await asyncio.gather(*(c.run('echo %d' % i) for i in range(6)))
        assert [x.stdout for x in r] == ['%d\\n' % i for i in range(6)], r
    async with asyncssh.connect('127.0.0.1', {port}, client_keys=None, password='correct horse', **kw) as c:
        assert (await c.run('exit 4')).exit_status == 4
    try:
        await asyncssh.connect('127.0.0.1', {port}, client_keys=None, password='wrong', **kw)
    except asyncssh.PermissionDenied:
        print('fine')
asyncio.run(main())
"""
    code, out, err = run([sys.executable, "-c", script])
    eq((code, out, err), (0, b"fine\n", ""))


def tree(root):
    """Files with contents of awkward lengths, awkward names, and a link."""
    (root / "sub/deeper").mkdir(parents=True)
    (root / "empty").write_bytes(b"")
    (root / "one").write_bytes(b"1")
    (root / "exact").write_bytes(os.urandom(32768 * 3))
    (root / "sub/big").write_bytes(os.urandom(5_000_001))
    (root / "sub/a name; $(x) *?'\"").write_bytes(b"odd")
    (root / "sub/deeper/caf\u00e9").write_bytes(b"utf-8")
    (root / "sub/link").symlink_to("../one")
    os.chmod(root / "one", 0o751); os.utime(root / "one", (1_000_000_000, 1_100_000_000))
    return root


def same(a, b, meta=False):
    """As `scp -r` copies: links become what they lead to."""
    left, right = ({p.relative_to(r).as_posix(): p for p in r.rglob("*")} for r in (a, b))
    eq(sorted(left), sorted(right))
    for name, p in left.items():
        if p.is_dir():
            continue
        if p.read_bytes() != right[name].read_bytes():
            raise AssertionError(f"{name} differs")
        if meta and not p.is_symlink():
            eq((oct(p.stat().st_mode), int(p.stat().st_mtime)), (oct(right[name].stat().st_mode), int(right[name].stat().st_mtime)))


def ours(program, port, *args, hosts=None, **kw):
    return run([BIN / program, "--batch", "--no-agent", "-p", port, "-i", user, "--known-hosts", hosts or known(port), *args], **kw)


def work(name):
    d = D / name; d.mkdir()
    return d


# sshd with OpenSSH's sftp-server and with ours.
def servers():
    yield "openssh", sshd()
    port = free_port()
    config = D / f"sshd.{port}"
    config.write_text(f"ListenAddress 127.0.0.1\nPort {port}\nHostKey {host}\nPidFile none\nAuthorizedKeysFile {D}/authorized\nStrictModes no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nSubsystem sftp {BIN}/zsftp-server\n")
    spawn([O / "sbin/sshd", "-D", "-e", "-f", config], f"sshd.{port}.log")
    wait_port(port)
    yield "ours", port


@test
def zscp_copies():
    for name, port in servers():
        d = work(f"zscp.{name}")
        src = tree(d / "src")
        at = f"{USER}@127.0.0.1"
        eq(ours("zscp", port, "-r", "-c", src, f"{at}:{d}/up"), (0, b"", ""))
        same(src, d / "up", meta=True)
        eq(ours("zscp", port, "-r", "-c", f"{at}:{d}/src", d / "down"), (0, b"", ""))
        same(src, d / "down", meta=True)
        # Into a directory that is there, and patterns.
        (d / "into").mkdir()
        eq(ours("zscp", port, f"{at}:{d}/src/e*", f"{at}:{d}/src/one", d / "into"), (0, b"", ""))
        eq(sorted(p.name for p in (d / "into").iterdir()), ["empty", "exact", "one"])
        eq(ours("zscp", port, src / "one", src / "exact", f"{at}:{d}/into"), (0, b"", ""))
        # Shorter than what was there.
        eq(ours("zscp", port, src / "one", f"{at}:{d}/into/exact")[0], 0); eq((d / "into/exact").read_bytes(), b"1")
        eq(ours("zscp", port, f"{at}:{d}/src/empty", d / "into/exact")[0], 0); eq((d / "into/exact").read_bytes(), b"")
        # What cannot be done is said, and the rest is done.
        code, _, err = ours("zscp", port, f"{at}:{d}/nothing", f"{at}:{d}/src/one", d / "into")
        eq(code, 1); has(err, "nothing: no such file")
        code, _, err = ours("zscp", port, src, f"{at}:{d}/into"); eq(code, 1); has(err, "is a directory")
        os.chmod(src / "one", 0)
        code, _, err = ours("zscp", port, f"{at}:{d}/src/one", d / "x"); eq(code, 1); has(err, "permission denied")
        os.chmod(src / "one", 0o644)
        (d / "loop").mkdir(); (d / "loop/again").symlink_to(".")
        code, _, err = ours("zscp", port, "-r", f"{at}:{d}/loop", d / "loop2"); eq(code, 1); has(err, "again")


@test
def zsftp_commands():
    for name, port in servers():
        d = work(f"zsftp.{name}")
        tree(d / "src")
        script = f"""cd {d}
pwd
mkdir new
cd new
put -r -c {d}/src
ls src
ls -l src/one
mv src/one "two words"
ls two\\ words
ln target link
chmod 600 "two words"
rm "two words"
rm link
cd ..
rmdir new/src/sub/deeper/x
"""
        code, out, err = ours("zsftp", port, "-b", f"{USER}@127.0.0.1", input=script.encode())
        eq(code, 1); has(err, "no such file")
        lines = out.decode().splitlines()
        eq(lines[:5], [str(d), "empty", "exact", "one", "sub"])
        has(lines[5], "-rwxr-x--x"); has(lines[5], "Nov  9 2004 "); has(lines[5], "/new/src/one")
        eq(lines[6:], [f"{d}/new/two words"])
        eq(sorted(p.name for p in (d / "new").iterdir()), ["src"])
        code, out, err = ours("zsftp", port, "-b", f"{USER}@127.0.0.1", input=f"lcd {d}\nget -r new/src got\nget {d}/new/src/empty\nexit\nnothing\n".encode(), cwd=d)
        eq(code, 1); has(err, "no such file")
        code, out, err = ours("zsftp", port, "-b", f"{USER}@127.0.0.1", input=f"lcd {d}\nget -r {d}/new/src got\nget {d}/new/src/empty\nexit\nnothing\n".encode())
        eq((code, out, err), (0, b"", ""))
        same(d / "new/src", d / "got"); eq((d / "empty").exists(), True)
    t = Terminal([BIN / "zsftp", "--no-agent", "-p", port, "-i", user, "--known-hosts", known(port), f"{USER}@127.0.0.1"])
    t.expect(b"zsftp> "); t.type(b"nonsense\n"); t.expect(b"unknown command nonsense"); t.expect(b"zsftp> ")
    t.type(f"get {d}/src/sub/big {d}/big\n".encode()); t.expect(b"4.8MiB  100%"); t.expect(b"zsftp> "); t.type(b"exit\n"); eq(t.finish(), 0)


@test
def openssh_sftp_with_our_server():
    d = work("their.sftp")
    src = tree(d / "src")
    # OpenSSH's sftp leaves links out.
    (src / "sub/link").unlink()
    script = f"""put -Rp {src} {d}/up
get -Rp {d}/src {d}/down
ls -la {d}/src
rename {d}/up/one {d}/up/uno
symlink ../here {d}/up/sym
ln {d}/up/uno {d}/up/hard
chmod 640 {d}/up/uno
mkdir {d}/up/made
rmdir {d}/up/made
rm {d}/up/exact
get -a {d}/src/sub/big {d}/part
cd {d}/src
pwd
"""
    (d / "part").write_bytes((src / "sub/big").read_bytes()[:3_000_000])
    code, out, err = run([O / "bin/sftp", "-q", "-b", "-", "-D", BIN / "zsftp-server"], input=script.encode())
    eq((code, err), (0, ""))
    same(src, d / "down", meta=True)
    has(out.decode(), "-rwxr-x--x"); has(out.decode(), f"Remote working directory: {d}/src")
    eq(os.readlink(d / "up/sym"), "../here"); eq((d / "up/uno").stat().st_nlink, 2); eq(oct((d / "up/uno").stat().st_mode & 0o777), "0o640")
    eq((d / "up/exact").exists() or (d / "up/made").exists(), False)
    eq((d / "part").read_bytes() == (src / "sub/big").read_bytes(), True)
    for refused, why in ((f"rmdir {d}/src", "Failure"), (f"get {d}/nothing", "not found"), (f"mkdir {d}/src", ""), (f"ls /root/x", "")):
        code, out, err = run([O / "bin/sftp", "-q", "-b", "-", "-D", BIN / "zsftp-server"], input=(refused + "\n").encode())
        eq(code, 1); has(err + out.decode(), why)


EVIL = r'''
import struct, sys
i, o = sys.stdin.buffer, sys.stdout.buffer
name, kind = sys.argv[1].replace("EMPTY", "").encode().decode("unicode_escape").encode("latin-1"), sys.argv[2]
s = lambda b: struct.pack(">I", len(b)) + b
def out(t, body): o.write(s(bytes([t]) + body)); o.flush()
listed = 0
while True:
    head = i.read(4)
    if len(head) < 4: break
    m = i.read(struct.unpack(">I", head)[0]); t, id = m[0], m[1:5]
    attrs = struct.pack(">II", 4, 0o40755 if kind == "dir" and listed == 0 else 0o100644)
    if t == 1: out(2, struct.pack(">I", 3))
    elif t in (7, 17): out(105, id + attrs)
    elif t in (3, 11): out(102, id + s(b"h"))
    elif t == 12 and not listed: listed = 1; out(104, id + struct.pack(">I", 1) + s(name) + s(name) + struct.pack(">II", 4, 0o100644))
    elif t == 5: out(103, id + s(b"x" * (40000 if kind == "long" else 0)))
    elif t == 16: out(104, id + struct.pack(">I", 1) + s(b"/") + s(b"/") + struct.pack(">I", 0))
    else: out(101, id + struct.pack(">I", 1 if t in (5, 12) else 0) + s(b"") + s(b""))
'''


@test
def a_server_that_sends_paths_for_names():
    d = work("evil")
    (d / "evil.py").write_text(EVIL)
    port = None
    for i, (name, kind) in enumerate((("../out", "dir"), ("/tmp/zig-ssh-out", "dir"), ("a\\0b", "dir"), ("EMPTY", "dir"), ("x", "long"), ("x", "none"))):
        port = sshd()
        config = D / f"sshd.{port}"
        config.write_text(config.read_text().replace(f"Subsystem sftp {O}/libexec/sftp-server", f"Subsystem sftp {sys.executable} {d}/evil.py '{name}' {kind}"))
        q = [q for q in procs if q.args[-1] == str(config)][0]
        q.kill(); q.wait(); spawn([O / "sbin/sshd", "-D", "-e", "-f", config], f"sshd.{port}.log"); wait_port(port)
        (d / f"in{i}").mkdir()
        code, _, err = ours("zscp", port, "-r", f"{USER}@127.0.0.1:x", d / f"in{i}/x")
        eq(code != 0, True); has(err, "a name that is a path" if kind == "dir" else "makes no sense")
        eq([p.name for p in d.rglob("*") if p.name in ("out",)] + [p for p in ("/tmp/zig-ssh-out",) if os.path.exists(p)], [])


@test
def raw_server_requests():
    """What no client of ours sends."""
    d = work("raw")
    (d / "a").write_bytes(b"A"); (d / "b").write_bytes(b"B")
    s = lambda b: struct.pack(">I", len(b)) + b
    path = lambda name: s(str(d / name).encode())
    def talk(*messages):
        code, out, err = run([BIN / "zsftp-server"], input=b"".join(s(m) for m in (b"\x01\0\0\0\x03", *messages)))
        replies = []
        while out:
            n = struct.unpack(">I", out[:4])[0]; replies.append(out[4:4 + n]); out = out[4 + n:]
        return code, replies[1:], err
    status = lambda m: (m[0], struct.unpack(">I", m[5:9])[0])
    id = b"\0\0\0\x07"
    read = struct.pack(">II", 1, 0)
    # The draft's rename replaces nothing.
    _, r, _ = talk(bytes([18]) + id + path("a") + path("b"), bytes([18]) + id + path("a") + path("c"))
    eq([status(m) for m in r], [(101, 4), (101, 0)]); eq(((d / "b").read_bytes(), (d / "c").read_bytes()), (b"B", b"A"))
    # The first handle, closed; its place has another file.
    first = s(struct.pack(">II", 0, 0))
    _, r, _ = talk(bytes([3]) + id + path("b") + read, bytes([4]) + id + first, bytes([3]) + id + path("c") + read, bytes([5]) + id + first + struct.pack(">QI", 0, 10), bytes([4]) + id + first)
    eq([m[0] for m in r], [102, 101, 102, 101, 101]); eq([status(r[1]), status(r[3]), status(r[4])], [(101, 0), (101, 5), (101, 5)])
    # Handles that are none, offsets that are too far, a name with a zero in it, no such request.
    far = struct.pack(">Q", 2**63 - 1)
    _, r, _ = talk(bytes([3]) + id + path("b") + read, bytes([5]) + id + first + far + struct.pack(">I", 10), bytes([5]) + id + first + b"\xff" * 12,
        bytes([5]) + id + s(b"") + b"\0" * 12, bytes([12]) + id + first, bytes([17]) + id + s(b"/etc\0x"), bytes([99]) + id, bytes([200]) + id + s(b"x@y"), bytes([5]) + id + first + struct.pack(">QI", 0, 0xffffffff))
    eq([m[0] for m in r], [102] + [101] * 7 + [103]); eq([status(m)[1] for m in r[1:8]], [5, 5, 5, 5, 5, 8, 8]); eq(r[8][9:], b"B")
    # Too many handles are refused, and the rest goes on.
    _, r, _ = talk(*[bytes([3]) + id + path("b") + read] * 66, bytes([17]) + id + path("b"))
    eq([m[0] for m in r], [102] * 64 + [101] * 2 + [105])
    # A message that is none ends it.
    for bad in (bytes([3]) + id, b"\x03", bytes([3]) + id + path("b") + read + b"x"):
        code, r, err = talk(bad); eq((code, r), (1, [])); has(err, "Malformed")
    eq(run([BIN / "zsftp-server"], input=b"\xff" * 4)[0], 1)


if __name__ == "__main__":
    try:
        import asyncssh as _
        have = True
    except ImportError:
        have = False
    version = subprocess.run([O / "bin/ssh", "-V"], capture_output=True, text=True).stderr.strip()
    print(version, "asyncssh " + _.__version__ if have else "no asyncssh", flush=True)
    chosen = [t for t in tests if a.k in t.__name__]
    results = {}

    def one(t):
        start = time.time()
        if t.__name__.startswith("asyncssh") and not have:
            results[t] = "skipped"
        else:
            try:
                t(); results[t] = "ok"
            except Exception as e:
                results[t] = f"FAILED {type(e).__name__}: {e}"
        print(f"{results[t].split(':')[0]:8} {t.__name__} {time.time() - start:.1f}s", flush=True)

    threads = [threading.Thread(target=one, args=(t,)) for t in chosen]
    for i in range(0, len(threads), 4):
        [t.start() for t in threads[i:i + 4]]
        [t.join() for t in threads[i:i + 4]]
    for t, r in results.items():
        if r.startswith("FAILED"):
            print(f"\n{t.__name__}: {r}")
    counts = [r.split()[0] for r in results.values()]
    print(f"\n{counts.count('ok')} ok, {counts.count('FAILED')} failed, {counts.count('skipped')} skipped")
    sys.exit(counts.count("ok") != len(counts))
