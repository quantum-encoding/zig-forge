"""Compares with cmark or cmark-gfm on random documents:
compare.py BATCH commonmark LIBCMARK SECONDS SEED
compare.py BATCH gfm|github LIBCMARK_GFM SECONDS SEED      (libcmark-gfm-extensions beside it)

BATCH is the program that `zig build batch` makes. Prints short documents whose pages
differ, and the counts."""
import ctypes, os, random, re, sys, tempfile, time

batch, mode, lib, seconds, seed = sys.argv[1:6]
github = mode.endswith("github")
gfm = github or mode.endswith("gfm")
c = ctypes.CDLL(lib, mode=ctypes.RTLD_GLOBAL)
free = ctypes.CDLL(None).free
free.argtypes = [ctypes.c_void_p]
UNSAFE = (0 if mode.startswith("safe-") else 1 << 17) | github << 13
if gfm:
    e = ctypes.CDLL(lib.replace("libcmark-gfm.", "libcmark-gfm-extensions."))
    e.cmark_gfm_core_extensions_ensure_registered()
    for f, a, r in [("cmark_parser_new", [ctypes.c_int], ctypes.c_void_p), ("cmark_parser_feed", [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t], None),
                    ("cmark_parser_finish", [ctypes.c_void_p], ctypes.c_void_p), ("cmark_find_syntax_extension", [ctypes.c_char_p], ctypes.c_void_p),
                    ("cmark_parser_attach_syntax_extension", [ctypes.c_void_p] * 2, ctypes.c_int), ("cmark_render_html", [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p], ctypes.c_void_p),
                    ("cmark_node_free", [ctypes.c_void_p], None), ("cmark_parser_free", [ctypes.c_void_p], None)]:
        getattr(c, f).argtypes, getattr(c, f).restype = a, r
    exts = [c.cmark_find_syntax_extension(n) for n in (b"table", b"strikethrough", b"autolink", b"tasklist")]
    assert all(exts)
else:
    c.cmark_markdown_to_html.argtypes, c.cmark_markdown_to_html.restype = [ctypes.c_char_p, ctypes.c_size_t, ctypes.c_int], ctypes.c_void_p

def theirs(s):
    if gfm:
        p = c.cmark_parser_new(UNSAFE)
        for x in exts: c.cmark_parser_attach_syntax_extension(p, x)
        c.cmark_parser_feed(p, s, len(s))
        d = c.cmark_parser_finish(p)
        h = c.cmark_render_html(d, UNSAFE, None)
    else: h = c.cmark_markdown_to_html(s, len(s), UNSAFE)
    r = ctypes.string_at(h)
    free(h)
    if gfm: c.cmark_node_free(d); c.cmark_parser_free(p)
    return r

COMMON = ["a", "b", "foo", " ", " ", "  ", "    ", "\t", "\n", "\n", "\n\n", "\n\n", "*", "**", "***", "_", "__", "`", "``", "```", "```\n", "~~~", "[", "]", "(", ")", "![", "](",
          "](/u)", "[a]", "[a]: /u\n", "[b]: <x y> 't'\n", "[a]:", "][", "[]", "<", ">", "> ", ">", "- ", "* ", "+ ", "1. ", "2) ", "-", "---", "***\n", "===", "=", "# ", "## ", "#", "\\", "\\\n",
          "&amp;", "&copy;", "&#65;", "&", ";", "<a>", "</a>", "<a href=\"b\">", "<!--", "-->", "<div>", "</div>", "<pre>", "</pre>", "<?", "?>", "<!X", "<http://a.b>", "<a@b.c>", "\"", "'", ".", "!", ":", "/",
          "é", "中", "\u00a0", "“", "€", "\r\n", "\"t\"", "'t'", "  \n", "0", "1", "&nbsp;", "%20", "http:", "(b)", "\n- ", "\n  ", "\n    ", "\n> ", "\n1. "]
GFM = ["|", "|", "|", " | ", "|-|", "\n|-|-|\n", "| - | - |\n", "\n-|-\n", ":-:", "|:-", "~", "~~", "~~~", "[ ] ", "[x] ", "- [ ] a", "www.", "www.a.b", "http://", "https://a.b/c", "http://a.b", "@", "a@b.c", "ftp://x.y", "\\|", "_", "a_b", "&hl;", "mailto:", "xmpp:", "/x", "?q=", ")", "a | b\n"]
if github: GFM += ["[^a]", "[^a]", "[^b]", "[^a]: ", "\n[^a]: ", "\n[^b]: ", "\n\n[^b]:\n    ", "[^", "[^A]", "\n    "]
rnd = random.Random(int(seed))

def make():
    words = COMMON + GFM if gfm else COMMON
    if rnd.random() < 0.5: words = rnd.sample(words, 12)
    return "".join(rnd.choice(words) for _ in range(rnd.choice((4, 8, 15, 40)))).encode()

def ours(docs):
    with tempfile.TemporaryDirectory() as t:
        open(t + "/in", "wb").write(b"\x1e".join(docs))
        assert os.spawnv(os.P_WAIT, batch, [batch, mode, t + "/in", t + "/out"]) == 0
        return open(t + "/out", "rb").read().split(b"\x1e")

KNOWN = {
    # cmark keeps the spaces before the text of a lazy continuation line.
    "only space": lambda s, a, b: re.sub(rb"\s+", b"", a) == re.sub(rb"\s+", b"", b),
    # Its pattern for <?...?> does not take a '?' before the end.
    "<??": lambda s, a, b: re.search(rb"<\?+\?>|\?\?>", s),
    # An item may start with one blank line, also if that has spaces.
    "empty item": lambda s, a, b: re.search(rb"([-+*]|\d[.)])[ \t]*\r?\n[ \t]+(\r?\n|$)", s),
    # The specification does not say what the HTML in the text of an image becomes.
    "alt": lambda s, a, b: (x := re.sub(rb'alt="[^"]*"', b"", a)) != a and x == re.sub(rb'alt="[^"]*"', b"", b),
    # Comments and declarations: it does not look for more kinds after one that has no end,
    # and does not know <!----->.
    "<!": lambda s, a, b: b"<!" in s,
    # A backslash before a character reference in the info of a code block.
    "info": lambda s, a, b: re.search(rb"(```|~~~).*\\&", s),
    # Its list of positions of backticks gets out of step.
    "backticks": lambda s, a, b: s.count(b"`") > 4 and a.count(b"<code>") < b.count(b"<code>"),
    # A title that is followed by something is none.
    "[a]: b 't' c": lambda s, a, b: re.sub(rb' title="[^"]*"', b"", a) == re.sub(rb' title="[^"]*"', b"", b),
    # Two blocks in an item with a blank line between, the first one a thematic break.
    "- ***": lambda s, a, b: re.search(rb"([*] *[*] *[*]|- *- *-|_ *_ *_)[ \t]*\r?\n[ \t>]*\r?\n", s),
    # A thematic break after nothing but definitions.
    "[a]: b, ---": lambda s, a, b: b"]:" in s and a.count(b"<hr />") < b.count(b"<hr />"),
}
if gfm: KNOWN |= {
    # cmark-gfm is based on 0.29 of the specification, where symbols are not punctuation and
    # parentheses in a definition need not match.
    "symbol": lambda s, a, b: "€".encode() in s or b"&copy;" in s,
    "[a]:(": lambda s, a, b: re.search(rb"\]:\s*[^\s]*[(]", s),
    # It links "www." without a host.
    "www.": lambda s, a, b: re.search(rb"www\.([^a-zA-Z0-9\x80-\xff]|$)", s),
    # The specification allows a digit at the end of the host.
    "a@b.0": lambda s, a, b: re.search(rb"@[-\w.]*[0-9]|@[.]|@[-\w.]*\\", s),
    # It looks past '~' for what is beside '*' and '_'.
    "~*": lambda s, a, b: re.search(rb"~\s*[*_]|[*_]\s*~", s),
    # It makes no link after a '[' that starts none, and a check box without a text.
    "[www.": lambda s, a, b: b"[" in s and a.count(b"<a ") < b.count(b"<a "),
    "[ ]": lambda s, a, b: re.search(rb"\[[ x]\]\s*(\n|$)", s),
    "a_": lambda s, a, b: re.search(rb"(www\.|://)[-\w.\x80-\xff]*_", s) and a.count(b"<a ") < b.count(b"<a "),
    "&#65;@": lambda s, a, b: b"@" in s and b"&#" in s,
    # Its emphasis has a fault that cmark no longer has.
    "emphasis": lambda s, a, b: re.sub(rb"</?(em|strong)>|[*_]", b"", a) == re.sub(rb"</?(em|strong)>|[*_]", b"", b),
    # A task in an item that starts on the same line as the one around it.
    "- - [ ]": lambda s, a, b: re.search(rb"([-+*>]|\d[.)])[ \t]*([-+*]|\d[.)])[ \t]+\[[ x]\]", s),
    "<a>": lambda s, a, b: re.search(rb"\n[ >]*</?a", s),
}
if github: KNOWN |= {
    # It loses what is after a bracket inside what looks like a reference.
    "[^[": lambda s, a, b: re.search(rb"\[\^[^\]]*\[", s),
    # And what is on another line.
    "[^\\n": lambda s, a, b: re.search(rb"\[\^[^\]]*\n", s),
}
known = dict.fromkeys(KNOWN, 0)

def differ(s, h):
    t = theirs(s)
    if t == h: return False
    for k, f in KNOWN.items():
        if f(s, t, h): known[k] += 1; return False
    return True

end, n, bad = time.time() + float(seconds), 0, []
while time.time() < end:
    docs = [make() for _ in range(5000)]
    n += len(docs)
    for s, h in zip(docs, ours(docs), strict=True):
        if differ(s, h): bad.append(s)
def shrink(s):
    # Takes characters out as long as the pages differ.
    t, size = s.decode(), len(s)
    while size:
        cut = list(dict.fromkeys(x for i in range(0, len(t)) if (x := t[:i] + t[i + size:]) != t))
        if cut:
            for x, h in zip(cut, ours([x.encode() for x in cut])):
                if differ(x.encode(), h): t = x; break
            else: size = min(size, len(t)) // 2 if size > 1 else 0
        else: size = 0
    return t.encode()
counts = dict(known)
small = {}
for s in sorted(bad, key=len)[:60]: small.setdefault(shrink(s), s)
for s in sorted(small, key=len)[:25]:
    print("====", s); print("theirs", theirs(s)); print("ours  ", ours([s])[0])
print(f"{n} documents, {len(bad)} differ; known differences: {counts}")
