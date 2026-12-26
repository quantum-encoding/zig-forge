#!/usr/bin/env python3
"""Breaks one thing at a time and looks whether the tests notice.

mutate.py ZIG WORKDIR [-o MUTATIONS.md]    as a user who may sudo. live.py runs once at a time, for it shares the machine.
Each mutation names the part of live.py that must fail; "unit" is `zig build test`, which also runs before each.
"""
import concurrent.futures, json, os, shutil, subprocess, sys

here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
zig, work = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
shutil.copytree(here, work, ignore=shutil.ignore_patterns('.zig-cache', 'zig-out'), dirs_exist_ok=True)
os.chdir(work)
subprocess.run(['cc', '-static', '-O1', '-o', 'probe', 'tools/probe.c'], check=True)


def made(where):
    """Builds the program and runs the unit tests in `where`. Gives what fails, or None."""
    b = subprocess.run([zig, 'build', '-Doptimize=ReleaseSafe'], cwd=where, capture_output=True, text=True)
    if b.returncode: return 'does not build: ' + b.stderr[-600:]
    if subprocess.run([zig, 'build', 'test'], cwd=where, capture_output=True).returncode: return 'unit tests'
    return None


def live(where, only):
    for sudo in [], ['sudo']:
        try: r = subprocess.run([*sudo, 'python3', 'tools/live.py', where + '/zig-out/bin/zig-jail', 'probe', only], capture_output=True, text=True, timeout=400)
        except subprocess.TimeoutExpired: return 'live.py: does not end'
        if r.returncode: return 'live.py: ' + next((l.split(' ', 1)[1][:60] for l in r.stdout.splitlines() if l.startswith('FAIL')), 'ends')
    return None


base = made('.') or live(work, '')
if base: sys.exit('the tests fail without a mutation: ' + base)
mutations = json.load(open('tools/mutations.json'))
places = []
for n, m in enumerate(mutations):
    text = open(m['file']).read()
    assert text.count(m['old']) == 1, m['what']
    d = f'{work}/m{n}'
    shutil.copytree(here, d, ignore=shutil.ignore_patterns('.zig-cache', 'zig-out'), dirs_exist_ok=True)
    open(f'{d}/{m["file"]}', 'w').write(text.replace(m['old'], m['new']))
    places.append(d)
with concurrent.futures.ThreadPoolExecutor(os.cpu_count() // 2 or 1) as pool:
    built = list(pool.map(made, places))
rows, missed = [], 0
for m, d, got in zip(mutations, places, built):
    got = got or (None if m['test'] == 'unit' else live(d, m['test']))
    if not got or got.startswith('does not build'): missed += 1
    print(m['file'], m['what'], '->', got or 'NOT CAUGHT', flush=True)
    rows.append((m['file'], m['what'], got or 'not caught'))
print(f'{len(rows) - missed} of {len(rows)} caught')
if '-o' in sys.argv:
    with open(os.path.join(here, sys.argv[sys.argv.index('-o') + 1]), 'w') as f:
        f.write('# Mutations\n\nMade by `tools/mutate.py`: each breaks one thing, and what is named fails.\n\n| File | Broken | Noticed by |\n|---|---|---|\n')
        for r in rows: f.write('| ' + ' | '.join(x.replace('|', '\\|') for x in r) + ' |\n')
sys.exit(bool(missed))
