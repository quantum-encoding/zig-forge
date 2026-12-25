#!/usr/bin/env python3
"""record.py MAKE > tests/goldens.txt: what GNU make 4.4.1 answers to tests/cases.txt."""
import concurrent.futures, os, re, subprocess, sys, tempfile

here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def cases():
    with open(here + '/tests/cases.txt') as f:
        text = f.read()
    return [p.split('\n', 1) for p in re.split(r'^=== ', text, flags=re.M)[1:]]


def answer(make, script):
    with tempfile.TemporaryDirectory() as top:
        os.makedirs(top + '/bin')
        os.makedirs(top + '/w')
        os.symlink(os.path.abspath(make), top + '/bin/make')
        with open(top + '/s', 'w') as f:
            f.write(script)
        r = subprocess.run(['/bin/sh', '../s'], cwd=top + '/w', stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=30,
                           env={'PATH': top + '/bin:/usr/bin:/bin', 'LC_ALL': 'C', 'HOME': '/home/u', 'TMPDIR': top})
        return r.returncode, r.stdout.decode('latin-1').replace(top, '@')


def main():
    c = cases()
    with concurrent.futures.ThreadPoolExecutor(8) as ex:
        # Two runs: what differs between them is not an anchor.
        a, b = (list(ex.map(lambda x: answer(sys.argv[1], x[1]), c)) for _ in range(2))
    for (name, script), x, y in zip(c, a, b):
        if x != y:
            sys.exit('%s: two answers\n%s\n%s' % (name, x, y))
        if x[1] and not x[1].endswith('\n'):
            sys.exit(name + ': the output ends within a line')
        sys.stdout.write('=== %s %d\n%s--- stdout\n%s' % (name, x[0], script, x[1]))


main()
