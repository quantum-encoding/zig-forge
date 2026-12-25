#!/usr/bin/env python3
"""Generate the script shapers' tables: src/ucd/syllables.zig, arabic_forms.zig, languages.zig.

    python3 -I tools/gen_shapers.py <ucd-dir> <harfbuzz-src-dir> <out-dir>

<harfbuzz-src-dir> is src/ of HarfBuzz 15.2.0 (commit ed51d202cfd0c29372d3ee056eb0dc715688a410),
which is built on the same Unicode version as gen_ucd.py. What comes from it, each file pinned by
SHA-256:

  * the syllable grammars of the Indic, Khmer, Myanmar and Universal shapers (*.rl), compiled
    here to minimal automata;
  * the rules that turn Unicode's Indic properties into the grammars' categories, by running the
    rule sections of its own table generators;
  * Microsoft's additions to those properties and its list of invalid vowel sequences (ms-use/);
  * the BCP 47 to OpenType language system table.

The Arabic presentation forms come from UnicodeData.txt.
"""
import hashlib
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gen_ucd  # noqa: E402

PINS = {
    "hb-ot-shaper-indic-machine.rl": "85330b07abacb3aee2243f5c1ace4bf4a257c2d32dd5863949e2f4869371e988",
    "hb-ot-shaper-khmer-machine.rl": "9f0b6b351e483f9bbd2fd522800d0090635b3a020e5635fb1818cdc83649b130",
    "hb-ot-shaper-myanmar-machine.rl": "d031157888505132ede7af3c770ab4331c76713ceed1b8af6decd5b106b60de1",
    "hb-ot-shaper-use-machine.rl": "1c25da7a2dbbe632364afabca6d2856e4efc597442e50419755f23ef1067485b",
    "ms-use/IndicPositionalCategory-Additional.txt": "2baa1c1efe5a5f108c304b1e27d0d97864c806764eb2b0a1bd91db80ae26b5b8",
    "ms-use/IndicShapingInvalidCluster.txt": "02024d4289864665721e14ec99eb320ce187f289514b793449b4f6a8ddaf5944",
    "ms-use/IndicSyllabicCategory-Additional.txt": "b9472e3e72d5fba8cb3f2e0578e73012aaae786db25779de0f1a5a5ab69b84a6",
    "hb-ot-tag-table.hh": "19dd8ad0e75c6d0eaef0c9ccd0ba23d213ac4592ea702322f3afcff1e010e9b1",
    "gen-indic-table.py": "5cc4264215cf05a197ce03ffdd0f756c60283a10f085669fb786d48bdcd87b4b",
    "gen-use-table.py": "a792607b755e80cc4cf4d6f4f604e14d84033189c0553dc2d41ec6248aaa25cd",
    "gen-arabic-table.py": "63a028503ebd3a11895b227dec92f505cad0f79afd659fb4fc961195e2681547",
}
N = 0x110000
UNLISTED = 63


def between(text, start, end):
    i = text.index(start)
    return text[i:text.index(end, i)]


# ---- regular grammars to automata ----

class Grammar:
    """The subset of Ragel these files use: names, `|`, concatenation, `* + ?`, and a scanner."""

    def __init__(self, text):
        text = re.sub(r"#.*", "", text)
        self.symbols = {m[1]: int(m[2]) for m in re.finditer(r"export\s+(\w+)\s*=\s*(\d+)\s*;", text)}
        body = re.sub(r"export\s+\w+\s*=\s*\d+\s*;", "", text)
        # UNLISTED stands for every category the grammar has no name for: `any` takes those too.
        self.alphabet = sorted(set(self.symbols.values()) | {UNLISTED})
        scanner = between(body, "|*", "*|")[2:]
        self.defs = {m[1]: m[2] for m in re.finditer(r"(\w+)\s*=\s*([^;=]+);", body[:body.index("main :=")])}
        self.rules = []
        for m in re.finditer(r"([^;{}]+?)=>\s*\{([^}]*)\}\s*;", scanner):
            self.rules.append((m[1].strip(), re.search(r"found_syllable \((\w+)\)", m[2])[1]))
        self.nfa = []  # state -> list of (symbol or None, target)

    def state(self):
        self.nfa.append([])
        return len(self.nfa) - 1

    def parse(self, src):
        toks = re.findall(r"\w+|[|()*+?.]", src)
        pos = 0

        def alt():
            nonlocal pos
            parts = [seq()]
            while pos < len(toks) and toks[pos] == "|":
                pos += 1
                parts.append(seq())
            if len(parts) == 1:
                return parts[0]
            a, b = self.state(), self.state()
            for x, y in parts:
                self.nfa[a].append((None, x))
                self.nfa[y].append((None, b))
            return a, b

        def seq():
            nonlocal pos
            a = b = self.state()
            while pos < len(toks) and toks[pos] not in "|)":
                if toks[pos] == ".":
                    pos += 1
                    continue
                x, y = postfix()
                self.nfa[b].append((None, x))
                b = y
            return a, b

        def postfix():
            nonlocal pos
            if toks[pos] == "(":
                pos += 1
                x, y = alt()
                assert toks[pos] == ")"
                pos += 1
            else:
                name = toks[pos]
                pos += 1
                if name in self.defs:
                    x, y = self.parse(self.defs[name])
                else:
                    x, y = self.state(), self.state()
                    for s in self.alphabet if name == "any" else [self.symbols[name]]:
                        self.nfa[x].append((s, y))
            while pos < len(toks) and toks[pos] in "*+?":
                a, b = self.state(), self.state()
                self.nfa[a].append((None, x))
                self.nfa[y].append((None, b))
                if toks[pos] in "*?":
                    self.nfa[a].append((None, b))
                if toks[pos] in "*+":
                    self.nfa[y].append((None, x))
                x, y = a, b
                pos += 1
            return x, y

        r = alt()
        assert pos == len(toks), (src, toks[pos:])
        return r

    def dfa(self):
        start, ends = self.state(), {}
        for i, (src, _) in enumerate(self.rules):
            # An alternation of names at top level needs no parentheses here: `alt` is the root.
            a, b = self.parse(src)
            self.nfa[start].append((None, a))
            ends[b] = i

        def closure(states):
            todo, seen = list(states), set(states)
            while todo:
                for s, t in self.nfa[todo.pop()]:
                    if s is None and t not in seen:
                        seen.add(t)
                        todo.append(t)
            return frozenset(seen)

        first = closure([start])
        index, trans, accept, todo = {first: 0}, [], [], [first]
        for cur in todo:
            accept.append(min((ends[s] for s in cur if s in ends), default=255))
            row = {}
            for sym in self.alphabet:
                nxt = {t for s in cur for x, t in self.nfa[s] if x == sym}
                if nxt:
                    c = closure(nxt)
                    if c not in index:
                        index[c] = len(index)
                        todo.append(c)
                    row[sym] = index[c]
            trans.append(row)
        # The start state must not accept: an empty syllable would never move on.
        accept[0] = 255
        # Moore's minimisation; the start state is kept apart by its accept value of 254.
        part = [a if i else 254 for i, a in enumerate(accept)]
        while True:
            sig = [(part[i], tuple(part[t[s]] if s in t else -1 for s in self.alphabet)) for i, t in enumerate(trans)]
            names = {}
            for s in sig:
                names.setdefault(s, len(names))
            new = [names[s] for s in sig]
            if len(names) == len(set(part)):
                break
            part = new
        rep = {}
        for i, p in enumerate(new):
            rep.setdefault(p, i)
        return [(accept[rep[p]], {s: new[t] for s, t in trans[rep[p]].items()}) for p in sorted(rep)]


def emit_machine(o, name, g, doc):
    states = g.dfa()
    # Symbols that behave the same everywhere share a column.
    cols, col_of = {}, {}
    for s in g.alphabet:
        key = tuple(t.get(s, -1) for _, t in states)
        col_of[s] = cols.setdefault(key, len(cols))
    kinds = []
    for _, k in g.rules:
        if k not in kinds:
            kinds.append(k)
    width = len(cols)
    # State 0 is dead; the automaton's state i is i + 1.
    table = [0] * width
    for _, t in states:
        row = [0] * width
        for s, c in col_of.items():
            row[c] = t[s] + 1 if s in t else 0
        table += row
    assert len(states) < 255
    ids = {k: i for i, k in enumerate(ENUM_ORDER[name])}
    assert set(kinds) == set(ids), (kinds, ids)
    o.s.append(f"/// {doc}: {len(states)} states over {width} classes.\npub const {name} = struct {{")
    o.s.append("    pub const Kind = enum(u4) { " + ", ".join(k.split("_", 1)[1] for k in ENUM_ORDER[name]) + " };")
    o.s.append(f"    /// The kind of a character that fits no other rule.\n    pub const other: Kind = .{g.rules[-1][1].split('_', 1)[1]};")
    o.s.append(f"    pub const machine: Machine = .{{ .width = {width}, .class = &class, .next = &next, .accept = &accept }};")
    o.array("class", "u8", [col_of.get(i, col_of[UNLISTED]) for i in range(64)])
    o.array("next", "u8", table)
    o.array("accept", "u8", [255] + [255 if a == 255 else ids[g.rules[a][1]] for a, _ in states])
    o.s.append("};\n")


# The numbering of syllable kinds in HarfBuzz's enums.
ENUM_ORDER = {
    "indic": ["indic_consonant_syllable", "indic_vowel_syllable", "indic_standalone_cluster", "indic_symbol_cluster",
              "indic_broken_cluster", "indic_non_indic_cluster"],
    "khmer": ["khmer_consonant_syllable", "khmer_broken_cluster", "khmer_non_khmer_cluster"],
    "myanmar": ["myanmar_consonant_syllable", "myanmar_broken_cluster", "myanmar_non_myanmar_cluster"],
    "use": ["use_virama_terminated_cluster", "use_sakot_terminated_cluster", "use_standard_cluster",
            "use_number_joiner_terminated_cluster", "use_numeral_cluster", "use_symbol_cluster",
            "use_hieroglyph_cluster", "use_broken_cluster", "use_non_cluster"],
}
POSITIONS = ["START", "RA_TO_BECOME_REPH", "PRE_M", "PRE_C", "BASE_C", "AFTER_MAIN", "ABOVE_C", "BEFORE_SUB",
             "BELOW_C", "AFTER_SUB", "BEFORE_POST", "POST_C", "AFTER_POST", "SMVD", "END"]


# ---- categories ----

def ranges(lines, field=1, only=None):
    out = {}
    for lo, hi, f in gen_ucd.rows(lines):
        if only and f[0] != only:
            continue
        for c in range(lo, hi + 1):
            out[c] = f[field - 1]
    return out


def indic_categories(src, ucd):
    """Run gen-indic-table.py from its category maps to its last override."""
    syllabic = ranges(ucd["IndicSyllabicCategory.txt"])
    positional = ranges(ucd["IndicPositionalCategory.txt"])
    blocks = ranges(ucd["Blocks.txt"])
    env = {}
    exec(between(src, "ALLOWED_SINGLES", "files = ["), env)
    combined = {}
    for u in set(syllabic) | set(positional):
        combined[u] = [syllabic.get(u, "Other"), positional.get(u, "Not_Applicable"), blocks.get(u, "No_Block")]
    combined = {k: v for k, v in combined.items() if k in env["ALLOWED_SINGLES"] or v[2] in env["ALLOWED_BLOCKS"]}
    env.update(combined=combined, defaults=("Other", "Not_Applicable", "No_Block"), unicode_data=[syllabic, positional, blocks])
    exec(between(src, "categories = {", "values = [{_: 1}"), env)
    return {k: v[:2] for k, v in env["indic_data"].items()}


def use_categories(src, ucd, extra):
    """Run gen-use-table.py from its property names to its mapping function."""
    syllabic = ranges(ucd["IndicSyllabicCategory.txt"])
    for u, v in ranges(extra["syllabic"]).items():
        syllabic[u] = "Syllable_Modifier" if v == "Consonant_Final_Modifier" else v
    positional = ranges(ucd["IndicPositionalCategory.txt"])
    for u, v in ranges(extra["positional"]).items():
        positional[u] = "Not_Applicable" if v == "NA" else v
    joining = {u: "jt_" + v for u, v in ranges(ucd["ArabicShaping.txt"], 2).items()}
    ignorable = ranges(ucd["DerivedCoreProperties.txt"], only="Default_Ignorable_Code_Point")
    blocks, scripts = ranges(ucd["Blocks.txt"]), ranges(ucd["Scripts.txt"])
    category = {}
    for ln in ucd["UnicodeData.txt"]:
        p = ln.split(";")
        category[int(p[0], 16)] = p[2]
    env = {"logging": None}
    exec(between(src, "DISABLED_SCRIPTS = {", "files = ["), env)
    combined = {}
    for u in set(syllabic) | set(positional) | set(joining) | set(ignorable) | {u for u, c in category.items() if c == "Zs"}:
        combined[u] = [syllabic.get(u, "Other"), positional.get(u, "Not_Applicable"), joining.get(u, "jt_X"),
                       ignorable.get(u, ""), category.get(u, "Cn"), blocks.get(u, "No_Block"), scripts.get(u, "Unknown")]
    combined = {k: v for k, v in combined.items() if v[6] not in env["DISABLED_SCRIPTS"]}
    code = between(src, "property_names = [", "use_data = map_to_use(combined)").replace("globals()", "_G")
    env["_G"] = env
    exec(code, env)
    return {u: v[0] for u, v in env["map_to_use"](combined).items()}


# ---- Arabic presentation forms ----

def arabic(o, ucd, src):
    env = {}
    exec(between(src, "LIGATURES = (", "def read_shaping_table"), env)
    code = between(src, "def read_shaping_table", "def print_shaping_table(")
    import io
    env["os"] = os
    exec(code, env)
    shapes, _, two, marks, three = env["read_shaping_table"](io.StringIO("\n".join(ucd["UnicodeData.txt"]) + "\n"))
    o.s.append("/// A letter and its initial, medial, final and isolated forms (0 where Unicode has none).\n"
               "pub const forms = [_][5]u16{")
    for u in range(min(shapes), max(shapes) + 1):
        s = [shapes.get(u, {}).get(k, 0) for k in ("initial", "medial", "final", "isolated")]
        if any(s):
            o.s.append("    .{ " + ", ".join(f"0x{c:04X}" for c in [u] + s) + " },")
    o.s.append("};\n")
    for name, table, doc in (("ligatures3", three, "Three presentation forms and their ligature"),
                             ("ligatures2", two, "Two presentation forms and their ligature"),
                             ("mark_ligatures", marks, "Two marks and their ligature")):
        n = 3 if name == "ligatures3" else 2
        o.s.append(f"/// {doc}, in matching order.\npub const {name} = [_][{n + 1}]u16{{")
        for first in sorted(table):
            for liga in table[first]:
                o.s.append("    .{ " + ", ".join(f"0x{c:04X}" for c in (first,) + tuple(liga)) + " },")
        o.s.append("};\n")


# ---- languages ----

TAG = r"HB_TAG\('(.)','(.)','(.)','(.)'\)"


def languages(o, src):
    def tags(text):
        return ["".join(m) for m in re.findall(TAG, text)]

    def pairs(name):
        body = between(src, f"static const LangTag {name}[] = {{", "\n};")
        body = re.sub(r"/\*.*?\*/", "", body, flags=re.S)
        out = []
        for ln in body.splitlines()[1:]:
            t = re.search(TAG + r",\s*(" + TAG + r"|HB_TAG_NONE)", ln)
            if t:
                g = t.groups()
                out.append(("".join(g[:4]).strip(), "" if g[4] == "HB_TAG_NONE" else "".join(g[5:9])))
        return out

    table = {}
    for lang, t in pairs("ot_languages2") + pairs("ot_languages3"):
        table.setdefault(lang, []).append(t)
    values = tags(re.sub(r"/\*.*?\*/", "", between(src, "ot_languages3_multi_values[] = {", "\n};"), flags=re.S))
    multi = re.sub(r"/\*.*?\*/", "", between(src, "ot_languages3_multi[] = {", "\n};"), flags=re.S)
    for m in re.finditer(TAG + r",\s*(\d+),\s*(\d+)", multi):
        table["".join(m.groups()[:4]).strip()] = values[int(m[5]):int(m[5]) + int(m[6])]
    for b in tags(re.sub(r"/\*.*?\*/", "", between(src, "ot_languages3_blocked[] = {", "\n};"), flags=re.S)):
        table[b.strip()] = []
    o.s.append("pub const Language = struct { subtag: []const u8, tags: []const [4]u8 };\n")
    o.s.append("/// Primary language subtags, sorted; no tags means OpenType has none for the language.\n"
               "pub const languages = [_]Language{")
    for lang in sorted(table):
        ts = [t for t in table[lang] if t]
        o.s.append(f'    .{{ .subtag = "{lang}", .tags = &.{{' +
                   (" " + ", ".join(f'"{t}".*' for t in ts) + " " if ts else "") + "} },")
    o.s.append("};\n")

    # hb_ot_tags_from_complex_language: tests in order, the first that holds decides.
    body = between(src, "hb_ot_tags_from_complex_language (", "\n/**")
    body = re.sub(r"/\*.*?\*/", "", body, flags=re.S)
    head, tail = body.split("switch (lang_str[0])", 1)
    o.s.append("pub const Complex = struct {\n    /// The tag starts with this; `whole` allows nothing after it, otherwise a `-` or the end follows\n"
               "    /// (or, when `subtag` is set, anything).\n    prefix: []const u8 = \"\",\n    whole: bool = false,\n"
               "    /// ... and this subtag occurs after it.\n    subtag: []const u8 = \"\",\n    tags: []const [4]u8,\n};\n")
    o.s.append("/// Languages told apart by more than their first subtag; the first match decides.\npub const complex = [_]Complex{")

    def emit(prefix, whole, subtag, text):
        ts = ", ".join(f'"{t}".*' for t in tags(text))
        o.s.append(f'    .{{ .prefix = "{prefix}", .whole = {str(whole).lower()}, .subtag = "{subtag}", .tags = &.{{ {ts} }} }},')

    count = 0
    for m in re.finditer(r'subtag_matches \(p, limit, "-(\w+)", \d+\)\)\s*\{(.*?)return true;', head, flags=re.S):
        emit("", False, m[1], m[2])
        count += 1
    for case in re.finditer(r"case '(.)':(.*?)break;", tail, flags=re.S):
        for m in re.finditer(r"if \((.*?)\)\s*\{\n(.*?)return true;", case[2], flags=re.S):
            cond = m[1]
            count += 1
            if x := re.search(r'strcmp \(&lang_str\[1\], "([^"]+)"\)', cond):
                emit(case[1] + x[1], True, "", m[2])
            elif x := re.search(r'strncmp \(&lang_str\[1\], "([^"]+)", \d+\)', cond):
                y = re.search(r'subtag_matches \(lang_str, limit, "-(\w+)"', cond)
                emit(case[1] + x[1], False, y[1], m[2])
            else:
                x = re.search(r'lang_matches \(&lang_str\[1\], limit, "([^"]+)"', cond)
                emit(case[1] + x[1], False, "", m[2])
    assert count == body.count("return true;"), (count, body.count("return true;"))
    o.s.append("};\n")


def main():
    ucd_dir, hb_dir, dst = sys.argv[1:4]
    ucd = gen_ucd.load(ucd_dir)
    hb = {}
    for name, want in PINS.items():
        raw = open(os.path.join(hb_dir, name), "rb").read()
        got = hashlib.sha256(raw).hexdigest()
        if got != want:
            sys.exit(f"{name}: sha256 {got}, pinned {want}")
        hb[name] = raw.decode("utf-8")

    o = gen_ucd.Out("Syllable categories and grammars of the Indic, Khmer, Myanmar and Universal shapers.",
                    ["HarfBuzz 15.2.0 (testdata/licenses/LICENSE-HARFBUZZ.txt)", "IndicSyllabicCategory.txt", "IndicPositionalCategory.txt",
                     "Microsoft's additions to both (MIT)"])
    o.s.append("pub const Machine = struct {\n    width: u8,\n    /// Category to column.\n"
               "    class: *const [64]u8,\n    /// `next[state * width + column]`; state 0 is dead, 1 is the start.\n    next: []const u8,\n"
               "    /// Kind of syllable that ends in this state, or 255.\n    accept: []const u8,\n};\n")
    g = {n: Grammar(between(hb[f"hb-ot-shaper-{n}-machine.rl"], "export ", "}%%")) for n in ("indic", "khmer", "myanmar", "use")}
    syllabic = {}
    for n in ("indic", "khmer", "myanmar"):
        for k, v in g[n].symbols.items():
            assert syllabic.setdefault(k, v) == v or (k, n) in (("V", "khmer"),), (k, n)
    o.s.append("/// Categories of the Indic, Khmer and Myanmar grammars, one numbering.\npub const Cat = struct {")
    o.s += [f"    pub const {k}: u8 = {v};" for k, v in sorted(syllabic.items(), key=lambda x: (x[1], x[0]))]
    o.s.append("};\n\n/// Categories of the Universal grammar.\npub const Use = struct {")
    o.s += [f"    pub const {k}: u8 = {v};" for k, v in sorted(g["use"].symbols.items(), key=lambda x: x[1])]
    o.s.append("};\n\n/// Where a character goes in its syllable, left to right.\npub const Pos = struct {")
    o.s += [f"    pub const {k}: u8 = {i};" for i, k in enumerate(POSITIONS)]
    o.s.append("};\n")
    data = indic_categories(hb["gen-indic-table.py"], ucd)
    o.trie("indic_category", "u8", [syllabic[data[u][0]] if u in data else 0 for u in range(N)], "`Cat` of a character.")
    o.trie("indic_position", "u8", [POSITIONS.index(data[u][1]) if u in data else POSITIONS.index("END") for u in range(N)],
           "`Pos` of a character.")
    extra = {"syllabic": hb["ms-use/IndicSyllabicCategory-Additional.txt"].splitlines(),
             "positional": hb["ms-use/IndicPositionalCategory-Additional.txt"].splitlines()}
    use = use_categories(hb["gen-use-table.py"], ucd, extra)
    o.trie("use_category", "u8", [g["use"].symbols[use[u]] if u in use else 0 for u in range(N)], "`Use` of a character.")
    for n, doc in (("indic", "Indic"), ("khmer", "Khmer"), ("myanmar", "Myanmar"), ("use", "Universal")):
        emit_machine(o, n, g[n], f"The {doc} syllable grammar")
    seqs = []
    for ln in hb["ms-use/IndicShapingInvalidCluster.txt"].splitlines():
        ln = ln.split("#")[0].split(";")[0].split()
        if ln:
            s = [int(x, 16) for x in ln]
            if not any(s[:len(t)] == t for t in seqs):
                seqs.append(s)
    o.s.append("/// Vowel sequences that look like another vowel: a dotted circle goes before the last one.\n"
               "/// Sorted; `c` is 0 when there are two.\npub const vowel_constraints = [_]struct { a: u32, b: u32, c: u32 }{")
    o.s += ["    .{ .a = 0x%04X, .b = 0x%04X, .c = 0x%04X }," % tuple((s + [0])[:3]) for s in sorted(seqs)]
    o.s.append("};\n")
    o.write(os.path.join(dst, "syllables.zig"))

    o = gen_ucd.Out("Arabic presentation forms, for fonts that have them but no GSUB.",
                    ["UnicodeData.txt", "the ligature list of HarfBuzz 15.2.0 (testdata/licenses/LICENSE-HARFBUZZ.txt)"])
    o.s.pop()
    arabic(o, ucd, hb["gen-arabic-table.py"])
    o.write(os.path.join(dst, "arabic_forms.zig"))

    o = gen_ucd.Out("BCP 47 language tags to OpenType language system tags.", ["HarfBuzz 15.2.0 (testdata/licenses/LICENSE-HARFBUZZ.txt)"])
    o.s.pop()
    languages(o, hb["hb-ot-tag-table.hh"])
    o.write(os.path.join(dst, "languages.zig"))


if __name__ == "__main__":
    main()
