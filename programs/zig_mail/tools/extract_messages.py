#!/usr/bin/env python3
"""Write testdata/rfc_messages.txt: the example messages of RFC 5322 appendix A and RFC 2049
appendix A, taken out of the text of the RFCs.

    python3 -I tools/extract_messages.py <directory with rfc5322.txt and rfc2049.txt> > testdata/rfc_messages.txt

Each message follows a line "%%%% <name>". Line ends are LF here; the tests make them CRLF.
"""
import hashlib, re, sys

WANT = {
    "rfc5322.txt": "cb459acca15a2aa895863eaeff6f1d5b9c4ca15578ae3e3706f757787a385969",
    "rfc2049.txt": "7b3f6345f7c9cfc8f46ec68ef5a651932803b83b475ba6b181d2e9993eab4600",
}


def load(name):
    data = open(sys.argv[1] + "/" + name, "rb").read()
    digest = hashlib.sha256(data).hexdigest()
    if digest != WANT[name]:
        sys.exit("%s: sha256 is %s" % (name, digest))
    # Page breaks: the footer, the form feed, the header and the blank lines around them.
    text = data.decode("utf-8-sig").replace("\r\n", "\n")
    return re.sub(r"\n+[^\n]*\[Page \d+\]\n\f\n?[^\n]*\n+", "\n", text)


def section(text, start, end):
    a = re.search(r"^" + start, text, re.M)
    b = re.compile(r"^" + end, re.M).search(text, a.end())
    return text[a.end():b.start()]


t = section(load("rfc5322.txt"), r"Appendix A\.1\.  Addressing", r"Appendix B\.")
blocks = re.findall(r"^   ----\n(.*?)^   ----\n", t, re.S | re.M)
for i, block in enumerate(blocks):
    print("%%%%%%%% rfc5322-%d" % (i + 1))
    for line in block.splitlines():
        line = line[3:]
        print("  " if line == "__" else line)
t = section(load("rfc2049.txt"), r"Appendix A -- A Complex Multipart Example\n", r"Appendix B")
print("%%%% rfc2049")
at = t.index("     MIME-Version")
for line in t[at:].rstrip().splitlines():
    print(line[5:])
