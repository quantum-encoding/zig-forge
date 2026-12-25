#!/usr/bin/env python3
"""differential.py GNUMAKE ZMAKE [--count N] [--seed N]: random makefiles, both makes, same output?

Recipes only echo, touch and mkdir in a temporary directory. Makefiles whose output differs
only in the order of the words of a line are counted apart: GNU make lists intermediate files
in the order of its hash table."""
import argparse, concurrent.futures, difflib, os, random, subprocess, sys, tempfile, time

WORDS = ['a.c', 'b.c', 'c.h', 'd/x.c', 'foo', 'bar.o', '%', 'a%b', 'x', '1', '2', '10', '', ' ', 'a b', ' c  d ', './e', '../f', 'g/',
         '.hid', 'k.tar.gz', '$$', '#x', '\\#', 'a,b', 'a\\ b', '*.c', ':', '=']
VARS = ['A', 'B', 'C', 'D', 'E']
FILES = ['a.c', 'b.c', 'c.h', 'd/x.c', 'd/y.h', 'in']
TARGETS = ['t%d' % i for i in range(7)] + ['d/t8', 'm.o', 'n.o', 'd/x.o', 'a.y', 'b.z', 'p.q.r']
ONE = ['strip', 'words', 'firstword', 'lastword', 'dir', 'notdir', 'suffix', 'basename', 'sort', 'abspath', 'wildcard']
TWO = ['filter', 'filter-out', 'findstring', 'addprefix', 'addsuffix', 'join']
REFS = ['$(%s)', '${%s}', '$%s', '$(%s:.c=.o)', '$(%s:%%.c=%%.x)', '$(%s:a=)', '$(value %s)', '$(flavor %s)', '$(origin %s)', '$(%s:%%=<%%>)']
SPECIAL = ['.PHONY', '.SECONDARY', '.INTERMEDIATE', '.PRECIOUS', '.IGNORE', '.SILENT', '.DELETE_ON_ERROR', '.NOTINTERMEDIATE', '.SUFFIXES',
           '.SECONDEXPANSION']
FLAGS = ['-k', '-n', '-B', '-r', '-s', '-i', '-R', '-t', '-q', '--trace', '-e', '--warn-undefined-variables', 'A=cmd x', 'B:=$(A)', '-W', '-o']


class Gen:
    def __init__(self, seed):
        self.r = random.Random(seed)
        self.pick = self.r.choice

    def chance(self, p):
        return self.r.random() < p

    def ref(self):
        return self.pick(REFS) % self.pick(VARS)

    def text(self, d=0):
        out = ''
        for _ in range(self.r.randint(0, 3)):
            k = self.r.random()
            out += self.call(d + 1) if d < 4 and k < 0.45 else self.ref() if k < 0.7 else self.pick(WORDS)
            out += ' ' if self.chance(0.5) else ''
        return out

    def texts(self, d, low, high):
        return [self.text(d) for _ in range(self.r.randint(low, high))]

    def call(self, d):
        n = lambda: str(self.r.randint(1, 4))
        f = self.pick(ONE + TWO + ['subst', 'patsubst', 'word', 'wordlist', 'if', 'or', 'and', 'foreach', 'call', 'let', 'intcmp', 'eval', 'shell'])
        a = {
            'subst': lambda: self.texts(d, 3, 3), 'patsubst': lambda: self.texts(d, 3, 3),
            'word': lambda: [n()] + self.texts(d, 1, 1), 'wordlist': lambda: [n(), n()] + self.texts(d, 1, 1),
            'if': lambda: self.texts(d, 2, 3), 'or': lambda: self.texts(d, 1, 3), 'and': lambda: self.texts(d, 1, 3),
            'foreach': lambda: [self.pick(['i', 'A']), self.text(d), self.text(d) + '$i$j'],
            'let': lambda: [self.pick(['i', 'i j', 'A']), self.text(d), self.text(d) + '$i$j'],
            'call': lambda: [self.pick(['F', 'G', 'A', 'subst', 'none'])] + self.texts(d, 0, 3),
            'intcmp': lambda: [n(), n()] + self.texts(d, 0, 3),
            'eval': lambda: [self.pick(VARS) + self.pick([' := ', ' = ', ' += ']) + self.pick(['v', '$$(words x y)', 'p q'])],
            'shell': lambda: [self.pick(['echo s1 s2', 'printf "a\\nb\\n"', 'exit 2', 'echo $$A', ': '])],
        }.get(f, lambda: self.texts(d, 2, 2) if f in TWO else self.texts(d, 1, 1))()
        o, c = self.pick(['()', '()', '{}'])
        return '$' + o + f + self.pick([' ', '  ']) + ','.join(a) + c

    def assign(self):
        k, v = self.r.random(), self.pick(VARS)
        if k < 0.08:
            return 'define %s%s\n%s\n%s\nendef' % (v, self.pick(['', ' =', ' :=', ' +=']), self.text(), self.text())
        if k < 0.12:
            return self.pick(['undefine %s', 'export %s', 'unexport %s', 'override %s = o']) % v
        return self.pick(['', '', '', '', 'override ', 'export ', '  ']) + v + self.pick([' = ', ' := ', ' += ', ' ?= ', ' ::= ', ' :::= ', '=']) + self.text()

    def cond(self, d):
        if self.chance(0.7):
            h = self.pick(['ifeq (%s,%s)', 'ifneq (%s,%s)', 'ifeq "%s" \'%s\'']) % (self.ref(), self.pick(['', 'x', self.ref()]))
        else:
            h = self.pick(['ifdef ', 'ifndef ']) + self.pick(VARS)
        s = h + '\n' + self.stmt(d + 1) + '\n'
        if self.chance(0.5):
            s += self.pick(['else\n', 'else ifdef %s\n' % self.pick(VARS)]) + self.stmt(d + 1) + '\n'
        return s + 'endif'

    def stmt(self, d=0):
        k = self.r.random()
        if k < 0.6 or d > 2:
            return self.assign()
        return self.cond(d) if k < 0.75 else '$(info %d [%s])' % (self.r.randint(0, 99), self.text())

    def prereq(self):
        return self.pick(TARGETS[self.r.randint(0, 6):] + FILES + ['$(wildcard *.c)', '*.c', 'none' if self.chance(0.15) else 'in', './in'])

    def recipe(self):
        return '\n\t'.join(self.pick(['@', '', '-', '@-', '+@']) + self.pick([
            "echo '$@ | $< | $^ | $? | $* | $+ | $|'", "echo '$(@D) $(@F) $(<F) $(^D) $(*F)' '$(A)'", 'mkdir -p $(@D); touch $@', 'touch $@',
            'false' if self.chance(0.3) else ':', "echo '$(B)$(C)'", 'echo "$$A" \\\n\t  two', "echo '$(E)'", '']) for _ in range(self.r.randint(1, 2)))

    def rule(self):
        k = self.r.random()
        if k < 0.55:
            t = ' '.join(self.r.sample(TARGETS, self.pick([1, 1, 1, 2]))) + self.pick([':', ':', ':', ':', ':', ':', ':', '::', '&:'])
            t += ' ' + ' '.join(self.prereq() for _ in range(self.r.randint(0, 3))) + (' | ' + self.prereq() if self.chance(0.15) else '')
            if self.chance(0.2):
                return t
        elif k < 0.8:
            t = self.pick(['%.o', '%.o', 'd/%.o', '%.y', '%.z', '%.r', 't%', '%.y %.z', '%']) + ': '
            t += self.pick(['%.c', '%.h', '%.y', '%.z', '%.c in', 'd/%.c', '%.c | c.h', 'in', '%.q'])
        elif k < 0.86:
            t = self.pick(['m.o n.o', 't1 t2', 'a.y']) + ': ' + self.pick(['%.o', 't%', '%.y']) + ': ' + self.pick(['%.c', 'in', '%.h in'])
        elif k < 0.95:
            return self.pick(TARGETS + ['%.o', 't%']) + ': ' + self.pick(['A = tv $@', 'B += more', 'C := now', 'private A = p', 'export B = eb', 'override D = od'])
        else:
            return self.pick(SPECIAL) + ': ' + self.pick(['', self.pick(TARGETS), 't1 m.o', '%.o', '.c .y .z'])
        return t + self.pick(['\n\t', '\n\t', '\n\t', ' ; ']) + self.recipe()

    def makefile(self):
        out = ['F = <$1|$2|$0>', 'G = $(call F,$2,$1)$(words $1)'] + [self.stmt() for _ in range(self.r.randint(0, 8))]
        if self.chance(0.8):
            out += [self.rule() for _ in range(self.r.randint(1, 9))]
            if self.chance(0.3):
                out.insert(self.r.randint(0, len(out)), self.stmt())
        else:
            out.append('all: ;@:')
        if self.chance(0.1):
            out.append(self.pick(['vpath %.h d', 'VPATH = d', 'include in.mk', '-include none', 'vpath %.c d:.']))
        args = [x + 'in' * (x in ('-W', '-o')) for x in FLAGS if self.chance(0.05)]
        return '\n'.join(out) + '\n', args + self.r.sample(TARGETS, self.pick([0, 0, 0, 1, 2]))


def run(make, text, args):
    with tempfile.TemporaryDirectory() as top:
        os.makedirs(top + '/bin')
        os.makedirs(top + '/w/d')
        os.symlink(make, top + '/bin/make')
        w = top + '/w/'
        for i, f in enumerate(FILES + ['in.mk', 'Makefile']):
            with open(w + f, 'w') as h:
                h.write({'Makefile': text, 'in.mk': 'A += inc\n'}.get(f, 'x\n'))
            os.utime(w + f, (1600000000 + i, 1600000000 + i))
        out = []
        for _ in range(2):
            try:
                r = subprocess.run(['make'] + args, cwd=w, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=5,
                                   env={'PATH': top + '/bin:/usr/bin:/bin', 'LC_ALL': 'C', 'HOME': '/h', 'C': 'env C'})
                out.append((r.returncode, r.stdout.decode('latin-1').replace(top, '@')))
            except subprocess.TimeoutExpired:
                out.append((999, 'timeout'))
        return out + [(0, '\n'.join(sorted(os.path.relpath(os.path.join(d, f), w) for d, _, fs in os.walk(w) for f in fs)))]


def one(job):
    seed, gnu, zig, small = job
    text, args = Gen(seed).makefile()
    a, b = run(gnu, text, args), run(zig, text, args)
    if small and a != b and min(a[0][0], a[1][0]) >= 0 and unordered(a) != unordered(b):
        text, args = shrink(gnu, zig, text, args)
        a, b = run(gnu, text, args), run(zig, text, args)
    return seed, text, args, a, b


def shrink(gnu, zig, text, args):
    """Takes lines, arguments and words away as long as the two still differ."""
    def differ(lines, args):
        a, b = run(gnu, '\n'.join(lines) + '\n', args), run(zig, '\n'.join(lines) + '\n', args)
        return unordered(a) != unordered(b) and min(a[0][0], a[1][0]) >= 0

    lines = text.split('\n')[:-1]
    stop = time.time() + 20
    again = True
    while again and time.time() < stop:
        again = False
        for k in reversed(range(len(args))):
            if differ(lines, args[:k] + args[k + 1:]):
                args, again = args[:k] + args[k + 1:], True
        for k in reversed(range(len(lines))):
            if differ(lines[:k] + lines[k + 1:], args):
                lines, again = lines[:k] + lines[k + 1:], True
                continue
            if time.time() > stop:
                break
            words = lines[k].split(' ')
            for w in reversed(range(1, len(words))):
                less = lines[:k] + [' '.join(words[:w] + words[w + 1:])] + lines[k + 1:]
                if differ(less, args):
                    lines, words, again = less, words[:w] + words[w + 1:], True
    return '\n'.join(lines) + '\n', args


def unordered(runs):
    return [(code, [sorted(line.split()) for line in t.split('\n')]) for code, t in runs]


def main():
    p = argparse.ArgumentParser()
    p.add_argument('gnu')
    p.add_argument('zmake')
    p.add_argument('--count', type=int, default=2000)
    p.add_argument('--seed', type=int, default=0)
    p.add_argument('--show', type=int, default=5)
    p.add_argument('--shrink', action='store_true', help='make the makefiles that differ small, and show them')
    o = p.parse_args()
    jobs = [(o.seed + i, os.path.abspath(o.gnu), os.path.abspath(o.zmake), o.shrink) for i in range(o.count)]
    bad = order = ok = crashed = 0
    with concurrent.futures.ProcessPoolExecutor() as ex:
        for seed, text, args, a, b in ex.map(one, jobs, chunksize=8):
            ok += a[0][0] == 0
            if a == b:
                continue
            if min(a[0][0], a[1][0]) < 0:
                crashed += 1
                continue
            if unordered(a) == unordered(b):
                order += 1
                continue
            bad += 1
            if bad <= o.show:
                k = next(i for i in range(3) if a[i] != b[i])
                print('##### seed %d, make %s, %s: status %s and %s' % (seed, args, ('run 1', 'run 2', 'files')[k], a[k][0], b[k][0]))
                if o.shrink:
                    print(text)
                print('\n'.join(difflib.unified_diff(a[k][1].split('\n'), b[k][1].split('\n'), 'GNU make', 'zmake', lineterm='', n=1)))
    print('%d of %d makefiles differ, %d more in the order of words; GNU make crashed on %d others and succeeded on %d' % (bad, o.count, order, crashed, ok))
    sys.exit(bad > 0)


main()
