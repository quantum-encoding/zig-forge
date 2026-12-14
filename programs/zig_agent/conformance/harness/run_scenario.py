#!/usr/bin/env python3
"""Record one conformance scenario against a rust-agent binary.

  run_scenario.py SCENARIO_DIR --binary PATH [--keep RAWDIR]

SCENARIO_DIR holds `scenario.json` (how to run the agent) and `script.json` (what the
fake provider answers). The run writes, into SCENARIO_DIR:

  exchanges/NNN.request.json   every request the agent sent, in arrival order (masked)
  exchanges/NNN.response.json  every response the fake provider sent, as sent
  events.jsonl                 the agent's --events stream (masked)
  result.json                  the agent's --json stdout (masked), when it printed one
  stderr.txt                   the agent's stderr (masked)
  run.json                     exit code, argv and env (masked), binary identity

Masks are documented in ../README.md ("Masks").
"""

import argparse
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
UUID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
XMLTOOL_RE = re.compile(r"xmltool_[0-9a-f]{20}_")
# Wall-clock readings: a number under one of these keys becomes "<MS>" (a string, so the
# line stays valid JSON); an RFC 3339 timestamp anywhere becomes <TS>.
MS_KEYS = ["duration_ms", "ttft_ms", "quiet_ms", "elapsed_ms", "latency_ms", "prefill_ms",
           "gen_ms", "wall_ms", "started_at_ms", "ended_at_ms", "ts_ms", "time_ms",
           "durationMs", "ttftMs"]
# ADK records and spans: wall-clock seconds and nanoseconds, span and trace ids.
TS_SECS_RE = re.compile(r'"(timestamp|lastUpdateTime|last_update_time|create_time|update_time)":\s*(\d+(?:\.\d+)?(?:[eE][-+]?\d+)?)')
TS_NS_RE = re.compile(r'"(start_time|end_time)":\s*(\d+)')
SPAN_RE = re.compile(r'"(span_id|parent_span_id)":"([0-9a-f]{16})"')
TRACE_RE = re.compile(r'"(trace_id)":"([0-9a-f]{32})"')
MS_RE = re.compile(r'"(%s)":\s*(-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?)' % "|".join(MS_KEYS))
LOOPBACK_RE = re.compile(r"127\.0\.0\.1:\d{2,5}")
TURN_RE = re.compile(r"turn=[0-9a-f]{8}\b")
ISO_RE = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})")


class Masker:
    """Text-level masks, so masked output keeps the agent's own bytes (key order, spacing,
    float spelling). The same volatile value gets the same placeholder in every file of one
    scenario, so relations (a session id echoed back) survive masking."""

    def __init__(self, literals):
        self.literals = literals  # [(text, placeholder)], longest first
        self.uuids = {}
        self.nonces = {}
        self.ids = {}

    def text(self, s):
        for lit, ph in self.literals:
            if lit:
                s = s.replace(lit, ph)
        s = UUID_RE.sub(self._uuid, s)
        s = XMLTOOL_RE.sub(self._nonce, s)
        s = MS_RE.sub(lambda m: '"%s":"<MS>"' % m.group(1), s)
        s = TS_SECS_RE.sub(lambda m: '"%s":"<TS_SECS>"' % m.group(1), s)
        s = TS_NS_RE.sub(lambda m: '"%s":"<TS_NS>"' % m.group(1), s)
        s = SPAN_RE.sub(lambda m: '"%s":"%s"' % (m.group(1), self._id("SPAN_ID", m.group(2))), s)
        s = TRACE_RE.sub(lambda m: '"%s":"%s"' % (m.group(1), self._id("TRACE_ID", m.group(2))), s)
        s = ISO_RE.sub("<TS>", s)
        s = LOOPBACK_RE.sub("127.0.0.1:<PORT>", s)
        s = TURN_RE.sub("turn=<TURN>", s)
        return s

    def _id(self, kind, v):
        table = self.ids.setdefault(kind, {})
        if v not in table:
            table[v] = "<%s_%d>" % (kind, len(table) + 1)
        return table[v]

    def _uuid(self, m):
        v = m.group(0)
        if v not in self.uuids:
            self.uuids[v] = "<UUID_%d>" % (len(self.uuids) + 1)
        return self.uuids[v]

    def _nonce(self, m):
        v = m.group(0)
        if v not in self.nonces:
            self.nonces[v] = "xmltool_<NONCE_%d>_" % (len(self.nonces) + 1)
        return self.nonces[v]


def load(path, default=None):
    if not os.path.exists(path):
        return default
    with open(path) as f:
        return json.load(f)


def dump(path, value):
    with open(path, "w") as f:
        json.dump(value, f, indent=2, ensure_ascii=False)
        f.write("\n")


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def wait_for(path, pattern, timeout):
    deadline = time.time() + timeout
    rx = re.compile(pattern)
    while time.time() < deadline:
        if os.path.exists(path):
            with open(path) as f:
                for line in f:
                    if rx.search(line):
                        return True
        time.sleep(0.02)
    return False


def free_port():
    import socket
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def run_launcher(spec, args, env, root, raw, n, expand, subst):
    """Serve one profile with agent-launcher, then make the scenario's HTTP requests in order.
    Each request's response body is saved under the name its `save` gives."""
    import urllib.request
    if not args.launcher:
        sys.exit("a launcher scenario needs --launcher")
    profiles = os.path.join(root, "profiles")
    os.makedirs(profiles, exist_ok=True)
    with open(os.path.join(profiles, spec["app"] + ".toml"), "w") as f:
        f.write(expand(spec["profile_toml"]))
    port = free_port()
    lenv = dict(env)
    lenv["AGENT_SDK_DB"] = os.path.join(root, "agent-sdk.db")
    stdout_path = os.path.join(raw, "stdout.%d" % n)
    stderr_path = os.path.join(raw, "stderr.%d" % n)
    out, err = open(stdout_path, "wb"), open(stderr_path, "wb")
    proc = subprocess.Popen([os.path.abspath(args.launcher), profiles, "127.0.0.1:%d" % port],
                            cwd=root, env=lenv, stdout=out, stderr=err, stdin=subprocess.DEVNULL)
    base = "http://127.0.0.1:%d" % port
    deadline = time.time() + 30
    while time.time() < deadline:
        try:
            urllib.request.urlopen(base + "/api/list-apps", timeout=1).read()
            break
        except Exception:
            time.sleep(0.1)
    saved = {}
    for req in spec["requests"]:
        url = base + expand(req["path"])
        data = None
        if "body" in req:
            data = expand(json.dumps(req["body"], separators=(",", ":"))).encode()
        r = urllib.request.Request(url, data=data, method=req["method"],
                                   headers={"content-type": "application/json"})
        try:
            with urllib.request.urlopen(r, timeout=120) as resp:
                body = resp.read().decode("utf-8", errors="replace")
                status = resp.status
        except urllib.error.HTTPError as e:
            body = e.read().decode("utf-8", errors="replace")
            status = e.code
        if req.get("capture"):
            # {"capture": {"SESSION_ID": "id"}}: a top-level key of the JSON answer
            answer = json.loads(body)
            for ph, key in req["capture"].items():
                subst["{%s}" % ph] = answer[key]
        if req.get("save"):
            saved[req["save"]] = (status, body)
    proc.terminate()
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        proc.kill()
    out.close()
    err.close()
    return {"argv": ["agent-launcher", "<PROFILES>", "127.0.0.1:<LAUNCHER_PORT>"], "exit": 0,
            "stdout": stdout_path, "stderr": stderr_path, "events": os.path.join(raw, "none"),
            "saved": saved}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("scenario")
    ap.add_argument("--binary", required=True)
    ap.add_argument("--keep", help="keep the raw (unmasked) run here")
    ap.add_argument("--ffi-driver", help="ffi_driver built against the runtime's C ABI")
    ap.add_argument("--launcher", help="agent-launcher binary (ADK/trace scenarios)")
    args = ap.parse_args()

    sdir = os.path.abspath(args.scenario)
    spec = load(os.path.join(sdir, "scenario.json"))
    binary = os.path.abspath(args.binary)

    raw = tempfile.mkdtemp(prefix="zac-raw-")
    root = tempfile.mkdtemp(prefix="zac-")
    home = os.path.join(root, "home")
    baton_home = os.path.join(root, "baton-home")
    work = os.path.join(root, "work")
    for d in (home, baton_home, work):
        os.makedirs(d)

    srv_out = os.path.join(raw, "server")
    os.makedirs(srv_out)
    port_file = os.path.join(raw, "port")
    server = subprocess.Popen(
        [sys.executable, "-I", os.path.join(HERE, "fake_provider.py"),
         "--script", os.path.join(sdir, "script.json"), "--out", srv_out, "--port-file", port_file,
         "--port", str(spec.get("provider_port", 0))],
    )
    deadline = time.time() + 10
    while not os.path.exists(port_file) and time.time() < deadline:
        time.sleep(0.02)
    port = open(port_file).read().strip()

    subst = {"{PORT}": port, "{WORKDIR}": work, "{HOME}": home, "{BATON_HOME}": baton_home,
             "{EVENTS}": os.path.join(raw, "events.jsonl"), "{RAW}": raw, "{SCENARIO}": sdir}

    def expand(s):
        for k, v in subst.items():
            s = s.replace(k, v)
        return s

    # Files the scenario needs before the run: fixtures into the workdir, config into the
    # pinned BATON_HOME (config.toml, trust records), placeholders expanded. Everything
    # under BATON_HOME is owner-only, as the trust check requires.
    fixtures = os.path.join(sdir, "fixtures")
    if os.path.isdir(fixtures):
        shutil.copytree(fixtures, work, dirs_exist_ok=True)
    baton_files = os.path.join(sdir, "baton-home")
    if os.path.isdir(baton_files):
        for dirpath, dirnames, filenames in os.walk(baton_files):
            rel = os.path.relpath(dirpath, baton_files)
            target = os.path.normpath(os.path.join(baton_home, rel))
            os.makedirs(target, exist_ok=True)
            os.chmod(target, 0o700)
            for fn in filenames:
                with open(os.path.join(dirpath, fn)) as f:
                    body = expand(f.read())
                tp = os.path.join(target, fn)
                with open(tp, "w") as f:
                    f.write(body)
                os.chmod(tp, 0o600)
    os.chmod(baton_home, 0o700)

    # Restore anything the scenario's earlier phases left (a session store to resume).
    env = {"PATH": "/usr/bin:/bin", "HOME": home, "BATON_HOME": baton_home,
           "XDG_DATA_HOME": os.path.join(home, ".local", "share"),
           "XDG_CONFIG_HOME": os.path.join(home, ".config"),
           "XDG_CACHE_HOME": os.path.join(home, ".cache"),
           "AGENT_CONFIG_HOME": os.path.join(root, "agent-config"),
           "RUST_AGENT_LOG_DIR": os.path.join(root, "logs"),
           "CHRONOS_CLOCK_PATH": os.path.join(root, "chronos-tick"),
           "TMPDIR": os.path.join(root, "tmp"), "LANG": "C.UTF-8", "NO_COLOR": "1",
           # Nothing a recording does may leave loopback: any other host goes to a dead proxy.
           "HTTP_PROXY": "http://127.0.0.1:9", "HTTPS_PROXY": "http://127.0.0.1:9",
           "ALL_PROXY": "http://127.0.0.1:9", "NO_PROXY": "127.0.0.1,localhost"}
    os.makedirs(env["TMPDIR"])
    for k, v in spec.get("env", {}).items():
        env[k] = expand(v)

    runs = spec.get("runs") or [spec]
    results = []
    for n, run in enumerate(runs, 1):
        # Each run of a scenario appends its events to its own file.
        subst["{EVENTS}"] = os.path.join(raw, "events.%d.jsonl" % n)
        if "ffi" in run:
            # A C-ABI run: the config goes to agent_create, the plan's steps to the driver.
            ffi = run["ffi"]
            cfg_path = os.path.join(raw, "ffi-config.%d.json" % n)
            plan_path = os.path.join(raw, "ffi-plan.%d.txt" % n)
            with open(cfg_path, "w") as f:
                f.write(expand(json.dumps(ffi["config"])))
            with open(plan_path, "w") as f:
                f.write("\n".join(expand(step) for step in ffi["plan"]) + "\n")
            if not args.ffi_driver:
                sys.exit("scenario %s needs --ffi-driver" % sdir)
            argv = [os.path.abspath(args.ffi_driver), cfg_path, plan_path, subst["{EVENTS}"],
                    os.path.join(srv_out, "triggers.log")]
        elif "launcher" in run:
            argv = None
        else:
            argv = [binary] + [expand(a) for a in run["args"]]
        if argv is None:
            results.append(run_launcher(run["launcher"], args, env, root, raw, n, expand, subst))
            continue
        stdout_path = os.path.join(raw, "stdout.%d" % n)
        stderr_path = os.path.join(raw, "stderr.%d" % n)
        with open(stdout_path, "wb") as out, open(stderr_path, "wb") as err:
            stdin = subprocess.DEVNULL
            proc = subprocess.Popen(argv, cwd=work, env=env, stdout=out, stderr=err, stdin=stdin)
            sig = run.get("signal")
            if sig:
                # {"on": "<regex over triggers.log>", "send": "SIGINT", "delay_ms": 0}
                ok = wait_for(os.path.join(srv_out, "triggers.log"), sig["on"], 60)
                time.sleep(sig.get("delay_ms", 0) / 1000.0)
                if ok and proc.poll() is None:
                    proc.send_signal(getattr(signal, sig["send"]))
            try:
                code = proc.wait(timeout=run.get("timeout_s", 120))
            except subprocess.TimeoutExpired:
                proc.kill()
                code = "timeout"
        results.append({"argv": argv, "exit": code, "stdout": stdout_path, "stderr": stderr_path,
                        "events": subst["{EVENTS}"]})
        # Later runs name what this one created: its session, a parked action.
        try:
            res = json.loads(open(stdout_path, encoding="utf-8").read() or "null")
        except ValueError:
            res = None
        if isinstance(res, dict):
            if res.get("session_id"):
                subst["{SESSION_ID}"] = res["session_id"]
            parked = res.get("parked") or {}
            if isinstance(parked, dict):
                if parked.get("action_id"):
                    subst["{ACTION_ID}"] = parked["action_id"]
                if parked.get("session_id"):
                    subst["{SESSION_ID}"] = parked["session_id"]

    server.terminate()
    server.wait(timeout=5)

    masker = Masker(sorted([
        (work, "<WORKDIR>"), (os.path.realpath(work), "<WORKDIR>"),
        (baton_home, "<BATON_HOME>"), (os.path.realpath(baton_home), "<BATON_HOME>"),
        (home, "<HOME>"), (os.path.realpath(home), "<HOME>"),
        (raw, "<RAW>"), (os.path.realpath(raw), "<RAW>"),
        (root, "<ROOT>"), (os.path.realpath(root), "<ROOT>"),
        ("127.0.0.1:%s" % port, "127.0.0.1:<PORT>"),
    ], key=lambda p: -len(p[0])))

    # Golden output, rebuilt from scratch each recording.
    # The previous recording goes to the system trash, never deleted outright.
    stale = [os.path.join(sdir, n) for n in sorted(os.listdir(sdir))
             if n in ("exchanges", "events.jsonl", "result.json", "stderr.txt", "stdout.txt", "run.json")
             or re.match(r"(events|result|stderr|stdout)\.\d+\.", n) or n.startswith("adk-")]
    if stale:
        subprocess.run(["trash"] + stale, check=True, stdout=subprocess.DEVNULL)
    os.makedirs(os.path.join(sdir, "exchanges"))
    ex_dir = os.path.join(srv_out, "exchanges")
    for name in sorted(os.listdir(ex_dir)) if os.path.isdir(ex_dir) else []:
        with open(os.path.join(ex_dir, name), encoding="utf-8", errors="replace") as f:
            body = f.read()
        with open(os.path.join(sdir, "exchanges", name), "w") as g:
            g.write(masker.text(body))

    multi = len(results) > 1
    for n, r in enumerate(results, 1):
        suffix = (".%d" % n) if multi else ""
        events_src = r["events"]
        if os.path.exists(events_src):
            with open(events_src, encoding="utf-8") as f, \
                    open(os.path.join(sdir, "events%s.jsonl" % suffix), "w") as g:
                g.write(masker.text(f.read()))
        out = open(r["stdout"], encoding="utf-8", errors="replace").read()
        if out.strip():
            try:
                json.loads(out)
                name = "result%s.json" % suffix
            except ValueError:
                name = "stdout%s.txt" % suffix
            with open(os.path.join(sdir, name), "w") as g:
                g.write(masker.text(out))
        for name, (status, body) in r.get("saved", {}).items():
            with open(os.path.join(sdir, name), "w") as g:
                g.write(masker.text(body))
            r.setdefault("http", {})[name] = status
        err = open(r["stderr"], encoding="utf-8", errors="replace").read()
        err = re.sub(r"\x1b\[[0-9;]*m", "", err)
        with open(os.path.join(sdir, "stderr%s.txt" % suffix), "w") as g:
            g.write(masker.text(err))

    def masked_env():
        out = {}
        for k, v in sorted(env.items()):
            out[k] = "<KEY>" if ("KEY" in k or "TOKEN" in k) and v else masker.text(v)
        return out

    dump(os.path.join(sdir, "run.json"), {
        "binary": {"path_basename": os.path.basename(binary), "sha256": sha256(binary)},
        "env": masked_env(),
        "runs": [{"argv": [masker.text(a) for a in r["argv"][1:]], "exit": r["exit"]}
                 if "ffi" not in run and "launcher" not in run else
                 {"launcher": json.loads(masker.text(expand(json.dumps(run["launcher"])))),
                  "http_status": r.get("http", {}), "exit": r["exit"]}
                 if "launcher" in run else
                 {"ffi_config": json.loads(masker.text(expand(json.dumps(run["ffi"]["config"])))),
                  "ffi_plan": [masker.text(expand(st)) for st in run["ffi"]["plan"]], "exit": r["exit"]}
                 for r, run in zip(results, runs)],
        "unanswered_requests": sum(1 for n in os.listdir(ex_dir) if n.endswith("request.json")
                                   and load(os.path.join(ex_dir, n)).get("served_by") in
                                   ("unmatched", "exhausted")) if os.path.isdir(ex_dir) else 0,
    })
    if args.keep:
        shutil.copytree(raw, args.keep, dirs_exist_ok=True)
        shutil.copytree(root, os.path.join(args.keep, "root"), dirs_exist_ok=True, symlinks=True)
    print(json.dumps({"scenario": os.path.basename(sdir), "exits": [r["exit"] for r in results]}))


if __name__ == "__main__":
    main()
