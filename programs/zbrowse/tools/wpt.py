"""Copy the chosen web-platform-tests into testdata/wpt.

    python3 -I tools/wpt.py <checkout of web-platform-tests>

Folders are taken whole, so that nothing is chosen by whether it passes. Left out by name, as
testdata/wpt/README.md says: drafts (.tentative), tests a person must do (-manual), tests that need
HTTPS, tests compared by picture, crash tests, and tests for workers only."""
import os, re, shutil, sys

FOLDERS = """dom/abort dom/collections dom/events dom/lists dom/nodes dom/ranges dom/traversal
html/webappapis/animation-frames html/webappapis/microtask-queuing html/webappapis/scripting html/webappapis/timers
html/semantics/scripting-1 html/semantics/forms html/browsers/history html/interaction/focus html/dom/elements
url xhr fetch/api FileAPI custom-elements shadow-dom css/css-shadow resize-observer intersection-observer webmessaging""".split()
# What the tests load from elsewhere.
SHARED = "resources common interfaces".split()
LEFT_OUT = re.compile(r"\.tentative\.|/tentative/|-manual\.|\.https\.|/crashtests/|-ref\.|\.worker\.js$|/moveBefore/|\.h2\.|\.serviceworker\.|\.sharedworker\.")
TEXT = (".html", ".htm", ".js", ".mjs", ".json", ".css", ".txt", ".idl", ".xml", ".svg", ".xhtml", ".headers", ".asis")
SET_UP = '<script>self.GLOBAL = { isWindow() { return true }, isWorker() { return false }, isShadowRealm() { return false } }</script>'

root = os.path.abspath(sys.argv[1])
out = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "testdata", "wpt")


def read(p):
    with open(os.path.join(root, p), encoding="utf-8", errors="replace") as f:
        return f.read()


def write(p, text):
    p = os.path.join(out, p)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as f:
        f.write(text)


def page(p):
    """The page web-platform-tests' server makes for a script test. None: it is not for windows."""
    meta = re.findall(r"^// META: (\w+)=(.*)$", read(p), re.M)
    scope = [v for k, v in meta if k == "global"]
    if scope and "window" not in scope[0]:
        return None
    s = "<!doctype html>\n<meta charset=utf-8>\n" + "".join(f"<title>{v}</title>\n" for k, v in meta if k == "title")
    s += "".join(f'<meta name="variant" content="{v}">\n' for k, v in meta if k == "variant")
    s += "".join('<meta name="timeout" content="long">\n' for k, v in meta if (k, v) == ("timeout", "long"))
    s += SET_UP + '\n<script src="/resources/testharness.js"></script>\n<script src="/resources/testharnessreport.js"></script>\n'
    s += "".join(f'<script src="{v}"></script>\n' for k, v in meta if k == "script")
    return s + f'<div id=log></div>\n<script src="/{p}"></script>\n'


def is_help(p):
    return re.search(r"/(resources|support|tools)/", "/" + p) is not None


def copy(p):
    os.makedirs(os.path.dirname(os.path.join(out, p)), exist_ok=True)
    shutil.copyfile(os.path.join(root, p), os.path.join(out, p))


tests = 0
for folder in FOLDERS + SHARED:
    for d, _, names in os.walk(os.path.join(root, folder)):
        for n in sorted(names):
            p = os.path.relpath(os.path.join(d, n), root)
            if LEFT_OUT.search("/" + p) or not n.endswith(TEXT) or os.path.islink(os.path.join(d, n)):
                continue
            if folder in SHARED:
                if re.search(r"/(test|webidl2|chromium|sriharness)/", "/" + p) and not p.endswith("webidl2/lib/webidl2.js"):
                    continue
            elif re.search(r"\.(any|window)\.js$", n):
                made = page(p)
                if made is None:
                    continue
                write(re.sub(r"\.js$", ".html", p), made)
                tests += 1
            elif re.search(r"\.(any|window)\.html$", n):
                continue
            elif n.endswith((".html", ".htm")) and not is_help(p) and "testharness.js" in read(p):
                tests += 1
            copy(p)
# What they name that lies elsewhere.
todo = [os.path.relpath(os.path.join(d, n), out) for d, _, names in os.walk(out) for n in names]
while todo:
    p = todo.pop()
    if not p.endswith((".html", ".htm", ".js", ".mjs", ".css", ".svg")):
        continue
    with open(os.path.join(out, p), encoding="utf-8", errors="replace") as f:
        text = f.read()
    for x in re.findall(r"""(?:src|href|data)\s*=\s*["']?([^"'\s>?#]+)|META: script=(\S+)|(?:from|import|import\(|fetch\(|url\()\s*["']([^"'\s?#]+)["']""", text):
        x = next(y for y in x if y)
        if ":" in x or "{{" in x or x.startswith("//"):
            continue
        q = os.path.normpath(x.lstrip("/") if x.startswith("/") else os.path.join(os.path.dirname(p), x))
        full = os.path.join(root, q)
        if q.startswith("..") or q.endswith(".py") or not os.path.isfile(full) or os.path.exists(os.path.join(out, q)) or os.path.getsize(full) > 300_000 or os.path.isfile(full + ".py"):
            continue
        copy(q)
        todo.append(q)
# Another name the tests' server gives this file.
shutil.move(os.path.join(out, "resources/webidl2/lib/webidl2.js"), os.path.join(out, "resources/WebIDLParser.js"))
shutil.copyfile(os.path.join(root, "LICENSE.md"), os.path.join(out, "LICENSE.md"))
shutil.copyfile(os.path.join(os.path.dirname(os.path.abspath(__file__)), "testdriver-vendor.js"), os.path.join(out, "resources/testdriver-vendor.js"))
write("resources/testharnessreport.js", """// Tells the console how each test went, for tools/wpt.zig.
// Time is counted, not waited for, and a page's ends after a few seconds of it.
setup({ output: false, explicit_timeout: true });
setTimeout(timeout, document.querySelector('meta[name=timeout][content=long]') ? 40000 : 4000);
add_completion_callback(function (tests, status) {
  var pass = 0;
  tests.forEach(function (t) {
    if (t.status === 0) pass++;
    else console.log("WPT-FAIL " + ["PASS", "FAIL", "TIMEOUT", "NOTRUN", "PRECONDITION"][t.status] + "\\t" + t.name + "\\t" + String(t.message).slice(0, 300));
  });
  console.log("WPT-DONE " + status.status + " " + pass + " " + tests.length + " " + (status.message || ""));
});
""")
print(tests, "tests")
