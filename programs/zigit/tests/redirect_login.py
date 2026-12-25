#!/usr/bin/env python3
"""zigit clone, fetch and push through redirects: the login stays with its server.

  redirect_login.py ZIGIT [--https TRUST_STORE]

Two git servers on this machine. One asks for a login, made up here, and answers the first
request of each command with a redirect; the other notes what it is sent. Needs git with
git-http-backend. Runs only on a machine that can be thrown away (work_folder.py).

--https also runs the first server with a certificate made for the occasion, which is
APPENDED to TRUST_STORE (/etc/ssl/certs/ca-certificates.crt), where zigit looks for roots.
Give it in a throwaway container only. Needs openssl.
"""
import base64, os, ssl, subprocess, sys, threading
from http.server import ThreadingHTTPServer

ZIGIT = os.path.abspath(sys.argv[1])
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from work_folder import WorkFolder
work = WorkFolder("zigit-redirect-").path
bare = os.path.join(work, "bare")
exec_path = subprocess.run(["git", "--exec-path"], capture_output=True, text=True, check=True).stdout.strip()
os.environ.update(
    GIT_PROJECT_ROOT=bare, GIT_HTTP_BACKEND=os.path.join(exec_path, "git-http-backend"), HOME=work,
    GIT_CONFIG_NOSYSTEM="1", GIT_AUTHOR_NAME="T", GIT_AUTHOR_EMAIL="t@example.invalid",
    GIT_COMMITTER_NAME="T", GIT_COMMITTER_EMAIL="t@example.invalid")
from git_http_server import Handler

LOGIN = "made-up:not-a-token"
WANT = "Basic " + base64.b64encode(LOGIN.encode()).decode()


class First(Handler):
    """/repo/... is the repository. /KIND/info/refs leads elsewhere; the rest of /KIND is the
    repository too."""
    targets = {}

    def _run_cgi(self):
        if self.headers.get("Authorization") != WANT:
            return self._short(401)
        kind, _, rest = self.path[1:].partition("/")
        if kind != "repo" and rest.startswith("info/refs"):
            return self._short(302, self.targets[kind] + "/" + rest)
        self.path = "/" + rest
        super()._run_cgi()

    def _short(self, code, location=None):
        self.send_response(code)
        if location:
            self.send_header("Location", location)
        self.send_header("Content-Length", "0")
        self.end_headers()


class Second(Handler):
    """The same repository, for anybody."""
    seen = []

    def _run_cgi(self):
        self.seen.append(self.headers.get("Authorization"))
        super()._run_cgi()


def serve(handler, context=None):
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    if context:
        server.socket = context.wrap_socket(server.socket, server_side=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server.server_address[1]


def git(*args, cwd=work):
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


def zigit(*args, cwd=work):
    return subprocess.run([ZIGIT, *args], cwd=cwd, capture_output=True, text=True, timeout=120)


count = 0


def commit(folder):
    global count
    count += 1
    with open(os.path.join(folder, "file"), "a") as f:
        f.write(f"line {count}\n")
    git("add", "file", cwd=folder)
    git("commit", "-qm", f"commit {count}", cwd=folder)
    return git("rev-parse", "HEAD", cwd=folder)


git("init", "-q", "--bare", "-b", "main", bare)
git("config", "http.receivepack", "true", cwd=bare)
upstream = os.path.join(work, "upstream")
git("clone", "-q", bare, upstream)
git("checkout", "-qB", "main", cwd=upstream)
commit(upstream)
git("push", "-q", "origin", "main", cwd=upstream)

failures = 0


def check(what, ok, detail=""):
    global failures
    failures += not ok
    print(("ok    " if ok else "FAIL  ") + what + ("" if ok else f"  {detail}"))


def run(scheme, host, port, cases):
    base = f"{scheme}://{LOGIN}@{host}:{port}/"
    for kind, expect in cases.items():
        for command in "clone", "fetch", "push":
            folder = os.path.join(work, f"{scheme}-{kind}-{command}")
            if command != "clone":
                made = zigit("clone", base + "repo", folder)
                assert made.returncode == 0, made.stderr
                git("config", "remote.origin.url", base + kind, cwd=folder)
            if command == "fetch":
                git("pull", "-q", "origin", "main", cwd=upstream)
                new = commit(upstream)
                git("push", "-q", "origin", "main", cwd=upstream)
            if command == "push":
                new = commit(folder)
            Second.seen.clear()
            if command == "clone":
                new = git("rev-parse", "main", cwd=bare)
                p = zigit("clone", base + kind, folder)
                got = lambda: git("rev-parse", "HEAD", cwd=folder)
            elif command == "fetch":
                p = zigit("fetch", cwd=folder)
                got = lambda: git("rev-parse", "refs/remotes/origin/main", cwd=folder)
            else:
                p = zigit("push", "origin", "main", cwd=folder)
                got = lambda: git("rev-parse", "main", cwd=bare)
            name = f"{scheme} {command}, redirect to {kind}"
            if expect == "refused":
                check(name + ": refused, nothing sent", p.returncode != 0 and not Second.seen, (p.returncode, Second.seen, p.stderr))
            else:
                check(name + ": works", p.returncode == 0 and got() == new, p.stderr + p.stdout)
                if expect == "stays":
                    check(name + ": the login stays", not Second.seen, Second.seen)
                else:
                    check(name + ": without the login", Second.seen and not any(Second.seen), Second.seen)


other = serve(Second)
first = serve(First)
First.targets = {
    "same-server": f"http://127.0.0.1:{first}/repo",
    "other-port": f"http://127.0.0.1:{other}",
    "other-host": f"http://localhost:{other}",
}
run("http", "127.0.0.1", first, {"same-server": "stays", "other-port": "elsewhere", "other-host": "elsewhere"})

if "--https" in sys.argv:
    store = sys.argv[sys.argv.index("--https") + 1]
    pem, key = os.path.join(work, "c.pem"), os.path.join(work, "k.pem")
    subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
                    "-keyout", key, "-out", pem, "-days", "2", "-subj", "/CN=zigit redirect test",
                    "-addext", "subjectAltName=DNS:localhost"], check=True, capture_output=True)
    with open(store, "a") as out, open(pem) as made:
        out.write("\n" + made.read())
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(pem, key)
    secure = serve(First, context)
    secure_other = serve(Second, context)
    First.targets = {
        "same-server": f"https://localhost:{secure}/repo",
        "other-port": f"https://localhost:{secure_other}",
        "http": f"http://localhost:{other}",
    }
    run("https", "localhost", secure, {"same-server": "stays", "other-port": "elsewhere", "http": "refused"})

print(f"{failures} failed" if failures else "all passed")
sys.exit(failures != 0)
