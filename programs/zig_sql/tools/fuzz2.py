#!/usr/bin/env python3
"""A second differential test, for what tools/diff.py leaves out: foreign keys, savepoints,
upserts, views, WITH, USING and NATURAL, scalar functions over odd text, how numbers are read
and printed, conflict clauses, CREATE TABLE AS, and multi-row effects seen by changes().

    python3 -I tools/fuzz2.py --zig zig-out/bin/zig-sql --sqlite sqlite3 --seed 1 --scripts 100

Statements come from small templates around a fixed schema, so that most of them succeed and
later ones depend on earlier ones; at the end every table is compared whole.
"""
import argparse, importlib.util, os, random, re, sys

here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("diff", os.path.join(here, "diff.py"))
diff = importlib.util.module_from_spec(spec)
spec.loader.exec_module(diff)

ACTIONS = ["CASCADE", "SET NULL", "SET DEFAULT", "RESTRICT", "NO ACTION"]
TEXTS = ["''", "'a'", "'A'", "'b '", "'ab%_c'", "'é'", "'ÉÀ'", "'日本語'", "'\U0001f600x'", "'  12abc'", "'0x10'", "'1e5'", "'-0'", "'.5'", "'5.'", "'+7'", "'1e'", "'9223372036854775808'",
         "'inf'", "'nan'", "'it''s'", "char(0,65)", "char(1114111)", "CAST(x'ff41' AS TEXT)", "CAST(x'e282' AS TEXT)", "x'ff00'", "x''", "'a\tb'", "'1_000'", "' 7 '"]
NUMS = ["0", "1", "-1", "2", "3", "7", "10", "-0.0", "0.1", "1.5", "2.5", "-2.5", "1e15", "1e16", "123456789012345678", "9223372036854775807", "-9223372036854775808", "9223372036854775808",
        "1e308", "1e-308", "5e-324", "0.1+0.2", "1/3.0", "2/3.0*1e10", "100000000000000000000.0", "1e22", "1e23", "4503599627370497.5", "0x7fffffffffffffff", "0xffffffffffffffff", "1e400", "-1e400", "1.0e2", "3.14159265358979", "123456.789e-3", "9007199254740993", "0.000001", "0.00001234"]


class Gen:
    def __init__(self, seed):
        self.r = random.Random(seed)
        self.n = 0

    def p(self, *xs): return self.r.choice(xs)
    def c(self, x): return self.r.random() < x
    def small(self): return str(self.r.randint(0, 9))

    def value(self):
        k = self.r.random()
        if k < .4: return self.small()
        if k < .5: return "NULL"
        if k < .75: return self.p(*NUMS)
        return self.p(*TEXTS)

    def any(self, cols, d=0):
        if d > 2 or self.c(.35): return self.p(*cols) if cols and self.c(.6) else self.value()
        a = lambda: self.any(cols, d + 1)
        f = self.p(
            "length(%s)", "octet_length(%s)", "upper(%s)", "lower(%s)", "hex(%s)", "quote(%s)", "typeof(%s)", "unicode(%s)", "abs(%s)", "sign(%s)", "round(%s)", "round(%s,%s)", "substr(%s,%s)",
            "substr(%s,%s,%s)", "instr(%s,%s)", "replace(%s,%s,%s)", "trim(%s)", "trim(%s,%s)", "ltrim(%s,%s)", "rtrim(%s,%s)", "char(%s)", "char(%s,%s)", "concat(%s,%s,%s)", "concat_ws(%s,%s,%s)",
            "unhex(%s)", "unhex(%s,%s)", "nullif(%s,%s)", "coalesce(%s,%s,%s)", "iif(%s,%s,%s)", "min(%s,%s,%s)", "max(%s,%s,%s)", "like(%s,%s)", "glob(%s,%s)", "likely(%s)",
            "CAST(%s AS INTEGER)", "CAST(%s AS REAL)", "CAST(%s AS TEXT)", "CAST(%s AS NUMERIC)", "CAST(%s AS BLOB)", "(%s || %s)", "(%s + %s)", "(%s - %s)", "(%s * %s)", "(%s / %s)", "(%s %% %s)",
            "(%s << %s)", "(%s >> %s)", "(%s & %s)", "(%s | %s)", "(- %s)", "(~%s)", "(NOT %s)", "(+%s)", "(%s = %s)", "(%s < %s)", "(%s >= %s)", "(%s IS %s)", "(%s IS NOT DISTINCT FROM %s)", "(%s LIKE %s)",
            "(%s LIKE %s ESCAPE '%%')", "(%s GLOB %s)", "(%s BETWEEN %s AND %s)", "(%s IN (%s,%s))", "(%s NOT IN (%s,NULL,%s))", "(%s IN ())", "(%s AND %s)", "(%s OR %s)", "(%s COLLATE NOCASE = %s)",
            "(%s COLLATE RTRIM < %s)", "CASE %s WHEN %s THEN %s ELSE %s END", "CASE WHEN %s THEN %s END", "(%s IS TRUE)", "(%s IS NOT FALSE)", "(%s ISNULL)", "(%s <> %s)")
        return f % tuple(a() for _ in range(f.replace("%%", "").count("%s")))

    def schema(self):
        act = lambda: "".join(" ON %s %s" % (w, self.p(*ACTIONS)) for w in ("DELETE", "UPDATE") if self.c(.7)) + self.p("", "", " DEFERRABLE INITIALLY DEFERRED")
        auto = self.p("", " AUTOINCREMENT")
        out = ["CREATE TABLE p(id INTEGER PRIMARY KEY%s, k %s UNIQUE%s, v)" % (auto, self.p("TEXT", "INT", "", "REAL"), self.p("", " COLLATE NOCASE")),
               # Not WITHOUT ROWID with REPLACE: see "changes()" in DECISIONS.md.
               "CREATE TABLE q(a INT, b TEXT, v DEFAULT 'dv', PRIMARY KEY(a, b)%s" % self.p(") WITHOUT ROWID", " ON CONFLICT IGNORE) WITHOUT ROWID", ")", " ON CONFLICT REPLACE)", " ON CONFLICT IGNORE)"),
               "CREATE TABLE c(id INTEGER PRIMARY KEY, p INT DEFAULT 1 REFERENCES p%s, k DEFAULT 'x' REFERENCES p(k)%s, v, CHECK (v IS NOT 3))" % (act(), act()),
               "CREATE TABLE d(a INT, b TEXT, up INT REFERENCES d(n)%s, n INT UNIQUE, FOREIGN KEY(a, b) REFERENCES q%s)" % (act(), act()),
               "CREATE VIEW w AS SELECT p.id, p.k, max(c.v) AS cv, count(*) AS n FROM p LEFT JOIN c ON c.p = p.id GROUP BY p.id",
               "CREATE VIEW u(x, y) AS SELECT id, k FROM p UNION ALL SELECT a, b FROM q"]
        if self.c(.5): out.append("CREATE INDEX cp ON c(p)")
        if self.c(.5): out.append("CREATE INDEX ck ON c(k, v)")
        if self.c(.5): out.append("CREATE INDEX da ON d(a, b)")
        for i in range(4): out.append("INSERT INTO p(id, k, v) VALUES(%d, %s, %s)" % (i, self.p("'k%d'" % i, str(i)), self.value()))
        for i in range(4): out.append("INSERT INTO q VALUES(%d, 'b%d', %s)" % (i % 3, i, self.value()))
        return out

    COLS = {"p": ["id", "k", "v"], "q": ["a", "b", "v"], "c": ["id", "p", "k", "v"], "d": ["a", "b", "up", "n"]}

    def key(self, col):
        if col == "k": return self.p("'k%s'" % self.small(), "'K%s'" % self.small(), self.small(), "NULL")
        if col == "b": return self.p("'b%s'" % self.small(), "NULL", "'b1'")
        if col == "v": return self.value()
        return self.p(self.small(), self.small(), self.small(), "NULL", "'%s'" % self.small(), self.small() + ".0")

    def where(self, t):
        cs = self.COLS[t]
        col = self.p(*cs)
        return self.p("%s = %s" % (col, self.key(col)), "%s > %s" % (col, self.key(col)), "%s IN (%s, %s)" % (col, self.key(col), self.key(col)), self.any(cs, 1))

    def change(self):
        t = self.p("p", "p", "q", "c", "c", "d", "d")
        cs = self.COLS[t]
        orr = self.p("", "", "", " OR IGNORE", " OR REPLACE", " OR FAIL", " OR ABORT", " OR ROLLBACK" if self.c(.3) else "")
        k = self.r.random()
        if k < .5:
            use = cs if self.c(.6) else self.r.sample(cs, self.r.randint(1, len(cs)))
            s = "INSERT%s INTO %s(%s) VALUES %s" % (orr, t, ", ".join(use), ", ".join("(%s)" % ", ".join(self.key(c) for c in use) for _ in range(self.r.randint(1, 4))))
            if not orr and self.c(.35):
                target = {"p": self.p("(id)", "(k)"), "q": "(a, b)", "c": "(id)", "d": "(n)"}[t]
                s += " ON CONFLICT%s DO %s" % (target, self.p("NOTHING", "UPDATE SET %s = excluded.%s" % (cs[-1], cs[-1]), "UPDATE SET v = coalesce(v, '') || excluded.v WHERE excluded.v > 1" if t != "d" else "UPDATE SET up = NULL"))
            return s
        if k < .8:
            sets = self.r.sample(cs, self.r.randint(1, 2))
            # With a conflict clause the order in which rows are visited decides: change one row.
            one = {"p": "id = %s", "q": "a = %s AND b = 'b%s'", "c": "id = %s", "d": "n = %s"}[t]
            one = one % tuple(self.small() for _ in range(one.count("%s")))
            return "UPDATE%s %s SET %s WHERE %s" % (orr, t, ", ".join("%s = %s" % (c, self.p(self.key(c), self.key(c), "%s + 1" % c, self.any(cs, 2))) for c in sets), one if orr or t == "q" else self.where(t))
        return "DELETE FROM %s WHERE %s" % (t, self.where(t))

    def query(self):
        """Every column is a sort key: the order is fixed but for equal rows."""
        t = self.p("p", "q", "c", "d")
        cs = self.COLS[t]
        k = self.r.randint(0, 13)
        e = lambda d=0: self.any(cs, d)
        if k <= 4:
            n = self.r.randint(1, 3)
            return "SELECT %s FROM %s WHERE %s ORDER BY %s" % (", ".join(e() for _ in range(n)), t, self.where(t), ", ".join("%d%s" % (i + 1, self.p("", " DESC", " COLLATE BINARY")) for i in range(n)))
        if k == 5: return "SELECT * FROM p NATURAL JOIN c ORDER BY 1,2,3,4"
        if k == 6: return "SELECT * FROM c %s JOIN p USING (%s) ORDER BY 1,2,3,4,5,6" % (self.p("", "LEFT"), self.p("k", "id", "k, v", "v"))
        if k == 7: return "SELECT * FROM %s WHERE %s ORDER BY 1,2" % self.p(("w", "n > %s" % self.small()), ("u", "x = %s" % self.key("a")), ("u", "y LIKE 'b%'"), ("w", "cv IS NULL"))
        if k == 8: return "WITH m(x, y) AS (SELECT %s, %s FROM %s), z AS (SELECT x, count(y) AS n FROM m GROUP BY x) SELECT m.x, n, y FROM m JOIN z ON m.x IS z.x ORDER BY 1,2,3" % (self.p(*cs), e(1), t)
        if k == 9: return "SELECT %s, group_concat(%s, %s) FROM (SELECT * FROM %s ORDER BY %s) GROUP BY 1 ORDER BY 1" % (self.p(*cs), self.p(*cs), self.p("','", "''", "NULL", "'--'"), t, ",".join(cs))
        if k == 10: return "SELECT count(*), count(%s), sum(%s), avg(%s), total(%s), min(%s), max(%s) FROM %s WHERE %s" % (*(self.p(*cs) for _ in range(6)), t, self.where(t))
        if k == 11: return "SELECT x.id, (SELECT count(*) FROM c y WHERE y.p = x.id AND y.v %s x.v), EXISTS (SELECT 1 FROM d WHERE d.a = x.id AND EXISTS (SELECT 1 FROM q WHERE q.a = d.a AND q.b = x.k)) FROM p x ORDER BY 1" % self.p("=", "<", "IS NOT")
        if k == 12: return "SELECT %s FROM %s %s SELECT %s FROM q %s SELECT %s FROM p ORDER BY 1%s" % (e(1), t, self.p("UNION", "UNION ALL", "EXCEPT", "INTERSECT"), self.any(self.COLS["q"], 1), self.p("UNION", "UNION ALL", "EXCEPT"), self.any(self.COLS["p"], 1), self.p("", " LIMIT 3", " DESC LIMIT 2 OFFSET 1", " LIMIT -1 OFFSET 2"))
        return "SELECT %s" % ", ".join(self.any([]) for _ in range(4))

    def whole(self):
        return [("SELECT * FROM %s ORDER BY %s" % (t, ",".join(self.COLS[t])), True) for t in "pqcd"]

    def script(self, steps):
        out = [("PRAGMA foreign_keys=ON", False)] + [(s, False) for s in self.schema()]
        names = ["s1", "s2", "S1"]
        for _ in range(steps):
            k = self.r.random()
            if k < .45: out += [(self.change(), False), ("SELECT changes()", True)] + self.whole()
            elif k < .85: out.append((self.query(), True))
            elif k < .97: out.append((self.p("BEGIN", "BEGIN IMMEDIATE", "COMMIT", "COMMIT", "END", "ROLLBACK", "SAVEPOINT " + self.p(*names), "SAVEPOINT " + self.p(*names), "RELEASE " + self.p(*names), "ROLLBACK TO " + self.p(*names)), False))
            elif k < .985:
                self.n += 1
                out += [("CREATE TABLE n%d AS %s" % (self.n, self.query()), False), ("SELECT * FROM n%d ORDER BY rowid" % self.n, True), ("DROP TABLE n%d" % self.n, False)]
            else:
                out.append((self.p("DROP INDEX IF EXISTS cp", "CREATE INDEX IF NOT EXISTS cp ON c(p)", "CREATE INDEX IF NOT EXISTS dn ON d(up)", "REINDEX", "DROP TABLE d", "DELETE FROM p"), False))
                # In SQLite DROP TABLE sets changes().
                out.append(("DELETE FROM p WHERE 0", False))
        out.append(("COMMIT", False))
        out += self.whole()
        out.append(("PRAGMA integrity_check", True))
        return out


def plain(rows):
    """The sqlite3 shell writes control characters as unistr('\\u0009')."""
    def back(m): return "'" + re.sub(r"\\u([0-9a-f]{4})", lambda x: chr(int(x[1], 16)), m[1]).replace("\\\\", "\\") + "'"
    return [re.sub(r"unistr\('((?:[^']|'')*)'\)", back, l) for l in rows]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--zig", required=True)
    ap.add_argument("--sqlite", default="sqlite3")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--scripts", type=int, default=100)
    ap.add_argument("--steps", type=int, default=80)
    ap.add_argument("--stop", type=int, default=5)
    a = ap.parse_args()
    same = ties = diffs = errors = 0
    for seed in range(a.seed, a.seed + a.scripts):
        script = Gen(seed).script(a.steps)
        theirs, _ = diff.run([a.sqlite, "-batch", "-init", "/dev/null", "-quote", ":memory:"], script, diff.SQLITE_PROLOGUE)
        ours, code = diff.run([a.zig, "-mode", "quote"], script)
        theirs = [plain(x) for x in theirs]
        if len(theirs) != len(script): sys.exit("seed %d: sqlite3 answered %d of %d" % (seed, len(theirs), len(script)))
        for i, (q, ordered) in enumerate(script):
            x, y = diff.canon(theirs[i], ordered), diff.canon(ours[i], ordered) if i < len(ours) else ["NO ANSWER (exit %d)" % code]
            errors += x == ["ERROR"]
            # A newline inside a value is one line there and two here.
            if x == y or "\n".join(x) == "\n".join(y): same += 1
            elif sorted(diff.loose(q, x)) == sorted(diff.loose(q, y)): ties += 1
            else:
                diffs += 1
                print("--- seed %d statement %d\n%s%s;\nsqlite3: %s\nzig-sql: %s" % (seed, i, "".join("-- after: %s\n" % b for b, _ in script[max(0, i - 1):i]), q, diff.only(theirs[i], ours[i] if i < len(ours) else y), diff.only(ours[i] if i < len(ours) else y, theirs[i])), flush=True)
                break  # what follows depends on it
        if diffs >= a.stop: break
    print("seeds %d..%d: %d statements the same (%d of them errors in both), %d the same but for order or which of two equal values is shown, %d different" % (a.seed, seed, same, errors, ties, diffs))
    return 1 if diffs else 0


if __name__ == "__main__": sys.exit(main())
