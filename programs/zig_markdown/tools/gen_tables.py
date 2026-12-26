"""Writes src/tables.zig: gen_tables.py DIRECTORY > src/tables.zig

DIRECTORY holds UnicodeData.txt, CaseFolding.txt, EastAsianWidth.txt and DerivedCoreProperties.txt from
https://www.unicode.org/Public/18.0.0/ucd/ and https://html.spec.whatwg.org/entities.json."""
import hashlib, json, sys

SHA = {
    "UnicodeData.txt": "0736451de439ae7baf1425136617da495e09ee5afbe6e394374db7009ea08950",
    "CaseFolding.txt": "a004797658a457bec4dc11683e39f69249ea3b595b752dbea6721c4c9f587b0d",
    "EastAsianWidth.txt": "a0cf29eacd00cfcaec4381c6b7c281685f18dbb4e7ff82b4076ccb342ca839aa",
    "DerivedCoreProperties.txt": "09c928886a178fcafd93c29e4bd59073a058e5a100b716d425cb563ab50f68c9",
    "entities.json": "d741d877ac77c4194c4ad526b5b4a19aef8dfe411ab840a466891cdbb9f362e6",
}

def read(name):
    b = open(f"{sys.argv[1]}/{name}", "rb").read()
    assert hashlib.sha256(b).hexdigest() == SHA[name], name
    return b.decode()

def ranges(cps):
    out = []
    for c in sorted(cps):
        if out and out[-1][1] == c - 1: out[-1][1] = c
        else: out.append([c, c])
    return out

def show(rows, per):
    for i in range(0, len(rows), per): print("    " + " ".join(rows[i:i + per]))

def table(doc, name, cps):
    print(f"\n/// {doc}\npub const {name} = [_][2]u21{{")
    show([f".{{ {a:#x}, {b:#x} }}," for a, b in ranges(cps)], 6)
    print("};")

cat = {}
first = None
for l in read("UnicodeData.txt").splitlines():
    f = l.split(";")
    c = int(f[0], 16)
    if f[1].endswith(", First>"): first = c
    elif f[1].endswith(", Last>"):
        for x in range(first, c + 1): cat[x] = f[2]
    else: cat[c] = f[2]

wide = set()
for l in read("EastAsianWidth.txt").splitlines():
    l = l.split("#")[0].strip()
    if not l: continue
    r, w = (x.strip() for x in l.split(";"))
    if w in "WF":
        a, _, b = r.partition("..")
        wide |= set(range(int(a, 16), int(b or a, 16) + 1))

ignorable = set()
for l in read("DerivedCoreProperties.txt").splitlines():
    r, _, w = l.split("#")[0].partition(";")
    if w.strip() == "Default_Ignorable_Code_Point":
        a, _, b = r.strip().partition("..")
        ignorable |= set(range(int(a, 16), int(b or a, 16) + 1))
# These change how their neighbors look: soft hyphen, ZWNJ and ZWJ, and the variation selectors of
# Mongolian and of symbols. Those of single ideographs, U+E0100 and on, no terminal shows.
seen = {0xad, 0x200c, 0x200d, 0x180b, 0x180c, 0x180d, 0x180f} | set(range(0xfe00, 0xfe10))

print("""//! Written by tools/gen_tables.py from Unicode 18.0.0 and the entity list of the HTML
//! standard. Ranges are inclusive and sorted.

// zig fmt: off""")
table("Categories P and S, without ASCII.", "punctuation", [c for c, g in cat.items() if g[0] in "PS" and c > 127])
zero = {c for c, g in cat.items() if g in ("Mn", "Me", "Cf", "Zl", "Zp") and c != 0xad} | set(range(0x1160, 0x1200))
table("Characters that take no column: marks, format characters, and vowels and finals of Hangul.", "zero_width", zero)
table("Characters that take two columns.", "wide", wide - zero)
table("Format characters, the line and paragraph separators, and what Unicode says to ignore if it is\n/// not supported; without the soft hyphen, ZWNJ, ZWJ and the variation selectors 1 to 16 and of Mongolian.", "hidden",
      ({c for c, g in cat.items() if g in ("Cf", "Zl", "Zp")} | ignorable) - seen)

one, many = {}, {}
for l in read("CaseFolding.txt").splitlines():
    l = l.split("#")[0].strip()
    if not l: continue
    c, status, to = [x.strip() for x in l.split(";")][:3]
    to = [int(x, 16) for x in to.split()]
    if status == "C": one[int(c, 16)] = to[0]
    if status == "F": many[int(c, 16)] = to
rows = []
for c in sorted(one):
    d = one[c] - c
    if c < 128: continue
    if rows:
        lo, hi, step, rd = rows[-1]
        if rd == d and (c - hi == step or (lo == hi and c - hi in (1, 2))):
            rows[-1] = [lo, c, c - hi, rd]
            continue
    rows.append([c, c, 1, d])
print("\n/// Case folding to one character: from, to, step, what to add.")
print("pub const fold = [_]struct { u21, u21, u2, i32 }{")
show([f".{{ {a:#x}, {b:#x}, {s}, {d} }}," for a, b, s, d in rows], 5)
print("};\n\n/// Case folding to two or three characters; 0 for none.")
print("pub const fold_many = [_][4]u21{")
show([".{ " + ", ".join(f"{x:#x}" for x in ([c] + t + [0])[:4]) + " }," for c, t in sorted(many.items())], 5)
print("};")

ents = {k[1:-1]: v["codepoints"] for k, v in json.loads(read("entities.json")).items() if k.endswith(";")}
names = sorted(ents)
second = sorted({v[1] for v in ents.values() if len(v) > 1})
print("\n/// Names of character references without & and ;, sorted, one after the other.")
print("pub const entity_names =")
s = "".join(names)
for i in range(0, len(s), 100): print(f"    \"{s[i:i + 100]}\"" + (" ++" if i + 100 < len(s) else ";"))
print("\n/// Where each name begins, and the end.\npub const entity_starts = [_]u16{")
at, starts = 0, []
for n in names: starts.append(at); at += len(n)
show([f"{x}," for x in starts + [at]], 18)
print("};\n\n/// The character, and above bit 24 which of `entity_second` follows it, from 1.")
print("pub const entity_values = [_]u32{")
show([f"{ents[n][0] | ((second.index(ents[n][1]) + 1) << 24 if len(ents[n]) > 1 else 0):#x}," for n in names], 12)
print("};\n\npub const entity_second = [_]u21{")
show([f"{x:#x}," for x in second], 12)
print("};")
print(f"\npub const entity_longest = {max(map(len, names))};")
