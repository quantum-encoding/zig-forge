#!/usr/bin/env python3
"""limits.py MAKE...: large and endless makefiles; time, memory and last line of each make."""
import os, resource, subprocess, sys, tempfile, time

n = 20000
CASES = {
    '20000 targets': 'all: ' + ' '.join('o%d' % i for i in range(n)) + '\n' + ''.join('o%d: s%d h%d ; @:\n' % (i, i, i % 50) for i in range(n))
    + ''.join('s%d: ;\n' % i for i in range(n)) + ''.join('h%d: ;\n' % i for i in range(50)),
    'chain of 200000 targets': ''.join('t%d: t%d\n' % (i, i + 1) for i in range(200000)) + 't200000: ; @echo end\n',
    'chain of 100000 variables': ''.join('v%d = $(v%d)\n' % (i, i + 1) for i in range(100000)) + 'x := $(v0)\nall:;@echo done\n',
    'value doubled 40 times': 'x := aaaaaaaaaaaaaaaa\n' + 'x := $(x)$(x)\n' * 40 + 'all:;@echo done\n',
    'function without end': 'f = $(call f,x)\nx := $(call f)\nall:;\n',
    'eval without end': 'f = $(eval $(f))\n$(f)\nall:;\n',
    'include of itself': 'include Makefile\n',
    '72 pattern rules in circles': 'all: x.p0\n' + ''.join('%%.p%d: %%.p%d ; @:\n' % (i, j) for i in range(9) for j in range(9) if i != j),
    '1000 words sorted 200 times': 'l := $(foreach i,%s,$i)\n' % ' '.join(str(i * 7919 % 100003) for i in range(1000)) + 'x := $(sort $(l))\n' * 200 + 'all:;@echo $(words $x)\n',
}


def limit():
    resource.setrlimit(resource.RLIMIT_AS, (6 << 30, 6 << 30))
    resource.setrlimit(resource.RLIMIT_CPU, (20, 20))


for name, text in CASES.items():
    print(name)
    for make in sys.argv[1:]:
        with tempfile.TemporaryDirectory() as d:
            with open(d + '/Makefile', 'w') as f:
                f.write(text)
            t = time.time()
            p = subprocess.Popen([os.path.abspath(make), '-r'], cwd=d, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, preexec_fn=limit)
            out = p.stdout.read().decode('latin-1').strip().split('\n')[-1]
            _, status, use = os.wait4(p.pid, 0)
            print('  %-8s %6.2f s %6d MiB  status %-4s %s' % (os.path.basename(make), time.time() - t, use.ru_maxrss / 1024,
                  os.waitstatus_to_exitcode(status), out[:110]))
