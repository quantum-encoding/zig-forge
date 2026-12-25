#!/usr/bin/env python3
"""Changes tokens of the seed files at random and asks zprotoc and protoc about each result.

    differential.py ZPROTOC PROTOC INCLUDE SEED_DIR [SECONDS] [RANDOM_SEED]

INCLUDE holds google/protobuf/*.proto. Both must accept or both refuse, and what they accept
must give the same descriptors. Differences are grouped by the message of whoever refused.
"""
import concurrent.futures, os, random, re, subprocess, sys, tempfile, time

zprotoc, protoc, include, seeds = sys.argv[1:5]
seconds = float(sys.argv[5]) if len(sys.argv) > 5 else 45
rng = random.Random(int(sys.argv[6]) if len(sys.argv) > 6 else 1)
TOKEN = re.compile(r'"(?:\\.|[^"\\\n])*"|//[^\n]*|[A-Za-z_]\w*|\d[\w.]*(?:[eE]-?\d+)?|\s+|.', re.S)
names = ["two.proto", "three.proto", "edition.proto"]
texts = {n: TOKEN.findall(open(os.path.join(seeds, n)).read()) for n in names}
POOL = """0 1 2 3 4 7 18999 19000 19999 20000 536870911 536870912 2147483647 2147483648 4294967295 4294967296
18446744073709551615 18446744073709551616 1.5 1e400 0x7f 017 08 inf nan - "" "x" "\\x" "\\u00e9" "\\ud800" "\\400" ; , . { } [ ] < > ( ) =
int32 sint64 string bytes float double bool fixed32 group map message enum oneof extend extensions reserved option
optional required repeated stream returns rpc max to true false packed default json_name deprecated lazy ctype CORD
Main Inner Kind Color Closed Note Shared .test.two.Main test.two Set allow_alias map_entry id name key value foo_bar fooBar foo__bar""".split()


SCALARS = "int32 int64 uint32 uint64 sint32 sint64 fixed32 fixed64 sfixed32 sfixed64 bool float double string bytes".split()
NUMBERS = "0 1 2 3 5 11 16 18999 19000 19999 20000 50001 536870911 536870912 2147483647 2147483648 4294967296 1.5 1e400 0x7f 017".split()
WORDS = {"optional", "required", "repeated", "group", "message", "enum", "oneof", "extend", "extensions", "reserved", "option",
         "stream", "returns", "rpc", "service", "map", "to", "max", "import", "public", "package", "syntax", "edition"}


def alike(t, real):
    """One token for another of its kind, so that the syntax mostly holds."""
    i = rng.choice(real)
    x = t[i] or "="
    if x in SCALARS:
        t[i] = rng.choice(SCALARS + ["Main", "Color", "Kind", "Closed", "Open"])
    elif x in ("optional", "required", "repeated"):
        t[i] = rng.choice(("optional", "required", "repeated", ""))
    elif x[0].isdigit():
        t[i] = rng.choice(NUMBERS + ["-1"])
    elif x in ("true", "false"):
        t[i] = "false" if x == "true" else "true"
    elif x[0] == '"':
        t[i] = rng.choice([y for y in t if y[:1] == '"'] + ['""', '"\\n"'])
    elif x in WORDS or not (x[0].isalpha() or x[0] == "_"):
        return False
    else:
        t[i] = rng.choice([t[k] for k in real if (t[k][:1].isalpha() or t[k][:1] == "_") and t[k] not in WORDS] + ["foo_bar", "fooBar", "foo__bar", "FOO_BAR"])
    return True


def mutate(tokens):
    t = list(tokens)
    real = [i for i, x in enumerate(t) if not x.isspace() and not x.startswith("//")]
    if rng.random() < 0.8:
        left = rng.choice((1, 1, 2))
        while left > 0:
            left -= alike(t, real)
        return t
    for _ in range(rng.choice((1, 1, 1, 2, 3))):
        i, j = rng.choice(real), rng.choice(real)
        how = rng.randrange(7)
        if how == 0: t[i] = ""
        elif how == 1: t[i] = t[j]
        elif how == 2: t[i] = rng.choice(POOL)
        elif how == 3: t[i], t[j] = t[j], t[i]
        elif how == 4: t[i] += " " + rng.choice(POOL)
        elif how == 5: t[i] += " " + t[j]
        else:  # a statement again, somewhere else
            text = "".join(t).split("\n")
            a, b = rng.randrange(len(text)), rng.randrange(len(text))
            text.insert(b, text[a])
            return TOKEN.findall("\n".join(text))
    return t


def run(tool, root, name, out):
    p = subprocess.run([tool, f"-I{root}", f"-I{seeds}", f"-I{include}", f"--descriptor_set_out={out}", name],
                       capture_output=True, text=True, errors="replace", timeout=20)
    return p.returncode, p.stderr.strip()


def one(job):
    name, text = job
    with tempfile.TemporaryDirectory() as t:
        with open(os.path.join(t, name), "w") as f:
            f.write(text)
        z, p = os.path.join(t, "z"), os.path.join(t, "p")
        (za, ze), (pa, pe) = run(zprotoc, t, name, z), run(protoc, t, name, p)
        if za not in (0, 1):
            return "CRASH", ze[:600]
        if za == 1 and pa == 0 and re.search(r"=\s*-\s*\{", text):
            return "both refuse", ""  # protoc drops the "-" of "= -{ ... }"
        if (za == 0) != (pa == 0):
            return ("only zprotoc refuses", ze) if za else ("only protoc refuses", "\n".join(l for l in pe.splitlines() if "warning" not in l))
        if za:
            return "both refuse", ""
        return ("same", "") if open(z, "rb").read() == open(p, "rb").read() else ("DIFFERENT", "")


count, groups, end = {}, {}, time.time() + seconds
with concurrent.futures.ThreadPoolExecutor(os.cpu_count()) as pool:
    while time.time() < end:
        jobs = [(n, "".join(mutate(texts[n]))) for n in (rng.choice(names) for _ in range(400))]
        for job, (what, why) in zip(jobs, pool.map(one, jobs)):
            count[what] = count.get(what, 0) + 1
            if what in ("same", "both refuse"):
                continue
            key = (what, re.sub(r'"[^"]*"|\d+|[\w.]+\.proto|test[\w.]*', "_", why.split("\n")[0])[:110])
            g = groups.setdefault(key, [0, why, job])
            g[0] += 1
keep = os.environ.get("KEEP")
for n, ((what, _), (times, why, job)) in enumerate(sorted(groups.items(), key=lambda g: -g[1][0])):
    seed = "".join(texts[job[0]]).split("\n")
    changed = [l for l in job[1].split("\n") if l not in seed][:3]
    print(f"{times:4} {what}: {why[:220]}\n     " + "\n     ".join(l[:200] for l in changed))
    if keep:
        os.makedirs(keep, exist_ok=True)
        open(os.path.join(keep, f"{n}-{job[0]}"), "w").write(job[1])
print(count)
sys.exit(1 if groups else 0)
