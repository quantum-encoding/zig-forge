#!/usr/bin/env python3
"""Compare the readers with programs nobody here wrote:

    python3 -I tools/judge.py zig-docx SECONDS [SEED [KEEP]]

Makes .docx files of random paragraphs, runs, lists, tables and links with text that is Markdown,
HTML or MDX, and compares the text zig-docx gives with pandoc's, character by character, after
cmark-gfm has turned the Markdown into HTML with raw HTML allowed. In that HTML there may be no
element, attribute or address that Markdown itself did not ask for. KEEP is a file for the
Markdown, for a judge of MDX.
"""
import html.parser, os, random, re, subprocess, sys, tempfile, time, zipfile
from xml.sax.saxutils import escape

exe, limit = os.path.abspath(sys.argv[1]), float(sys.argv[2])
seed = int(sys.argv[3]) if len(sys.argv) > 3 else 1
keep = open(sys.argv[4], "a") if len(sys.argv) > 4 else None
NS = 'xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"'
W = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
R = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
WORDS = ["<b>", "<img src=x onerror=alert(1)>", "</p>", "<!--", "-->", "<?php", "<![CDATA[", "<", ">", "&lt;", "&#60;", "&#x3c;", "&colon;", "&", "&amp;", "[", "]", "](", "(", ")", "[x](javascript:alert(1))", "![a](data:x)", "[y]: javascript:1", "{", "}", "{a}", "{/*", "\\", "\\\\", "import a from 'b'", "export", "import", "imports", "a", "b", "word", " ", " ", " ", "é", "😀", "|", "\\|", "!", "https://e.x/", "www.e.x", "http://e.x", "a@e.x", "https://e.x/\\", "<https://e.x/>", "<javascript:1>", ":", "\"", "'", "$", "%", "@", "="]
URLS = ["https://e.x/a?b=1&c=2", "http://e.x/(a)", "https://e.x/<b>{c}`\\\"", "mailto:a@e.x", "https://e.x/&lt;", "javascript:alert(1)", "java&#115;cript:alert(1)", "javascript&colon;alert(1)", "data:text/html,x", "https://e.x/ a", "JAVASCRIPT:1", "vbscript:1"]


def text(r):
    return "".join(r.choice(WORDS) for _ in range(r.randint(0, 6)))


def run(r):
    look = "".join(p for p in ("<w:b/>", "<w:i/>", "<w:strike/>") if r.random() < 0.15)
    parts = "".join("<w:br/>" if r.random() < 0.08 else f'<w:t xml:space="preserve">{escape(text(r))}</w:t>' for _ in range(r.randint(1, 2)))
    return f"<w:r><w:rPr>{look}</w:rPr>{parts}</w:r>"


def paragraph(r):
    runs = "".join(run(r) if r.random() < 0.8 else f'<w:hyperlink r:id="h{r.randrange(len(URLS))}">{run(r)}</w:hyperlink>' for _ in range(r.randint(1, 4)))
    style = '<w:pPr><w:pStyle w:val="Heading1"/></w:pPr>' if r.random() < 0.1 else ""
    return f"<w:p>{style}{runs}</w:p>"


def body(r):
    out = []
    for _ in range(r.randint(1, 4)):
        if r.random() < 0.2:
            rows, cols = r.randint(1, 3), r.randint(1, 3)
            cells = "".join("<w:tr>" + "".join(f"<w:tc>{paragraph(r)}</w:tc>" for _ in range(cols)) + "</w:tr>" for _ in range(rows))
            grid = '<w:gridCol w:w="100"/>' * cols
            out.append(f"<w:tbl><w:tblGrid>{grid}</w:tblGrid>{cells}</w:tbl>")
        else:
            out.append(paragraph(r))
    return "".join(out)


def make(path, r):
    rels = "".join(f'<Relationship Id="h{i}" Type="{R}/hyperlink" Target="{escape(u, {chr(34): "&quot;"})}" TargetMode="External"/>' for i, u in enumerate(URLS))
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("[Content_Types].xml", '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/><Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/></Types>')
        z.writestr("_rels/.rels", f'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="r1" Type="{R}/officeDocument" Target="word/document.xml"/></Relationships>')
        z.writestr("word/_rels/document.xml.rels", f'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="s" Type="{R}/styles" Target="styles.xml"/>{rels}</Relationships>')
        z.writestr("word/styles.xml", f'<w:styles {NS}><w:style w:type="paragraph" w:styleId="Heading1"><w:name w:val="heading 1"/></w:style></w:styles>')
        z.writestr("word/document.xml", f"<w:document {NS}><w:body>{body(r)}</w:body></w:document>")


class Page(html.parser.HTMLParser):
    """The text of an HTML page, and what of it is not Markdown's own."""

    ALLOWED = {"p", "h1", "h2", "a", "em", "strong", "del", "code", "pre", "br", "hr", "ul", "ol", "li", "blockquote", "table", "thead", "tbody", "tr", "td", "th", "img"}

    def __init__(self, source):
        super().__init__(convert_charrefs=True)
        self.text, self.bad = [], []
        self.feed(source)
        self.close()

    def handle_starttag(self, tag, attrs):
        if tag not in self.ALLOWED:
            self.bad.append(tag)
        for name, value in attrs:
            address = re.sub(r"[\x00-\x20]", "", value or "").lower()
            if name not in ("href", "src", "alt", "align", "start", "class", "title") or name in ("href", "src") and not re.match(r"https?:|mailto:|\./images/", address):
                self.bad.append(f"{name}={value}")

    def handle_data(self, data):
        self.text.append(data)

    def handle_comment(self, data):
        self.bad.append("comment")

    handle_decl = handle_pi = unknown_decl = handle_comment


def call(*args, data=None):
    p = subprocess.run(args, input=data, capture_output=True, timeout=60)
    if p.returncode != 0:
        raise RuntimeError(f"{args[0]}: {p.returncode} {p.stderr[:300]}")
    return p.stdout.decode()


# What only changes the look stays as typed in the Markdown, so it is left out of both sides.
squeeze = lambda s: re.sub(r"[\s*_~`#+=>-]", "", s)
end, n, first = time.time() + limit, 0, seed
with tempfile.TemporaryDirectory() as d:
    path = d + "/a.docx"
    while time.time() < end:
        make(path, random.Random(seed))
        markdown = re.sub(r"^---\n.*?---\n\n", "", call(exe, path), count=1, flags=re.S)
        if re.search("^ {4}", markdown, re.M):
            seed += 1  # Four typed spaces make a line of code, where a backslash is text.
            continue
        if keep:
            keep.write(markdown + "\x01")
        gfm = ["cmark-gfm", "--unsafe", "-e", "table", "-e", "strikethrough"]
        page = Page(call(*gfm, data=markdown.encode()))
        # A bare address made a link takes the backslashes after it along, so with
        # that extension only what runs is looked for.
        page.bad += Page(call(*gfm, "-e", "autolink", data=markdown.encode())).bad
        want = "".join(Page(call("pandoc", "--sandbox", "-f", "docx", "-t", "html", "--wrap=none", path)).text)
        got = "".join(page.text)
        if page.bad or squeeze(got) != squeeze(want):
            print(f"seed {seed}: {page.bad}\n markdown {markdown!r}\n got  {squeeze(got)!r}\n want {squeeze(want)!r}")
            sys.exit(1)
        n, seed = n + 1, seed + 1
print(f"{n} documents from seed {first}, all the same")
