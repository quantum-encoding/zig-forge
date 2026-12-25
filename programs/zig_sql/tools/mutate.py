#!/usr/bin/env python3
"""Mutation tests: break one rule at a time and see the suite turn red.

    python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig [NAME...]

Works on a copy in a temporary directory, so the tree is never left broken. A mutant that
does not compile is a fault of this list, not a catch. Prints a table for MUTATIONS.md.
"""
import os, re, resource, shutil, signal, subprocess, sys, tempfile

# A mutant may loop allocating. Every process of a run, the compiler included, gets this much
# address space and no more; running into it is an ordinary allocation failure.
MEMORY = 4 << 30
# Mutants that are meant to be caught by running out of it: they remove a bound.
UNBOUNDED = {"limit-nodes"}


def limit():
    resource.setrlimit(resource.RLIMIT_AS, (MEMORY, MEMORY))
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))


def run(cmd, cwd, seconds):
    """Output and exit code; on a timeout the whole process group dies, not just zig."""
    p = subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, preexec_fn=limit, start_new_session=True)
    try:
        return p.communicate(timeout=seconds)[0].decode("utf-8", "replace"), p.returncode
    finally:
        try: os.killpg(p.pid, signal.SIGKILL)
        except ProcessLookupError: pass
        p.wait()


M = [
    # name, what it breaks, file, old, new
    ("affinity-compare", "text is not converted when compared with a number", "value.zig", "if (x == .text) x = numericText(x.text, false);", "if (x == .text) x = .{ .text = x.text };"),
    ("affinity-store", "a real with an integer value stays real in an INTEGER column", "value.zig", ".real => |r| return exactInt(r, false),", ".real => |r| return .{ .real = r },"),
    ("int-real-order", "integers are rounded when compared with reals", "value.zig", "if (i != t) return std.math.order(i, t);", "if (i != t) return std.math.order(@as(f64, @floatFromInt(i)), r);"),
    ("nocase", "NOCASE compares bytes", "value.zig", "std.math.order(std.ascii.toLower(p), std.ascii.toLower(q))", "std.math.order(p, q)"),
    ("key-rest", "index keys drop what a double cannot hold", "codec.zig", ".rest = rest };", ".rest = rest & 0 };"),
    ("key-zero-byte", "a NUL inside a key is not escaped", "codec.zig", "if (c == 0) try out.append(a, 0xff);", "if (c == 0) try out.append(a, 0x01);"),
    ("record-bounds", "a record's text may run past its end", "codec.zig", "if (n > bytes.len - at.*) return error.Corrupt;", "if (n > bytes.len) return error.Corrupt;"),
    ("null-and", "NULL AND 0 is NULL", "eval.zig", "if (r == false) return .{ .int = 0 };\n            return if (l == null or r == null) .null else .{ .int = 1 };", "return if (l == null or r == null) .null else .{ .int = @intFromBool(r.?) };"),
    ("null-not-in", "NOT IN ignores a NULL in the list", "eval.zig", "return if (unknown) .null else Value.fromBool(n.not);", "return if (unknown and !n.not) .null else Value.fromBool(n.not);"),
    ("in-set-null", "IN (SELECT ...) ignores a NULL among the rows", "exec.zig", "return if (set.has_null) null else false;", "return false;"),
    ("int-overflow", "integer addition wraps", "eval.zig", "return if (r[1] == 0) .{ .int = r[0] } else null;", "return .{ .int = r[0] };"),
    ("sum-overflow", "sum() of integers never reports an overflow", "agg.zig", "s.overflow = true;", "s.overflow = false;"),
    ("sum-error-term", "sums of reals are not compensated", "agg.zig", "return if (std.math.isFinite(s.err)) s.sum + s.err else s.sum;", "return s.sum;"),
    ("like-escape", "LIKE ignores ESCAPE", "func.zig", "if (escape != null and pc == escape.?) {", "if (escape != null and pc == escape.? + 1) {"),
    ("left-join-pad", "LEFT JOIN drops rows without a match", "exec.zig", "if (!s.l.left or s.matched) return false;", "if (true) return false;"),
    ("left-join-where", "WHERE narrows the right table of a LEFT JOIN before the join", "optimize.zig", "if (p.kinds[i] == .left and t.left != s) continue;", ""),
    ("range-inclusive", "an index range leaves out its inclusive upper bound", "exec.zig", "above = b.inclusive != low;", "above = low and !b.inclusive;"),
    ("index-collation", "an index is used whatever its collation", "optimize.zig", "return c.coll == ic.coll and ix.table", "return ix.table"),
    ("index-affinity", "an index is used whatever the comparison converts", "optimize.zig", " and ix.table.cols[ic.col].aff.indexable(c.aff);", ";"),
    ("sort-skip-join", "a join is taken as sorted by keys of its later tables", "optimize.zig", "if (sel.loops.len == 1) return true;", "if (sel.loops.len > 0) return true;"),
    ("sort-skip-cut", "an index with cut keys still replaces a sort", "optimize.zig", "if (ix.long_keys) return false;", ""),
    ("group-minmax-row", "a bare column beside max() comes from the first row", "agg.zig", "and s.g.bare and !fresh) try s.keepRow(n, f);", "and s.g.bare and fresh) try s.keepRow(n, f);"),
    ("distinct-agg", "DISTINCT inside aggregates is ignored", "agg.zig", "if (c.distinct and !try", "if (false and !try"),
    ("unique", "UNIQUE is not checked", "dml.zig", "const other = (try w.findEqual(ix, vals, self)) orelse continue;", "const other = (try w.findEqual(ix, vals, self)) orelse continue;\n                if (other != 0) continue;"),
    ("unique-cut", "two cut keys with the same start clash", "dml.zig", "if (!equal) continue;", "if (!equal) return id;"),
    ("not-null", "NOT NULL is not checked", "dml.zig", "if (vals[i] != .null) continue;\n            var action", "if (vals[i] != .null or i >= 0) continue;\n            var action"),
    ("check", "CHECK constraints are not enforced", "dml.zig", "if ((try ev.eval(w.env, c.x, &f, tmp)).truth() != false) continue;", "if ((try ev.eval(w.env, c.x, &f, tmp)).truth() != null) continue;"),
    ("fk-child", "a child without a parent is accepted", "dml.zig", "try list.add(fk.child.id, n, .{ .child = row[fk.child.cols.len].int });", "if (n > 1000) try list.add(fk.child.id, n, .{ .child = row[fk.child.cols.len].int });"),
    ("fk-parent", "a parent with children may be deleted", "dml.zig", ".no_action => try (if (fk.deferred) w.later else &w.now).add(fk.child.id, n, .{ .parent = key }),", ".no_action => std.mem.doNotOptimizeAway(n),"),
    ("fk-deferred", "deferred foreign keys are not checked at COMMIT", "conn.zig", "if (c.suspects.list.items.len > 0) try c.checkDeferred(t);", ""),
    ("index-stale", "UPDATE leaves the old index entry", "dml.zig", "if (!try w.tx.delete(was)) return w.corrupt();\n            try w.tx.put(now, \"\");", "try w.tx.put(now, \"\");"),
    ("undo", "a failed statement inside BEGIN is not undone", "conn.zig", "error.Io else tx.rollbackTo(mark);", "error.Io else tx.rollbackTo(tx.undo.items.len);"),
    ("undo-order", "undo restores the oldest change first and loses it", "store.zig", "if (u.old) |o| {\n                tx.txn.put(u.key, o)", "if (u.old) |o| {\n                if (tx.undo.items.len == mark + 1) tx.txn.put(u.key, \"\") catch {} else tx.txn.put(u.key, o)"),
    ("autocommit-split", "every statement inside BEGIN commits by itself", "conn.zig", "if (c.savepoints.items.len == 0) tx.dropUndo(mark);", "if (c.savepoints.items.len == 0) tx.dropUndo(mark);\n            if (c.savepoints.items.len == 0 and tx.refs == 2) {\n                w.cursor.close();\n                exec.closeAll(&st.env);\n                try tx.commit();\n                tx.release();\n                c.tx = null;\n                st.env.tx = try store.Tx.beginRead(c.a, c.db, &c.limits);\n            }"),
    ("lost-update", "a transaction writes over commits it has not seen", "conn.zig", "if (w.txn.id != have.txn.id + 1) {", "if (w.txn.id < have.txn.id) {"),
    ("schema-stale", "a prepared statement keeps its old plan", "conn.zig", "if (st.sch != null and st.sch != sch) try st.bindPlan(tx);", ""),
    ("limit-depth", "SELECT nesting is not bounded by its limit", "bind.zig", "if (b.depth > b.limits.select_depth)", "if (b.depth > b.limits.select_depth + 100000)"),
    ("limit-nodes", "view expansion is not bounded", "bind.zig", "if (b.nodes > b.limits.nodes)", "if (b.nodes == 0)"),
    ("rowid-bound", "a real rowid bound is rounded the wrong way", "exec.zig", "if (end == .lo) @floor(r) else @ceil(r)", "if (end == .lo) @ceil(r + 0.6) else @floor(r - 0.6)"),
    ("hash-chain", "a hash join finds only the first of several equal rows", "exec.zig", "s.chain = s.hash.next.items[s.chain];", "s.chain = Hash.end;"),
]

# Stopping this script stops what it started: `run` cleans up on the way out.
signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
zig, only = sys.argv[1], sys.argv[2:]
work = tempfile.mkdtemp(prefix="zig-sql-mutants-")
for p in ("zig_sql", "zig_db"):
    shutil.copytree(os.path.join(here, "..", p), os.path.join(work, p), ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
root = os.path.join(work, "zig_sql")
bad = []
for name, what, file, old, new in M:
    if only and name not in only: continue
    path = os.path.join(root, "src", file)
    text = open(path).read()
    if text.count(old) < 1: sys.exit("%s: the code to change is not in %s" % (name, file))
    open(path, "w").write(text.replace(old, new, 1))
    try:
        out, code = run([zig, "build", "test", "-j2"], root, 600)
        red = sorted(set(re.findall(r"error: '[a-z_]+\.test\.(.*?)' (?:failed|terminated|timed)", out)))
        if "TOTAL scripts" in out: red.append("sqllogictest scripts")
        broken = re.search(r"src/[a-z_]+\.zig:\d+:\d+: error: .*", out) if not red else None
        result = "DOES NOT COMPILE " + broken.group(0) if broken else "red" if code else "SURVIVED"
        if "OutOfMemory" in out and name not in UNBOUNDED: result = "RAN OUT OF MEMORY"
    except subprocess.TimeoutExpired:
        red, result = ["the suite hangs"], "red"
    open(path, "w").write(text)
    if result != "red": bad.append(name)
    print("| `%s`: %s | `src/%s` | %s | %s |" % (name, what, file, result, "; ".join(red[:4]) + (" and %d more" % (len(red) - 4) if len(red) > 4 else "")), flush=True)
print("%d not caught: %s" % (len(bad), ", ".join(bad)) if bad else "all caught")
shutil.rmtree(work, ignore_errors=True)
sys.exit(1 if bad else 0)
