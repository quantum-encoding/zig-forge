"""Runs the same commands with zstd and with zzstd in directories of the same content, and
compares exit statuses, messages and what is there afterwards. ZSTD has to be built with
HAVE_LZMA=1 HAVE_ZLIB=0 HAVE_LZ4=0:
compare_cli.py ZSTD ZIG_OUT_BIN WORKDIR. WORKDIR has to be new."""
import concurrent.futures as cf, os, re, stat, subprocess, sys

ref, ours, work = (os.path.abspath(p) for p in sys.argv[1:4])
here = os.path.dirname(os.path.abspath(__file__))

# "zstd" stands for either program, "unzstd" and "zstdcat" for its other names.
CASES = r"""
zstd a
zstd a b
zstd -q a
zstd -qq nothere
zstd -v a 2>/dev/null
zstd a; zstd a
zstd a; zstd -f a
zstd a; zstd -q a
zstd a; echo y | zstd a
zstd a; echo n | zstd a
zstd -k a
zstd --rm a
zstd --rm a b
zstd --rm -c a > c
zstd --rm -k a
zstd a.zst.no
zstd nothere
zstd nothere a
zstd a nothere b
zstd d
zstd a d
zstd -r d
zstd -r d a
zstd -r empty
zstd -r d nothere
zstd lnk
zstd lnk a
zstd -f lnk
zstd -rf d
zstd dead
zstd -o out a
zstd -oout a
zstd -o
zstd -o -k a
zstd a -o out -f
zstd a b -o out
zstd -f a b -o out
echo y | zstd a b -o out
zstd -q a b -o out
zstd -c a b > out
zstd -cq a > out
zstd -vc a > out
zstd -o out -c a > std
zstd -c -o out a > std
zstd < a > out
zstd - < a > out
zstd -c - < a > out
zstd - a < b > out
zstd - -o out < a
zstd < /dev/null > out
zstd zero
zstd -1 a
zstd -19 a
zstd -20 a
zstd -22 --ultra a
zstd -99 a
zstd --fast a
zstd --fast=5 a
zstd --fast=0 a
zstd --fastx a
zstd --ultra --long=24 -20 a
zstd --long a
zstd --long=5x a
zstd --no-check a; zstd -lv a.zst 2>&1 | grep Check
zstd --check a; zstd -l a.zst | grep -c XXH64
zstd --no-content-size a; zstd -l a.zst | cut -c1-14
zstd --bogus a
zstd -y a
zstd -kf3q a
zstd -3kfv a 2>/dev/null
zstd --single-thread -T0 -B1M --threads=2 a
zstd -T4 a
zstd -- -dash
zstd -dash
zstd ./-dash
zstd --keep --quiet a
zstd --exclude-compressed a a.zip z.zst
zstd --output-dir-flat o a d/x
zstd --output-dir-flat=o a
zstd --output-dir-flat nodir a
zstd --output-dir-mirror m a d/x d/e/y
zstd -r --output-dir-mirror m d
zstd --output-dir-mirror m ../x
zstd --filelist names
zstd --filelist=names b
zstd --filelist nonames
zstd --stream-size=23893 < a > out
zstd --stream-size=5 < a > out
zstd --stream-size=99999 < a > out
zstd -D dict a
zstd -D dict a; zstd -d -D dict a.zst -o back
zstd -D trained small; zstd -l small.zst | cut -c1-7; zstd -d small.zst -o back
zstd -D trained small; zstd -d -D trained small.zst -o back
zstd -D trained --no-dictID small; zstd -d -D trained small.zst -o back
zstd -D nodict a
zstd -D d a
zstd -D dict dict
zstd -D dict --patch-from=b a
zstd --patch-from=b a b
zstd --patch-from=a a2 -o p; zstd -d --patch-from=a p -o back; test $(stat -c%s p) -lt 300; echo $?
zstd --patch-from a a2 -o p; zstd -d p -o back
ZSTD_CLEVEL=19 zstd a
ZSTD_CLEVEL=x zstd a
ZSTD_CLEVEL=-5 zstd a
zstd ro/a
zstd -o ro/x a
zstd -o /dev/null a
zstd -o nodir/x a
zstd -o d a
zstd -f a -o a
zstd -f a -o ./a
zstd x640
zstd fifo & cat a > fifo; wait $!
zstd -c a | cat > out
zstd -d z.zst
zstd -d z.zst y.zst
unzstd z.zst
unzstd -k z.zst
unzstd --rm z.zst
zstd -d --rm z.zst nothere.zst
zstd -d z
zstd -d a
zstd -d a a2
zstd -d x.unknown
zstd -d .zst
zstd -d nothere.zst
zstd -d d
zstd -d t.tzst
zstd -df a.zst z.zst
zstd -d z.zst; zstd -d z.zst
zstd -d z.zst; zstd -df z.zst
zstd -d z.zst -o out
zstd -d z.zst y.zst -o out
zstd -df z.zst y.zst -o out
zstd -df z.zst cut.zst y.zst -c > out
zstd -dc z.zst > out
zstd -dc z.zst y.zst > out
zstd -d < z.zst > out
zstd -d -c < z.zst > out
zstdcat z.zst > out
zstdcat z.zst a > out
zstdcat a > out
zstdcat nothere > out
zstdcat < z.zst > out
zstd -dcf a > out
zstd -dc a > out
zstd -dc --pass-through a > out
zstd -dcf --no-pass-through a > out
zstd -d --pass-through a.txt -o out
zstd -dcf three > out
zstd -dc three > out
zstd -t z.zst
zstd -t z.zst y.zst
zstd -tq z.zst
zstd -t a
zstd -t cut.zst
zstd -t bad.zst
zstd -t junk.zst
zstd -t nil.zst
zstd -t z.zst cut.zst y.zst
zstd -t < z.zst
zstd -t < cut.zst
zstd --test --rm z.zst
zstd -d cut.zst
zstd -d bad.zst
zstd -d --no-check bad.zst
zstd -d junk.zst
zstd -d nil.zst
zstd -d two.zst
zstd -d skip.zst
zstd -d w30.zst
zstd -d --long=30 w30.zst
zstd -d --memory=1024MB w30.zst
zstd -d -M1024 z.zst
zstd -d -M1G w30.zst
zstd -dD trained z.zst
zstd -d holes.zst; test $(stat -c%b holes) -lt 100; echo $?
zstd -d --no-sparse holes.zst; test $(stat -c%b holes) -lt 100; echo $?
zstd -dc --sparse holes.zst > out; cmp out holes0
zstd -l z.zst
zstd -l z.zst y.zst two.zst
zstd -l nosize.zst
zstd -l nosize.zst z.zst
zstd -lv z.zst
zstd -lv two.zst
zstd -lv nosize.zst
zstd -l skip.zst
zstd -lv skip.zst
zstd -lv dic.zst
zstd -l a
zstd -l nothere
zstd -l d
zstd -l
zstd -l < z.zst
zstd -l cut.zst
zstd -t x.xz
zstd -d x.xz
zstd -d mix.zst
zstd -d --rm x.xz
zstd -t xbad.xz
zstd -t xcut.xz
zstd -d x.txz
zstd -r --rm d
zstd -z a
zstd -d -z a
zstd -dz a
zstd -z -d z.zst
zstd -c a | zstd -d > out
zstd -c a | zstd -dc - > out
zstd -c a b | unzstd > out
zstd -kn a
zstd -d -o - z.zst > out
""".strip().splitlines()

# Where zzstd differs on purpose; the reasons are in README.md.
EXPECTED = {l.strip() for l in open(here + "/compare_cli.expected") if l.strip() and l[0] != "#"}

FIXTURE = r"""
seq 1 5000 > a; seq 5000 9000 > b; (cat a; echo end) > a2; printf ab > three
for i in x.unknown a.txt a.zip ./-dash x640; do cp a $i; done
head -c 300 a > small; seq 7000 7100 > dict; cp "$DICT" trained
mkdir -p d/e o m empty/also ro
cp a d/x; cp b d/e/y; cp a d/e/z; cp a ro/a; ln -s ../a d/link; ln -s a lnk; ln -s nowhere dead
mkfifo fifo; printf 'a\nb\n' > names; chmod 640 x640
"$REF" -q a -o z.zst; "$REF" -q b -o y.zst; "$REF" -q a -o t.tzst; "$REF" -q < a > nosize.zst
cat z.zst y.zst > two.zst
(printf '\120\052\115\030\003\000\000\000abc'; cat z.zst) > skip.zst
head -c 4000 z.zst > cut.zst
n=$(stat -c%s z.zst); (head -c $((n - 4)) z.zst; printf 'XYZ!') > bad.zst
(cat z.zst; echo junk) > junk.zst; : | cat > nil.zst
"$REF" -q -D trained small -o dic.zst
"$REF" -q --long=30 --ultra --no-content-size < a > w30.zst
(cat a; head -c 3000000 /dev/zero; cat b; head -c 200000 /dev/zero) > holes0; "$REF" -q holes0 -o holes.zst
xz -k -c a > x.xz; cp x.xz x.txz; cat z.zst x.xz y.zst > mix.zst; head -c 700 x.xz > xcut.xz
(head -c 500 x.xz; printf XXXX; tail -c +505 x.xz) > xbad.xz
touch -d '2020-02-03 04:05:06' a b d/x z.zst x.xz; chmod 555 ro
"""


def sh(cmd, cwd, env):
    # zig-lens-ignore: SHELL-CHILD the commands are the fixed ones above
    return subprocess.run(["bash", "-c", cmd], cwd=cwd, stdin=subprocess.DEVNULL, capture_output=True, timeout=60, env=env)


def fixture(d):
    os.mkdir(d)
    r = sh(FIXTURE, d, {"PATH": os.environ["PATH"], "REF": ref, "DICT": here + "/../vectors/dictionary/trained.dict"})
    assert r.returncode == 0, r.stderr


def state(d):
    out = {}
    for top, dirs, files in os.walk(d):
        for f in dirs + files:
            p = os.path.join(top, f)
            s = os.lstat(p)
            data = b""
            if stat.S_ISREG(s.st_mode):
                data = open(p, "rb").read()
                if data[:4] == b"\x28\xb5\x2f\xfd":
                    # Compressed data may differ, but not what it holds, nor the flags of
                    # its header besides the size of the size.
                    got = [subprocess.run([ref, "-dc", "--long=31", "-D", d + k, p], capture_output=True) for k in ("/trained", "/dict")]
                    data = [next((r.stdout for r in got if r.returncode == 0), None)] + [data[4] & 0b00000111]
            out[os.path.relpath(p, d)] = (oct(s.st_mode), data, int(s.st_mtime) if s.st_mtime < 1.7e9 else 0)
    return out


def clean(s, d):
    s = s.decode("latin1").replace("\r", "\n").replace(d, "DIR")
    s = re.sub(r" *[0-9.]+%", " #%", s)
    s = re.sub(r"\*\*\* Zstandard CLI .*\*\*\*", "VERSION", s)
    s = re.sub(r"Compress or decompress the INPUT.*", "USAGE", s, flags=re.S)
    s = re.sub(r"=> +[0-9.]+ +([KM]i)?B", "=> #", s)
    return "\n".join(l.rstrip() for l in s.split("\n") if l.strip())


def run(n, case):
    got = []
    for who in ("ref", "ours"):
        d = f"{work}/{n}.{who}"
        fixture(d)
        r = sh(case, d, {"PATH": f"{work}/bin.{who}:/usr/bin:/bin", "LC_ALL": "C"})
        got.append((r.returncode, clean(r.stderr, d), clean(r.stdout, d), state(d)))
    return got


os.mkdir(work)
os.mkdir(work + "/bin.ref")
os.mkdir(work + "/bin.ours")
for a in ("zstd", "unzstd", "zstdcat"):
    os.symlink(ref, f"{work}/bin.ref/{a}")
    os.symlink(f"{ours}/zzstd", f"{work}/bin.ours/{a}")
good = expected = 0
with cf.ThreadPoolExecutor(6) as pool:
    for case, (a, b) in zip(CASES, pool.map(run, range(len(CASES)), CASES)):
        diffs = [f"  {what}:\n    zstd  {x!r}\n    zzstd {y!r}" for what, x, y in zip(("status", "messages", "output"), a, b) if x != y]
        for f in sorted(set(a[3]) | set(b[3])):
            x, y = a[3].get(f), b[3].get(f)
            if x != y:
                same = "" if not (x and y) else "same mode, content, time: " + str([i == j for i, j in zip(x, y)])
                diffs.append(f"  file {f}: " + (same or f"only {'zstd' if x else 'zzstd'}"))
        if not diffs:
            good += 1
            if case in EXPECTED:
                print("no longer different:", case)
        elif case in EXPECTED:
            expected += 1
        else:
            print(case, *diffs, sep="\n")
print(f"{len(CASES)} commands: {good} the same, {expected} different as documented")
sys.exit(good + expected != len(CASES))
