#!/usr/bin/env python3
"""The applications of testdata/frameworks in zbrowse and in a real browser, after the same clicks.

usage: python3 -I tools/compare_apps.py ZBROWSE OUTDIR [case…]
The browser is the one `baton browser` drives, in a window. Every element zbrowse lists is looked up
there by its selector: its text must be the same, and its box is compared. Form controls are looked at
in the pictures as well: a checkbox or radio button must look chosen in both or in neither, and a
drop-down list must have its arrow in both or in neither. Pictures of both go to OUTDIR. The applications are served on a loopback port for the length of the run.
"""
import functools, http.server, json, os, re, statistics, struct, subprocess, sys, threading, time, zlib

zb, out, only = os.path.abspath(sys.argv[1]), sys.argv[2], sys.argv[3:]
apps = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "testdata", "frameworks")
os.makedirs(out, exist_ok=True)

TASKS = "click a[href='/tasks']"
FORM = "click a[href='/form']"
SPA = {
    "start": [],
    "state": ["click #more", "click #twice"],
    "tasks": [TASKS],
    "list": [TASKS, "click #reverse", "click li[data-id='3'] input", "click li[data-id='1'] .remove"],
    "error": [TASKS, "click #broken"],
    "form": [FORM, "click input[name='title']", "type water plants", "click input[value='large']", "click input[name='urgent']"],
    "invalid": [FORM, "click input[name='title']", "type ab"],
    "lazy": ["click a[href='/about']"],
    "dark": ["click #theme"],
}
CASES = {f"{a}-{n}": (a, s) for a in ("react", "svelte") for n, s in SPA.items()}
CASES |= {
    "react-ssr-start": ("react-ssr", []),
    "sveltekit-start": ("sveltekit", []),
    "sveltekit-notes": ("sveltekit", ["click a[href='/notes']"]),
}


class App(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send_head(self):
        # As hosts of single-page applications do: an address that is no file is the page.
        p = self.translate_path(self.path)
        if not os.path.exists(p) and "." not in os.path.basename(self.path):
            self.path = self.path.rstrip("/") + ".html" if os.path.exists(p.rstrip("/") + ".html") else "/index.html"
        return super().send_head()


def browser(*a):
    r = subprocess.run(["baton", "browser", *a, "--tab", tab], capture_output=True, text=True, timeout=60)
    if r.returncode:
        raise RuntimeError(f"baton browser {a}: {r.stdout}{r.stderr}")
    return r.stdout.strip()


ASK = """JSON.stringify(%s.map(s => { let e; try { e = document.querySelector(s) } catch { } if (!e) return null;
const r = e.getBoundingClientRect(); const control = ['INPUT', 'SELECT', 'TEXTAREA'].includes(e.tagName);
return [(e.innerText || '').replace(/\\s+/g, ''), r.x + scrollX, r.y + scrollY, r.width, r.height, control] }))"""

CONTROLS = """JSON.stringify([...document.querySelectorAll('input, select, textarea')].filter(e => e.type != 'hidden').map(e => { const r = e.getBoundingClientRect();
return [e.type, r.x + scrollX, r.y + scrollY, r.width, r.height, e.checked || false, e.value] }))"""



def png(path):
    """Width, height, bytes per pixel and rows of an 8-bit PNG."""
    d = open(path, "rb").read()
    at, data = 8, b""
    while at < len(d):
        n, kind = struct.unpack(">I4s", d[at:at + 8])
        body = d[at + 8:at + 8 + n]
        if kind == b"IHDR":
            w, h, depth, color, _, _, laced = struct.unpack(">IIBBBBB", body)
            assert depth == 8 and color in (2, 6) and not laced, "a PNG of another kind"
        data += body if kind == b"IDAT" else b""
        at += 12 + n
    data, bpp = zlib.decompress(data), {2: 3, 6: 4}[color]
    rows, last, at = [], bytearray(w * bpp), 0
    for _ in range(h):
        f, row = data[at], bytearray(data[at + 1:at + 1 + w * bpp])
        at += 1 + w * bpp
        for i in range(len(row)):
            a = row[i - bpp] if i >= bpp else 0
            b = last[i]
            c = last[i - bpp] if i >= bpp else 0
            if f == 4:
                p = a + b - c
                x = min((abs(p - a), 0, a), (abs(p - b), 1, b), (abs(p - c), 2, c))[2]
            else:
                x = (0, a, b, (a + b) // 2)[f]
            row[i] = (row[i] + x) & 255
        rows.append(row)
        last = row
    return w, h, bpp, rows


def looks(kind, box, picture, page_width):
    """What a control's picture says of it: chosen or not, for a list whether it has an arrow."""
    w, h, bpp, rows = picture
    k = w / page_width
    x, y, bw, bh = (v * k for v in box)

    def part(x0, y0, x1, y1):
        return [tuple(rows[j][i * bpp:i * bpp + 3]) for j in range(max(0, int(y0)), min(h, int(y1))) for i in range(max(0, int(x0)), min(w, int(x1)))]

    if kind in ("checkbox", "radio"):
        inside = part(x + bw * 0.2, y + bh * 0.2, x + bw * 0.8, y + bh * 0.8)
        return sum(max(p) - min(p) > 60 for p in inside) * 5 > len(inside)
    if kind == "select-one":
        end = part(x + bw - 20 * k, y + 3 * k, x + bw - 2 * k, y + bh - 3 * k)
        paper = max(set(end), key=end.count) if end else 0
        return any(max(abs(a - b) for a, b in zip(p, paper)) > 60 for p in end)
    return None


def same(mine, theirs, leaf):
    """zbrowse leaves out of a box's text what it lists as elements of their own."""
    mine, theirs = mine.lower(), theirs.lower()
    if leaf:
        return mine == theirs
    rest = iter(theirs)
    return all(c in rest for c in mine)


# A tab of its own, in front: one that is covered does not answer clicks.
tab = "compare-apps"
opened = False
failed = 0
for name, (app, steps) in CASES.items():
    if only and name not in only:
        continue
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(App, directory=os.path.join(apps, app, "dist")))
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{srv.server_port}/"
    if not opened:
        subprocess.run(["baton", "browser", "new", url, "--slot", tab], check=True, timeout=60)
        subprocess.run(["baton", "browser", "tab", tab], check=True, timeout=60)
        opened = True
    browser("open", url)
    width = browser("eval", "innerWidth")
    do = [x for s in steps for x in ("--do", s)]
    mine = json.loads(subprocess.run([zb, "tree", url, "--scripts", "--json", "--max", "500", "--width", width, *do], capture_output=True, timeout=60).stdout)
    subprocess.run([zb, "shot", url, "--scripts", "--width", width, *do, "-o", os.path.join(out, name + "-zbrowse.png")], capture_output=True, timeout=60)
    time.sleep(0.6)
    for s in steps:
        verb, rest = s.split(" ", 1)
        browser(verb, rest)
        time.sleep(0.25)
    time.sleep(0.6)
    nodes = [n for n in mine["nodes"] if "page_text" in n and n.get("page_selector")]
    theirs = json.loads(browser("eval", ASK % json.dumps([n["page_selector"] for n in nodes])))
    if isinstance(theirs, str):
        theirs = json.loads(theirs)
    browser("screenshot", "-o", os.path.join(out, name + "-browser.png"))
    wrong, off = [], []
    deeper = {id(a) for a, b in zip(mine["nodes"], mine["nodes"][1:]) if b["depth"] > a["depth"]}
    for n, t in zip(nodes, theirs):
        text = re.sub(r"\s+", "", n["page_text"])
        if t is not None and t[5]:
            continue
        if t is None:
            wrong.append(f"{n['page_selector']} is only in zbrowse")
        elif not text.endswith("…") and not same(text, t[0], id(n) not in deeper):
            wrong.append(f"{n['page_selector']}: {text!r}, in the browser {t[0]!r}")
        else:
            off.append(max(abs(a - b) for a, b in zip(n["box"], t[1:])))
    # The controls, in the order of the page.
    pictures = [png(os.path.join(out, f"{name}-{w}.png")) for w in ("zbrowse", "browser")]
    controls = json.loads(browser("eval", CONTROLS))
    if isinstance(controls, str):
        controls = json.loads(controls)
    own = [n for n in mine["nodes"] if n["page_role"] in ("field", "select")]
    if len(own) != len(controls):
        wrong.append(f"{len(own)} controls, in the browser {len(controls)}")
    for n, c in zip(own, controls):
        what = n["page_selector"]
        kind, box, checked, value = c[0], c[1:5], c[5], c[6]
        apart = max(abs(a - b) for a, b in zip(n["box"], box))
        off.append(apart)
        if max(abs(a - b) for a, b in zip(n["box"][2:], box[2:])) > (3 if kind in ("checkbox", "radio") else 12):
            wrong.append(f"{what}: {n['box'][2:]} in size, in the browser {box[2:]}")
        if kind in ("text", "search", "email", "number", "textarea") and value and n.get("page_text", "") != value:
            wrong.append(f"{what}: {n.get('page_text')!r}, in the browser {value!r}")
        seen = [looks(kind, n["box"], pictures[0], int(width)), looks(kind, box, pictures[1], int(width))]
        if seen[0] != seen[1] or kind in ("checkbox", "radio") and seen[0] != checked:
            wrong.append(f"{what}: {kind} drawn {seen[0]}, in the browser {seen[1]}, and is {checked}")
    said = [c["page_text"] for c in mine.get("console", [])]
    failed += bool(wrong or said)
    print(f"{name:18} {len(nodes):3} elements, {len(controls)} controls, {len(wrong)} differ, boxes off by {statistics.median(off) if off else 0:.0f} px (median), {max(off, default=0):.0f} px (most)", flush=True)
    for w in wrong + said:
        print("   ", w)
    srv.shutdown()
if opened:
    subprocess.run(["baton", "browser", "close", tab], capture_output=True, timeout=60)
sys.exit(1 if failed else 0)
