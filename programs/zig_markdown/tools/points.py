#!/usr/bin/env python3
"""Every character there is, through the terminal and text output: points.py ZMARKDOWN

Python's own Unicode data says which characters control a terminal, reorder text or show nothing.
Apart from line feeds and the colors zmarkdown writes, none may come out of a document, whether it
stands in a paragraph, code, a cell, HTML or an address, as itself or as `&#...;`."""
import re, subprocess, sys, unicodedata

exe = sys.argv[1]
points = [c for c in range(1, 0x110000) if not 0xD800 <= c < 0xE000]
# U+200E is written after text from right to left. The others change how their neighbors look.
ALLOWED = {0x0A, 0xAD, 0x200C, 0x200D, 0x200E, 0x180B, 0x180C, 0x180D, 0x180F} | set(range(0xFE00, 0xFE10))
IGNORABLE = {0x34F, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x3164, 0xFFA0} | set(range(0xE0000, 0xE1000)) | set(range(0xFFF0, 0xFFFC))
FORMS = {
    "paragraph": "x%sx\n\n",
    "code": "```\nx%sx\n```\n",
    "inline code": "`x%sx`\n\n",
    "heading": "# x%sx\n",
    "cell": "|x%sx|\n|-|\n|x%sx|\n\n",
    "html": "<div>x%sx</div>\n\n",
    "address": "[a](<b%sb> 't%st')\n\n",
    "image": "![x%sx](b)\n\n",
    "info": "```x%sx\n```\n",
    "footnote": "[^x%sx]\n\n[^x%sx]: x%sx\n\n",
}
bad = {}
for name, form in FORMS.items():
    for entity in (False, True):
        for at in range(0, len(points), 100_000):
            text = "".join(form.replace("%s", f"&#{c};" if entity else chr(c)) for c in points[at : at + 100_000])
            for how in (["--color=always"], ["--color=never"], ["--text"]):
                out = subprocess.run([exe, "--width=1000", *how], input=text.encode(), capture_output=True, check=True).stdout.decode()
                if how == ["--color=always"]:
                    out = re.sub(r"\x1b\[0(;[0-9]+)*m", "", out)
                for ch in set(out):
                    c = ord(ch)
                    control = unicodedata.category(ch) in ("Cc", "Cf", "Zl", "Zp") or unicodedata.bidirectional(ch) in ("LRE", "RLE", "LRO", "RLO", "PDF", "LRI", "RLI", "FSI", "PDI")
                    if (control or c in IGNORABLE) and c not in ALLOWED and not (how == ["--text"] and c == 9):
                        bad.setdefault(c, set()).add(f"{name}{' as entity' if entity else ''} {how[0]}")
for c, where in sorted(bad.items()):
    print(f"U+{c:04X} {unicodedata.category(chr(c))} {unicodedata.name(chr(c), '?')}: {len(where)} ways, {sorted(where)[0]}")
print(f"{len(points)} characters in {2 * len(FORMS)} places, {len(bad)} that should not come out")
sys.exit(bool(bad))
