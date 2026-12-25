#!/usr/bin/env python3
"""Differential test: generated SQL, run by the sqlite3 program and by zig-sql.

    python3 -I tools/diff.py --zig zig-out/bin/zig-sql --seed 1 --scripts 200
    python3 -I tools/diff.py ... --save testdata/diff-1.txt     # keep SQL and sqlite3's answers

Each script makes tables with random schemas, indexes and rows, then mixes queries with
changes. Every statement's rows (`quote` mode, so types show) and whether it failed must be
the same. Rows are compared in order only when an ORDER BY fixes it. Results that differ only
in which of two equal values they show (1 or 1.0, 'a' or 'A') are counted apart.
"""
import argparse, os, random, re, subprocess, sys, tempfile

MARK = "=====%d"


class Gen:
    def __init__(self, seed):
        self.r = random.Random(seed)
        self.tables = {}      # name -> [(column, type, collation)]
        self.n = 0
        self.depth = 0

    def pick(self, *xs):
        return self.r.choice(xs)

    def chance(self, p):
        return self.r.random() < p

    # -- values and expressions -------------------------------------------------------

    def lit(self):
        r = self.r
        k = r.random()
        if k < .40: return str(r.randint(-5, 12))
        if k < .48: return "NULL"
        if k < .60: return self.pick("0.5", "2.0", "-1.5", "3.25", "1e3", "10.0", "0.1", "7.0")
        if k < .85: return "'" + self.pick("", "a", "A", "b", "ab", "aB ", "5", "05", "5.0", " 7", "1e1", "x_y", "-3", "abc", "B") + "'"
        if k < .90: return self.pick("x''", "x'61'", "x'0041'", "x'35'")
        return self.pick("9223372036854775806", "-9223372036854775808", "9007199254740993", "4611686018427387904", "1e18", "123456789")

    def col(self, scope, want=None):
        cols = [(a, c) for a, cs in scope for c in cs]
        if not cols: return self.lit()
        a, c = self.r.choice(cols)
        return a + "." + c

    def expr(self, scope, d=0, agg=False):
        r = self.r
        if agg and r.random() < .5 and d < 3: return self.aggregate(scope)
        k = r.random()
        if d > 3 or k < .30: return self.col(scope) if not agg and self.chance(.75) else self.lit()
        e = lambda: self.expr(scope, d + 1, agg)
        if k < .45: return "(%s %s %s)" % (e(), self.pick("+", "-", "*", "/", "%", "||", "&", "|", "<<", ">>"), e())
        if k < .58: return "(%s %s %s)" % (e(), self.pick("=", "<", "<=", ">", ">=", "<>", "IS", "IS NOT", "=="), e())
        if k < .64: return "(%s %s %s)" % (e(), self.pick("AND", "OR"), e())
        if k < .68: return "(%s %s)" % (self.pick("-", "+", "~", "NOT"), e())
        if k < .71: return "(%s %s)" % (e(), self.pick("IS NULL", "NOTNULL", "IS TRUE", "IS NOT FALSE"))
        if k < .75: return "(%s %sBETWEEN %s AND %s)" % (e(), self.pick("", "NOT "), e(), e())
        if k < .79: return "(%s %sIN (%s))" % (e(), self.pick("", "NOT "), ", ".join(e() for _ in range(r.randint(1, 4))))
        if k < .82: return "CASE WHEN %s THEN %s ELSE %s END" % (e(), e(), e())
        if k < .84: return "CASE %s WHEN %s THEN %s WHEN %s THEN %s END" % (e(), e(), e(), e(), e())
        if k < .87: return "CAST(%s AS %s)" % (e(), self.pick("INTEGER", "TEXT", "REAL", "NUMERIC", "BLOB"))
        if k < .89: return "(%s %sLIKE %s)" % (e(), self.pick("", "NOT "), self.pick("'a%'", "'%b'", "'_'", "'%5%'", e()))
        if k < .90: return "(%s GLOB %s)" % (e(), self.pick("'a*'", "'[a-b]*'", "'?'", "'*[^0-9]'"))
        if k < .92: return "(%s COLLATE %s)" % (e(), self.pick("NOCASE", "RTRIM", "BINARY"))
        if k < .94 and self.tables and self.depth < 2 and not agg: return self.subexpr(scope, e)
        f = self.pick("abs(%s)", "length(%s)", "upper(%s)", "lower(%s)", "typeof(%s)", "quote(%s)", "hex(%s)", "round(%s)", "round(%s, 2)",
                      "coalesce(%s, %s)", "ifnull(%s, %s)", "nullif(%s, %s)", "min(%s, %s)", "max(%s, %s)", "substr(%s, 2)", "substr(%s, %s, %s)",
                      "instr(%s, %s)", "replace(%s, 'a', %s)", "trim(%s)", "ltrim(%s, 'a')", "rtrim(%s)", "sign(%s)", "iif(%s, %s, %s)", "unicode(%s)", "octet_length(%s)", "concat(%s, %s)")
        return f % tuple(e() for _ in range(f.count("%s")))

    def subexpr(self, scope, e):
        self.depth += 1
        t = self.r.choice(list(self.tables))
        a = "s%d" % self.next()
        inner = [(a, self.names(t))] + (scope if self.chance(.6) else [])
        where = " WHERE " + self.expr(inner, 2) if self.chance(.8) else ""
        k = self.r.random()
        if k < .35: s = "(%sEXISTS (SELECT 1 FROM %s %s%s))" % (self.pick("", "NOT "), t, a, where)
        elif k < .7: s = "(%s %sIN (SELECT %s FROM %s %s%s))" % (e(), self.pick("", "NOT "), self.expr([(a, self.names(t))], 3), t, a, where)
        else: s = "(SELECT %s(%s.%s) FROM %s %s%s)" % (self.pick("count", "min", "max"), a, self.r.choice(self.names(t)), t, a, where)
        self.depth -= 1
        return s

    def aggregate(self, scope):
        c = self.expr(scope, 3)
        f = self.pick("count(*)", "count(%s)", "sum(%s)", "avg(%s)", "min(%s)", "max(%s)", "total(%s)", "count(DISTINCT %s)", "sum(DISTINCT %s)")
        s = f % c if "%s" in f else f
        if self.chance(.1): s += " FILTER (WHERE %s)" % self.expr(scope, 3)
        return s

    def next(self):
        self.n += 1
        return self.n

    def names(self, t):
        return [c for c, _, _ in self.tables[t]]

    # -- statements ---------------------------------------------------------------------

    def create(self):
        t = "t%d" % self.next()
        cols, defs = [], []
        for i in range(self.r.randint(2, 5)):
            c = "abcde"[i]
            ty = self.pick("INTEGER", "INT", "TEXT", "VARCHAR(5)", "REAL", "NUMERIC", "BLOB", "")
            co = self.pick("", "", "", "", "NOCASE", "RTRIM")
            d = c + " " + ty
            if i == 0 and self.chance(.5):
                d = c + " INTEGER PRIMARY KEY"
            else:
                if co: d += " COLLATE " + co
                if self.chance(.12): d += " UNIQUE"
                if self.chance(.1): d += " NOT NULL"
                if self.chance(.1): d += " DEFAULT " + self.pick("5", "'d'", "(1+1)", "-2.5")
                if self.chance(.08): d += " CHECK (%s %s %s)" % (c, self.pick("<>", "<", ">"), self.lit())
            cols.append((c, ty, co))
            defs.append(d)
        if self.chance(.15): defs.append("UNIQUE (%s, %s)" % (cols[0][0], cols[1][0]))
        self.tables[t] = cols
        return "CREATE TABLE %s(%s)" % (t, ", ".join(defs))

    def index(self):
        t = self.r.choice(list(self.tables))
        cs = self.names(t)
        self.r.shuffle(cs)
        cs = cs[:self.r.randint(1, len(cs))]
        return "CREATE %sINDEX i%d ON %s(%s)" % (self.pick("", "", "", "UNIQUE "), self.next(), t,
            ", ".join(c + self.pick("", "", "", " DESC", " COLLATE NOCASE") for c in cs))

    def insert(self):
        t = self.r.choice(list(self.tables))
        cs = self.names(t)
        if self.chance(.2): cs = cs[1:]
        verb = self.pick("INSERT", "INSERT", "INSERT OR IGNORE", "INSERT OR REPLACE", "REPLACE", "INSERT OR FAIL")
        first = lambda c: self.lit().replace("9223372036854775806", "77") if c == "a" else self.lit()
        rows = ", ".join("(%s)" % ", ".join(first(c) for c in cs) for _ in range(self.r.randint(1, 5)))
        if self.chance(.1) and verb == "INSERT":
            c = cs[0]
            return "INSERT INTO %s(%s) VALUES %s ON CONFLICT DO NOTHING" % (t, ", ".join(cs), rows)
        if self.chance(.08):
            return "%s INTO %s(%s) SELECT %s FROM %s ORDER BY rowid" % (verb, t, ", ".join(cs), ", ".join(self.expr([(t, self.names(t))], 2) for _ in cs), t)
        return "%s INTO %s(%s) VALUES %s" % (verb, t, ", ".join(cs), rows)

    def change(self):
        t = self.r.choice(list(self.tables))
        s = [(t, self.names(t))]
        where = " WHERE " + self.expr(s, 1)
        if self.chance(.35): return "DELETE FROM %s%s" % (t, where)
        sets = ", ".join("%s = %s" % (c, self.expr(s, 2)) for c in self.r.sample(self.names(t), self.r.randint(1, 2)))
        return "UPDATE %s%s SET %s%s" % (self.pick("", "", "OR IGNORE ", "OR REPLACE "), t, sets, where if self.chance(.85) else "")

    def query(self):
        """SQL and whether its row order is fixed."""
        r = self.r
        scope, frm = [], ""
        for i in range(self.pick(1, 1, 1, 2, 2, 3)):
            t = r.choice(list(self.tables))
            a = "q%d" % self.next()
            src = t if not self.chance(.12) else "(SELECT * FROM %s WHERE %s)" % (t, self.expr([(t, self.names(t))], 2))
            before = list(scope)
            names = self.names(t)
            if self.chance(.06):
                names = ["m", "n"]
                part = lambda: "SELECT %s AS m, %s AS n FROM %s" % (self.expr([(t, self.names(t))], 2), self.col([(t, self.names(t))]), t)
                src = "(%s%s)" % (part(), "".join(" %s %s" % (self.pick("UNION", "UNION ALL"), part()) for _ in range(r.randint(0, 2))))
            scope.append((a, names))
            if i == 0: frm = "%s AS %s" % (src, a)
            else:
                k = r.random()
                if before and k < .85: cond = "%s = %s" % (self.col(before), self.col(scope[-1:])) if self.chance(.8) else self.expr(scope, 2)
                if k < .45: frm += " JOIN %s AS %s ON %s" % (src, a, cond)
                elif k < .85: frm += " LEFT JOIN %s AS %s ON %s" % (src, a, cond)
                else: frm += ", %s AS %s" % (src, a)
        where = " WHERE " + self.predicate(scope) if self.chance(.75) else ""
        n = r.randint(1, 4)
        if self.chance(.25):
            keys = [self.col(scope) for _ in range(r.randint(0, 2))]
            cols = keys + [self.expr(scope, 0, True) if self.chance(.3) else self.aggregate(scope) for _ in range(n)]
            sql = "SELECT %s FROM %s%s" % (", ".join(cols), frm, where)
            if keys: sql += " GROUP BY " + ", ".join(keys)
            if keys and self.chance(.3): sql += " HAVING " + self.expr(scope, 1, True)
            n = len(cols)
        else:
            cols = [self.expr(scope, 1) if self.chance(.5) else self.col(scope) for _ in range(n)]
            sql = "SELECT %s%s FROM %s%s" % (self.pick("", "", "", "DISTINCT "), ", ".join(cols), frm, where)
            if self.chance(.12):
                t = r.choice(list(self.tables))
                sql += " %s SELECT %s FROM %s" % (self.pick("UNION", "UNION ALL", "EXCEPT", "INTERSECT"), ", ".join(self.expr([(t, self.names(t))], 2) for _ in range(n)), t)
        if self.chance(.5):
            # Every column is a key, so ties are equal rows and LIMIT is decided.
            order = list(range(1, n + 1))
            r.shuffle(order)
            sql += " ORDER BY " + ", ".join("%d%s" % (i, self.pick("", "", " DESC", " ASC NULLS LAST", " DESC NULLS FIRST")) for i in order)
            if self.chance(.4): sql += " LIMIT %d" % r.randint(0, 6)
            if "LIMIT" in sql and self.chance(.4): sql += " OFFSET %d" % r.randint(0, 3)
            return sql, True
        return sql, False

    def predicate(self, scope):
        """Mostly shapes an index can serve."""
        if self.chance(.3): return self.expr(scope, 1)
        parts = []
        for _ in range(self.r.randint(1, 3)):
            c = self.col(scope)
            parts.append(self.pick(
                "%s = %s" % (c, self.lit()), "%s %s %s" % (c, self.pick("<", "<=", ">", ">="), self.lit()), "%s %s %s" % (self.lit(), self.pick("<", "=", ">="), c),
                "%s BETWEEN %s AND %s" % (c, self.lit(), self.lit()), "%s IN (%s, %s, %s)" % (c, self.lit(), self.lit(), self.lit()),
                "%s IS NULL" % c, "%s IS %s" % (c, self.lit()), self.expr(scope, 2)))
        return " AND ".join(parts)

    def script(self, steps):
        out = [(self.create(), False) for _ in range(self.r.randint(1, 3))]
        for _ in range(self.r.randint(2, 6)): out.append((self.insert(), False))
        inside = False
        for _ in range(steps):
            k = self.r.random()
            if k < .60: out.append(self.query())
            elif k < .82:
                out.append((self.insert() if k < .72 else self.change(), False))
                # After the largest rowid SQLite picks new ones at random: nothing to compare.
                out += [("DELETE FROM %s WHERE rowid > 9000000000000000000" % t, False) for t in self.tables]
            elif k < .90: out.append((self.index(), False))
            elif k < .96:
                out.append((self.pick("COMMIT", "ROLLBACK") if inside else "BEGIN", False))
                inside = not inside
            else:
                t = self.r.choice(list(self.tables))
                out.append(("SELECT * FROM %s ORDER BY rowid" % t, True))
        if inside: out.append(("COMMIT", False))
        for t in self.tables: out.append(("SELECT rowid, * FROM %s ORDER BY rowid" % t, True))
        return out


def run(cmd, script, prologue=""):
    text = prologue + "".join("%s;\nSELECT '%s';\n" % (q, MARK % i) for i, (q, _) in enumerate(script))
    p = subprocess.run(cmd, input=text.encode(), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60)
    results, cur, want = [], [], 0
    out = p.stdout.decode("latin-1")
    if prologue: out = out.split("'START'\n", 1)[1]
    for line in out.split("\n"):
        if line == "'" + MARK % want + "'":
            results.append(cur)
            cur, want = [], want + 1
        elif line: cur.append(line)
    return results, p.returncode


# Moving an outer condition into the parts of a UNION ALL subquery changes which affinity it is
# compared under, so SQLite's answer then depends on its optimizer. Ask it without that.
SQLITE_PROLOGUE = ".testctrl optimizations 4096\nSELECT 'START';\n"


def canon(rows, ordered):
    """Failures compare as failures: messages differ between versions of SQLite too."""
    if any("rror" in l.split(":")[0] and not l.startswith("'") for l in rows): return ["ERROR"]
    return rows if ordered else sorted(rows)


def loose(q, rows):
    """1 and 1.0 are equal, and 'a' and 'A' may be: SQL leaves open which stands for a group."""
    if re.search(r"UNION|DISTINCT|INTERSECT|EXCEPT|GROUP BY", q): rows = [l.lower() for l in rows]
    return [re.sub(r"(?<![\w'.])(-?\d+)\.0(?!\d)", r"\1", l) for l in rows]


def only(x, y):
    """Where x first departs from y, for the report."""
    k = next((i for i in range(len(x)) if i >= len(y) or x[i] != y[i]), len(x))
    return "%d rows, from row %d: %s" % (len(x), k, x[k:k + 4])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--zig", required=True)
    ap.add_argument("--sqlite", default="sqlite3")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--scripts", type=int, default=100)
    ap.add_argument("--steps", type=int, default=60)
    ap.add_argument("--stop", type=int, default=5, help="stop after this many differences")
    ap.add_argument("--save")
    a = ap.parse_args()
    same = ties = diffs = errors = 0
    saved = []
    for seed in range(a.seed, a.seed + a.scripts):
        script = Gen(seed).script(a.steps)
        theirs, _ = run([a.sqlite, "-batch", "-init", "/dev/null", "-quote", ":memory:"], script, SQLITE_PROLOGUE)
        ours, code = run([a.zig, "-mode", "quote"], script)
        if a.save: saved.append(("NEW DATABASE", False, []))
        if len(theirs) != len(script): sys.exit("seed %d: sqlite3 answered %d of %d" % (seed, len(theirs), len(script)))
        for i, (q, ordered) in enumerate(script):
            x = canon(theirs[i], ordered)
            y = canon(ours[i], ordered) if i < len(ours) else ["NO ANSWER (exit %d)" % code]
            errors += x == ["ERROR"]
            if a.save: saved.append((q, ordered, x))
            if x == y:
                same += 1
                continue
            if loose(q, x) == loose(q, y) or (not ordered and sorted(loose(q, x)) == sorted(loose(q, y))):
                ties += 1
                continue
            diffs += 1
            print("--- seed %d statement %d\n%s;\nsqlite3: %s\nzig-sql: %s" % (seed, i, q, only(x, y), only(y, x)), flush=True)
            if diffs >= a.stop or i >= len(ours): break
        if diffs >= a.stop: break
    print("seeds %d..%d: %d statements the same (%d of them errors in both), %d the same but for which of two equal values is shown, %d different" % (a.seed, seed, same, errors, ties, diffs))
    if a.save and not diffs and not ties:
        with open(a.save, "w", encoding="latin-1") as f:
            for q, ordered, x in saved: f.write("%s %s\n%s\n\n" % ("Q" if ordered else "U", q, "\n".join(x)))
    return 1 if diffs else 0


if __name__ == "__main__": sys.exit(main())
