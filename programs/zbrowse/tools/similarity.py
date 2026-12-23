#!/usr/bin/env python3
"""How close zbrowse comes to WebKit on the made-up sites, by element boxes and by pixels.

usage: python3 tools/similarity.py ZBROWSE WEBKIT_PAGE WORKDIR
WEBKIT_PAGE is tools/webkit_page.swift compiled with swiftc. Each site is drawn twice: with the
fonts each program would use, and with zbrowse's own fonts in both, which leaves only layout and
drawing to differ. Sites are served on a loopback port for the length of the run.
"""
import functools, http.server, json, os, re, shutil, statistics, subprocess, sys, threading
from PIL import Image, ImageChops

zb, wk, work = sys.argv[1:4]
here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
fonts = [os.path.join(here, "fonts", f) for f in os.listdir(os.path.join(here, "fonts")) if f.endswith(".ttf")]
fonts += [os.path.join(here, "../zfont/fonts", f) for f in ("Inter-Regular.ttf", "JetBrainsMono-Regular.ttf")]


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a):
        pass


def flat(path, size=None):
    im = Image.open(path).convert("RGBA")
    out = Image.new("RGBA", im.size, "white")
    out.alpha_composite(im)
    out = out.convert("RGB")
    return out.resize(size, Image.BOX) if size and out.size != size else out


def face(family, path, weight, style):
    name = os.path.basename(path)
    return f"@font-face{{font-family:'{family}';src:url(/{name});font-weight:{weight};font-style:{style}}}"


faces = "<style>" + "".join(
    face(fam, f, 700 if "Bold" in f else 400, "italic" if "Italic" in f else "normal")
    for f in fonts
    for fam in [{"I": "Inter", "J": "JetBrains Mono", "L": "Liberation Serif"}[os.path.basename(f)[0]]]
) + "pre,code,kbd{font-family:'JetBrains Mono'}</style>"

rows = []
for site, page in (("agent/fixed", "/"), ("agent/landing", "/"), ("pages", "/article.html"), ("pages", "/tables.html")):
    for same in (False, True):
        src = os.path.join(work, "site")
        shutil.rmtree(src, ignore_errors=True)
        shutil.copytree(os.path.join(here, "testdata", site), src)
        if same:
            for f in fonts:
                shutil.copy(f, src)
            for root, _, names in os.walk(src):
                for n in names:
                    if n.endswith((".html", ".css")):
                        p = os.path.join(root, n)
                        t = open(p).read()
                        t = re.sub(r"Inter,system-ui,sans-serif|system-ui,sans-serif", "Inter", t)
                        t = t.replace("Georgia, serif", "Liberation Serif").replace("sans-serif", "Inter")
                        t = re.sub("</head>|(?=<h2>Tide)", lambda m: faces + m.group(0), t, count=1)
                        open(p, "w").write(t)
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=src))
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        url = f"http://127.0.0.1:{srv.server_port}{page}"
        for w, h in ((390, 844), (1280, 800)):
            a, b, j = (os.path.join(work, n) for n in ("zb.png", "wk.png", "wk.json"))
            subprocess.run([wk, url, str(w), str(h), b, j], check=True, timeout=60)
            subprocess.run([zb, "shot", url, "--full", "--width", str(w), "-o", a], stdout=subprocess.DEVNULL, timeout=60)
            ours = json.loads(subprocess.run([zb, "boxes", url, "--width", str(w)], capture_output=True, text=True, timeout=60).stdout)
            theirs = {k: r for k, *r in json.load(open(j))}
            page_h = theirs.pop("page")[3]
            errs = []
            for k, r in theirs.items():
                if r[2] <= 0 or r[3] <= 0 or k not in ours:
                    continue
                errs.append(max(abs(x - y) for x, y in zip(r, ours[k])))
            x = flat(a)
            y = flat(b, (w, round(page_h)))
            H = max(x.height, y.height)
            X, Y = (Image.new("RGB", (w, H), "white") for _ in "ab")
            X.paste(x)
            Y.paste(y)
            d = ImageChops.difference(X, Y).convert("L")
            close = sum(d.histogram()[:33]) / (w * H)
            rows.append((site + page, w, "same fonts" if same else "own fonts", len(errs), statistics.median(errs), sum(e <= 4 for e in errs) / len(errs), sum(e <= 16 for e in errs) / len(errs), close, x.height, round(page_h)))
            if not same:
                s = Image.new("RGB", (w * 2 + 10, H), "red")
                s.paste(X)
                s.paste(Y, (w + 10, 0))
                s.save(os.path.join(work, f"side-{site.split('/')[-1]}-{page.strip('/').split('.')[0] or 'index'}-{w}.png"))
        srv.shutdown()
print(f"{'page':28}{'width':>6} {'':11}{'elements':>9}{'median px':>10}{'<=4px':>7}{'<=16px':>7}{'pixels':>8}  height")
for r in rows:
    print(f"{r[0]:28}{r[1]:>6} {r[2]:11}{r[3]:>9}{r[4]:>10.1f}{r[5]:>7.0%}{r[6]:>7.0%}{r[7]:>8.1%}  {r[8]} / {r[9]}")
for m in ("own fonts", "same fonts"):
    s = [r for r in rows if r[2] == m]
    n = sum(r[3] for r in s)
    print(f"{m}: {sum(r[5] * r[3] for r in s) / n:.0%} of {n} elements within 4 px, {sum(r[6] * r[3] for r in s) / n:.0%} within 16 px; {statistics.mean(r[7] for r in s):.1%} of pixels alike")
