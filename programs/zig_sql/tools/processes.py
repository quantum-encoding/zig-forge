#!/usr/bin/env python3
"""Several zig-sql processes on one file, some killed at random moments.

    python3 -I tools/processes.py zig-out/bin/zig-sql [SECONDS] [PROCESSES] [SEED]

Each process moves amounts between accounts and logs every move in the same transaction. A
reader checks all the while that the sum never changes. At the end: every move a process was
told is committed is there, none is there twice, the balances follow from the log, and
integrity_check passes.
"""
import os, random, subprocess, sys, tempfile, threading, time

exe = os.path.abspath(sys.argv[1])
seconds, procs, seed = (int(x) for x in (sys.argv[2:] + ["20", "4", "1"][len(sys.argv) - 2:]))
ACCOUNTS = 20
path = os.path.join(tempfile.mkdtemp(prefix="zig-sql-procs-"), "bank.db")
stop = time.time() + seconds
told, asked, bad, stats = [], set(), [], {"moves": 0, "kills": 0, "reads": 0, "refused": 0}
lock = threading.Lock()


def shell():
    return subprocess.Popen([exe, path], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, bufsize=0)


def ask(p, sql):
    """The lines `sql` prints, or None if the process died first."""
    try:
        p.stdin.write((sql + "\nSELECT 'done';\n").encode())
        out = []
        while True:
            line = p.stdout.readline()
            if not line: return None
            line = line.decode().rstrip("\n")
            if line == "done": return out
            out.append(line)
    except (BrokenPipeError, ConnectionResetError):
        return None


def once(sql):
    r = subprocess.run([exe, path, sql], capture_output=True, text=True)
    if r.returncode or r.stderr: sys.exit("%s: %s" % (sql, r.stdout + r.stderr))
    return r.stdout.split()


def writer(k):
    r = random.Random(seed * 1000 + k)
    n = 0
    while time.time() < stop:
        p = shell()
        killer = threading.Timer(r.random() * .4, p.kill)
        killer.start()
        while time.time() < stop:
            n += 1
            move = "%d:%d" % (k, n)
            a, b, x = r.randrange(ACCOUNTS), r.randrange(ACCOUNTS), r.randrange(100)
            asked.add(move)
            out = ask(p, "BEGIN IMMEDIATE; UPDATE account SET sum = sum - %d WHERE id = %d; UPDATE account SET sum = sum + %d WHERE id = %d; INSERT INTO move VALUES('%s', %d, %d, %d); COMMIT;" % (x, a, x, b, move, a, b, x))
            if out is None:
                with lock: stats["kills"] += 1
                break
            if out:
                # Refused as a whole: nothing of it may be there.
                with lock:
                    stats["refused"] += 1
                    if not any("locked" in l or "busy" in l.lower() for l in out): bad.append("%s: %s" % (move, out))
                ask(p, "ROLLBACK;")
                continue
            with lock:
                told.append(move)
                stats["moves"] += 1
        killer.cancel()
        p.kill()
        p.wait()


def reader():
    p = shell()
    while time.time() < stop:
        out = ask(p, "SELECT sum(sum) FROM account; BEGIN; SELECT (SELECT sum(sum * id) FROM account) - (SELECT coalesce(sum((dst - src) * x), 0) FROM move); COMMIT;")
        if out != [str(1000 * ACCOUNTS), str(1000 * ACCOUNTS * (ACCOUNTS - 1) // 2)]:
            bad.append("a reader saw %s" % out)
            break
        stats["reads"] += 1
    p.kill()
    p.wait()


once("CREATE TABLE account(id INTEGER PRIMARY KEY, sum INT NOT NULL); CREATE TABLE move(name TEXT PRIMARY KEY, src INT REFERENCES account, dst INT REFERENCES account, x INT); CREATE INDEX by_src ON move(src);")
once("INSERT INTO account VALUES" + ",".join("(%d,1000)" % i for i in range(ACCOUNTS)))
threads = [threading.Thread(target=writer, args=(k,)) for k in range(procs)] + [threading.Thread(target=reader)]
for t in threads: t.start()
for t in threads: t.join()
there = once("SELECT name FROM move")
if len(there) != len(set(there)): bad.append("a move is there twice")
if set(told) - set(there): bad.append("committed but gone: %s" % sorted(set(told) - set(there))[:5])
if set(there) - asked: bad.append("moves nobody made")
if once("PRAGMA integrity_check") != ["ok"]: bad.append("integrity_check")
if once("SELECT count(*) FROM account a WHERE sum <> 1000 + (SELECT coalesce(sum(x), 0) FROM move WHERE dst = a.id) - (SELECT coalesce(sum(x), 0) FROM move WHERE src = a.id)") != ["0"]: bad.append("balances do not follow from the log")
print(", ".join("%s %d" % kv for kv in stats.items()), "in %d s by %d processes, seed %d:" % (seconds, procs, seed), "; ".join(bad) if bad else "all well")
sys.exit(1 if bad else 0)
