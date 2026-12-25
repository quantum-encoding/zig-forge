#!/usr/bin/env python3
"""Generate src/unicode_tables.zig and src/unicode.bin from the Unicode Character Database.

    python3 -I tools/gen_unicode.py <dir with the UCD 17.0.0 files> <src dir>

The files come from https://www.unicode.org/Public/17.0.0/ucd/ and are refused unless their
sha256 matches the list below, so the checked-in tables can be reproduced byte for byte.
"""
import hashlib, os, struct, sys

SHA = {
    "CaseFolding.txt": "ff8d8fefbf123574205085d6714c36149eb946d717a0c585c27f0f4ef58c4183",
    "CompositionExclusions.txt": "2f239196ef3b5b61db5cc476e9bd80f534d15aa1b74e1be1dea5d042a344c85f",
    "DerivedBinaryProperties.txt": "13dd09d35a9377e33eb388a01e6581d4bfec6b2685316078c341982fa444071a",
    "DerivedCoreProperties.txt": "24c7fed1195c482faaefd5c1e7eb821c5ee1fb6de07ecdbaa64b56a99da22c08",
    "DerivedNormalizationProps.txt": "71fd6a206a2c0cdd41feb6b7f656aa31091db45e9cedc926985d718397f9e488",
    "emoji-data.txt": "2cb2bb9455cda83e8481541ecf5b6dfda66a3bb89efa3fa7c5297eccf607b72b",
    "PropList.txt": "130dcddcaadaf071008bdfce1e7743e04fdfbc910886f017d9f9ac931d8c64dd",
    "PropertyAliases.txt": "4441f573caf952ffece1d7c892e7715bd7136dfc26f96eb6f268bf1e474715fb",
    "PropertyValueAliases.txt": "64e9a5f76f7a1e8b5a47d6a1f9a26522a251208f5276bdfa1559dac7cf2e827a",
    "ScriptExtensions.txt": "ec2107e58825a1586acee8e0911ce18260394ac8b87e535ca325f1ccbeb06bc6",
    "Scripts.txt": "9f5e50d3abaee7d6ce09480f325c706f485ae3240912527e651954d2d6b035bf",
    "SpecialCasing.txt": "efc25faf19de21b92c1194c111c932e03d2a5eaf18194e33f1156e96de4c9588",
    "UnicodeData.txt": "2e1efc1dcb59c575eedf5ccae60f95229f706ee6d031835247d843c11d96470c",
}
MAX = 0x110000

# ECMA-262 table "Binary Unicode property aliases and their canonical property names".
BINARY = """ASCII ASCII_Hex_Digit Alphabetic Any Assigned Bidi_Control Bidi_Mirrored Case_Ignorable
Cased Changes_When_Casefolded Changes_When_Casemapped Changes_When_Lowercased
Changes_When_NFKC_Casefolded Changes_When_Titlecased Changes_When_Uppercased Dash
Default_Ignorable_Code_Point Deprecated Diacritic Emoji Emoji_Component Emoji_Modifier
Emoji_Modifier_Base Emoji_Presentation Extended_Pictographic Extender Grapheme_Base
Grapheme_Extend Hex_Digit IDS_Binary_Operator IDS_Trinary_Operator ID_Continue ID_Start
Ideographic Join_Control Logical_Order_Exception Lowercase Math Noncharacter_Code_Point
Pattern_Syntax Pattern_White_Space Quotation_Mark Radical Regional_Indicator
Sentence_Terminal Soft_Dotted Terminal_Punctuation Unified_Ideograph Uppercase
Variation_Selector White_Space XID_Continue XID_Start""".split()

src, out = sys.argv[1], sys.argv[2]


def load(name):
    data = open(os.path.join(src, name), "rb").read()
    if hashlib.sha256(data).hexdigest() != SHA[name]:
        sys.exit("sha256 mismatch: " + name)
    return data.decode("utf-8").splitlines()


def rows(name):
    for line in load(name):
        line = line.split("#")[0].strip()
        if line and not line.startswith("@"):
            yield [f.strip() for f in line.split(";")]


def rng(s):
    a, _, b = s.partition("..")
    return int(a, 16), int(b or a, 16)


props = {}
def add(name, lo, hi):
    props.setdefault(name, set()).update(range(lo, hi + 1))


# UnicodeData -----------------------------------------------------------------------------
gc = ["Cn"] * MAX
ccc, upper, lower, decomp = {}, {}, {}, {}
first = None
for f in rows("UnicodeData.txt"):
    cp = int(f[0], 16)
    if f[1].endswith(", First>"):
        first = cp
        continue
    lo = first if f[1].endswith(", Last>") else cp
    first = None
    for c in range(lo, cp + 1):
        gc[c] = f[2]
        if f[9] == "Y":
            add("Bidi_Mirrored", c, c)
    if f[3] != "0":
        ccc[cp] = int(f[3])
    if f[5]:
        parts = f[5].split()
        compat = parts[0].startswith("<")
        decomp[cp] = (compat, [int(x, 16) for x in parts[1 if compat else 0:]])
    if f[12]:
        upper[cp] = int(f[12], 16)
    if f[13]:
        lower[cp] = int(f[13], 16)

for name in ("PropList.txt", "DerivedCoreProperties.txt", "emoji-data.txt", "DerivedNormalizationProps.txt"):
    for f in rows(name):
        if len(f) == 2 and f[1] in BINARY or len(f) == 2 and f[1] == "Full_Composition_Exclusion":
            add(f[1], *rng(f[0]))
add("Any", 0, MAX - 1)
add("ASCII", 0, 0x7F)
props["Assigned"] = {c for c in range(MAX) if gc[c] != "Cn"}

# Aliases ---------------------------------------------------------------------------------
prop_alias = {}
for f in rows("PropertyAliases.txt"):
    for a in f:
        prop_alias[a] = f
gc_alias, sc_alias = [], []
for f in rows("PropertyValueAliases.txt"):
    if f[0] == "gc":
        gc_alias.append(f[1:])
    elif f[0] == "sc":
        sc_alias.append(f[1:])

scripts, short_to_long = {}, {}
for a in sc_alias:
    short_to_long[a[0]] = a[1]
script_of = {}
for f in rows("Scripts.txt"):
    lo, hi = rng(f[0])
    scripts.setdefault(f[1], set()).update(range(lo, hi + 1))
    for c in range(lo, hi + 1):
        script_of[c] = f[1]
scx = {k: set(v) for k, v in scripts.items()}
for f in rows("ScriptExtensions.txt"):
    lo, hi = rng(f[0])
    for c in range(lo, hi + 1):
        if c in script_of:
            scx[script_of[c]].discard(c)
    for s in f[1].split():
        scx.setdefault(short_to_long[s], set()).update(range(lo, hi + 1))

# Blob ------------------------------------------------------------------------------------
blob = bytearray()


def varint(n):
    b = bytearray()
    while n >= 0x80:
        b.append(n & 0x7F | 0x80)
        n >>= 7
    b.append(n)
    return b


def put_set(s):
    """An inversion list: LEB128 deltas between successive in/out boundaries."""
    off, prev, inside, enc = len(blob), 0, False, bytearray()
    bounds = []
    for c in sorted(s):
        if bounds and bounds[-1] == c:
            bounds[-1] = c + 1
        else:
            bounds += [c, c + 1]
    for b in bounds:
        enc += varint(b - prev)
        prev = b
    blob.extend(enc)
    return off, len(enc)


def put_u32(xs):
    while len(blob) % 4:
        blob.append(0)
    off = len(blob)
    for x in xs:
        blob.extend(struct.pack("<I", x))
    return off, len(xs)


z = ["// Generated by tools/gen_unicode.py from the Unicode Character Database 17.0.0.",
     "// Unicode data (c) Unicode, Inc., under the Unicode License v3 (UNICODE-LICENSE.txt).",
     "// Do not edit: rerun the generator.", "",
     "pub const Named = struct { name: []const u8, off: u32, len: u32 };",
     "pub const Section = struct { off: u32, len: u32 };", ""]


def table(name, entries):
    z.append("pub const %s = [_]Named{" % name)
    for n, (o, l) in sorted(entries.items()):
        z.append('    .{ .name = "%s", .off = %d, .len = %d },' % (n, o, l))
    z.append("};\n")


bin_entries = {}
for p in BINARY:
    ref = put_set(props[p])
    for a in ([p] if p in ("Any", "ASCII", "Assigned") else prop_alias[p]):
        bin_entries[a] = ref
table("binary_properties", bin_entries)

gc_entries = {}
for a in gc_alias:
    k = a[0]
    if k == "LC":
        s = {c for c in range(MAX) if gc[c] in ("Lu", "Ll", "Lt")}
    elif len(k) == 1:
        s = {c for c in range(MAX) if gc[c][0] == k}
    else:
        s = {c for c in range(MAX) if gc[c] == k}
    ref = put_set(s)
    for n in a:
        gc_entries[n] = ref
table("general_categories", gc_entries)

sc_entries, scx_entries = {}, {}
for a in sc_alias:
    if a[1] == "Katakana_Or_Hiragana":
        continue
    if a[1] == "Unknown":
        s = set(range(MAX)) - set(script_of)
        x = s
    else:
        s, x = scripts[a[1]], scx[a[1]]
    r1, r2 = put_set(s), put_set(x)
    for n in a:
        sc_entries[n], scx_entries[n] = r1, r2
table("scripts", sc_entries)
table("script_extensions", scx_entries)


def runs(m):
    """Runs of (start, count << 8 | stride, delta mod 2^32) covering a simple case map."""
    res = []
    for c in sorted(m):
        d = m[c] - c
        if res:
            s, n, st, dd = res[-1]
            if dd == d and n < 0xFFFF:
                if n == 1 and c - s in (1, 2):
                    res[-1] = (s, 2, c - s, d)
                    continue
                if n > 1 and c == s + n * st:
                    res[-1] = (s, n + 1, st, d)
                    continue
        res.append((c, 1, 1, d))
    flat = []
    for s, n, st, d in res:
        flat += [s, n << 8 | st, d & 0xFFFFFFFF]
    return flat


sections = {}
sections["upper_runs"] = put_u32(runs(upper))
sections["lower_runs"] = put_u32(runs(lower))
fold = {}
for f in rows("CaseFolding.txt"):
    if f[1] in "CS":
        fold[int(f[0], 16)] = int(f[2], 16)
sections["fold_runs"] = put_u32(runs(fold))

su, sl = [], []
for f in rows("SpecialCasing.txt"):
    if len(f) > 5 or (len(f) == 5 and f[4]):
        continue  # conditional mappings: Final_Sigma is code, the rest are locale-specific
    cp = int(f[0], 16)
    for dst, col in ((su, 3), (sl, 1)):
        seq = [int(x, 16) for x in f[col].split()]
        if len(seq) > 1:
            dst.append([cp] + (seq + [0, 0])[:3])
sections["special_upper"] = put_u32([x for r in sorted(su) for x in r])
sections["special_lower"] = put_u32([x for r in sorted(sl) for x in r])

idx, pool = [], []
for cp in sorted(decomp):
    compat, seq = decomp[cp]
    idx += [cp | (0x80000000 if compat else 0), len(pool) << 8 | len(seq)]
    pool += seq
sections["decomp_index"] = put_u32(idx)
sections["decomp_pool"] = put_u32(pool)

cc = []
for c in sorted(ccc):
    if cc and cc[-1][2] == ccc[c] and cc[-1][0] + cc[-1][1] == c and cc[-1][1] < 0xFFFF:
        cc[-1][1] += 1
    else:
        cc.append([c, 1, ccc[c]])
sections["ccc_runs"] = put_u32([x for s, n, v in cc for x in (s, n << 8 | v)])

excl = props["Full_Composition_Exclusion"]
comp = sorted((s[0], s[1], cp) for cp, (compat, s) in decomp.items()
              if not compat and len(s) == 2 and cp not in excl)
sections["compositions"] = put_u32([x for t in comp for x in t])

for n, (o, l) in sections.items():
    z.append("/// u32 count, not bytes.\npub const %s: Section = .{ .off = %d, .len = %d };" % (n, o, l))
z.append("")
z.append('pub const blob = @embedFile("unicode.bin");')
open(os.path.join(out, "unicode_tables.zig"), "w").write("\n".join(z) + "\n")
open(os.path.join(out, "unicode.bin"), "wb").write(blob)
print("blob", len(blob), "bytes")
