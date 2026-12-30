#!/usr/bin/env python3
"""The applications of testdata/frameworks in zbrowse and in a real browser, after the same clicks.

usage: python3 -I tools/compare_apps.py ZBROWSE OUTDIR [case…]
The browser is the one `baton browser` drives, in a window. Every element zbrowse lists is looked up
there by its selector: its text must be the same, and its box is compared. Pictures of both go to
OUTDIR. The applications are served on a loopback port for the length of the run.
"""
import functools, http.server, json, os, re, statistics, subprocess, sys, threading, time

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
    r = subprocess.run(["baton", "browser", *a], capture_output=True, text=True, timeout=60)
    if r.returncode:
        raise RuntimeError(f"baton browser {a}: {r.stdout}{r.stderr}")
    return r.stdout.strip()


ASK = """JSON.stringify(%s.map(s => { let e; try { e = document.querySelector(s) } catch { } if (!e) return null;
const r = e.getBoundingClientRect(); return [(e.innerText || '').replace(/\\s+/g, ''), r.x + scrollX, r.y + scrollY, r.width, r.height] }))"""

def same(mine, theirs, leaf):
    """zbrowse leaves out of a box's text what it lists as elements of their own."""
    mine, theirs = mine.lower(), theirs.lower()
    if leaf:
        return mine == theirs
    rest = iter(theirs)
    return all(c in rest for c in mine)


failed = 0
for name, (app, steps) in CASES.items():
    if only and name not in only:
        continue
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(App, directory=os.path.join(apps, app, "dist")))
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{srv.server_port}/"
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
    nodes = [n for n in mine["nodes"] if "page_text" in n and n.get("page_selector") and not n["page_selector"].split()[-1].startswith(("input", "select", "textarea"))]
    theirs = json.loads(browser("eval", ASK % json.dumps([n["page_selector"] for n in nodes])))
    if isinstance(theirs, str):
        theirs = json.loads(theirs)
    browser("screenshot", "-o", os.path.join(out, name + "-browser.png"))
    wrong, off = [], []
    deeper = {id(a) for a, b in zip(mine["nodes"], mine["nodes"][1:]) if b["depth"] > a["depth"]}
    for n, t in zip(nodes, theirs):
        text = re.sub(r"\s+", "", n["page_text"])
        if t is None:
            wrong.append(f"{n['page_selector']} is only in zbrowse")
        elif not text.endswith("…") and not same(text, t[0], id(n) not in deeper):
            wrong.append(f"{n['page_selector']}: {text!r}, in the browser {t[0]!r}")
        else:
            off.append(max(abs(a - b) for a, b in zip(n["box"], t[1:])))
    said = [c["page_text"] for c in mine.get("console", [])]
    failed += bool(wrong or said)
    print(f"{name:18} {len(nodes):3} elements, {len(wrong)} differ, boxes off by {statistics.median(off) if off else 0:.0f} px (median), {max(off, default=0):.0f} px (most)", flush=True)
    for w in wrong + said:
        print("   ", w)
    srv.shutdown()
sys.exit(1 if failed else 0)
