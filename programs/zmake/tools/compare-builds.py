#!/usr/bin/env python3
"""Builds real projects with GNU make and with zmake and compares what the two do.

  compare-builds.py --gnu MAKE --zmake ZMAKE --sources DIR --work DIR [--shell SH] [project...]

DIR of --sources holds the release archives named below (URL and SHA-256 are checked).
Each project is unpacked twice. Compared are, in this order:
  dry     the output of `make -n` in a fresh tree
  build   output, status and the files made by a build (with -j1, or -jN for big ones,
          whose output is then compared as a sorted list of lines)
  again   the output of a second run, which should have nothing to do
  touched the output of `make -n` after one source file changed
"""
import argparse, concurrent.futures, difflib, hashlib, os, re, shutil, subprocess, sys, tempfile

P = {
    'lua': dict(file='lua-5.4.7.tar.gz', url='https://www.lua.org/ftp/lua-5.4.7.tar.gz',
                sha='9fbf5e28ef86c69858f6d3d34eccc32e911c1a28b4120ff3e84aaa70cfbf1e30',
                args=['linux'], touch='src/lobject.h'),
    'zlib': dict(file='zlib-1.3.1.tar.gz', url='https://zlib.net/fossils/zlib-1.3.1.tar.gz',
                 sha='9a93b2b7dfdac77ceba5a558a580e74667dd6fede4585b91eefb60f03b72df23',
                 setup='./configure', args=[], more=['test'], touch='deflate.h'),
    'bzip2': dict(file='bzip2-1.0.8.tar.gz', url='https://sourceware.org/pub/bzip2/bzip2-1.0.8.tar.gz',
                  sha='ab5a03176ee106d3f0fa90e381da478ddae405918153cca248e682cd0c4a2269',
                  # Without -g, which writes the path of the tree into the objects.
                  args=['CFLAGS=-O1 -D_FILE_OFFSET_BITS=64'], touch='blocksort.c'),
    'musl': dict(file='musl_1.2.5.orig.tar.gz', url='https://deb.debian.org/debian/pool/main/m/musl/musl_1.2.5.orig.tar.gz',
                 sha='a9a118bbe84d8764da0ea0d28b3ab3fae8477fc7e4085d90102b8596fc7c75e4',
                 setup='./configure --prefix=/usr/local/musl', args=[], jobs=4, touch='src/internal/libc.h'),
    'sqlite': dict(file='sqlite-autoconf-3470200.tar.gz', url='https://sqlite.org/2024/sqlite-autoconf-3470200.tar.gz',
                   sha='f1b2ee412c28d7472bc95ba996368d6f0cdcf00362affdadb27ed286c179540b',
                   setup='./configure CFLAGS=-O0', args=['V=1'], jobs=2, touch='shell.c'),
    'make': dict(file='make-4.4.1.tar.gz', url='https://ftp.gnu.org/gnu/make/make-4.4.1.tar.gz',
                 sha='dd16fb1d67bfab79a72f5e8390735c49e3e8e70b4945a15ab1f81ddb78658fb3',
                 setup='./configure CFLAGS=-O0', args=['V=1'], jobs=2, touch='src/job.h'),
    'redis': dict(file='redis-7.4.1.tar.gz', url='https://download.redis.io/releases/redis-7.4.1.tar.gz',
                  sha='bc34b878eb89421bbfca6fa78752343bf37af312a09eb0fae47c9575977dfaa2',
                  args=['V=1', 'MALLOC=libc', 'OPTIMIZATION=-O0', 'DEBUG=', 'DEBUG_FLAGS='], jobs=4, touch='src/server.h'),
    'git': dict(file='git-2.47.1.tar.xz', url='https://www.kernel.org/pub/software/scm/git/git-2.47.1.tar.xz',
                sha='f3d8f9bb23ae392374e91cd9d395970dabc5b9c5ee72f39884613cd84a6ed310',
                args=['V=1', 'NO_OPENSSL=1', 'NO_CURL=1', 'NO_EXPAT=1', 'NO_GETTEXT=1', 'NO_TCLTK=1', 'NO_PERL=1', 'NO_PYTHON=1', 'CFLAGS=-O0'],
                jobs=4, touch='builtin/log.c'),
    'busybox': dict(file='busybox-1.36.1.tar.bz2', url='https://busybox.net/downloads/busybox-1.36.1.tar.bz2',
                    sha='b8cc24c9574d809e7279c3be349795c5d5ceb6fdf19ca709f80cde50e47de314',
                    config=['allnoconfig'], args=['V=1'], jobs=4, touch='include/libbb.h'),
    'linux': dict(file='linux-6.12.6.tar.xz', url='https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.6.tar.xz',
                  sha='d450ab215de4e1f8bb85e0f4216760fa33fd024b4526b144f4ce0d9012b29c9e',
                  config=['tinyconfig'], args=['V=1'], jobs=4, touch='include/linux/mm.h', big=True),
}
ENV = dict(LC_ALL='C', HOME='/nonexistent', KBUILD_BUILD_TIMESTAMP='2025-01-01', KBUILD_BUILD_USER='u',
           KBUILD_BUILD_HOST='h', SOURCE_DATE_EPOCH='1735689600')


def sha(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for b in iter(lambda: f.read(1 << 20), b''):
            h.update(b)
    return h.hexdigest()


def products(root):
    out = {}
    for d, _, names in os.walk(root):
        for n in names:
            p = os.path.join(d, n)
            if os.path.isfile(p) and not os.path.islink(p):
                out[os.path.relpath(p, root)] = p
    return out


def without_debug(path, o):
    """Debug sections name the tree the object was compiled in."""
    fd, tmp = tempfile.mkstemp(dir=o.work)
    os.close(fd)
    try:
        subprocess.run(['objcopy', '-g', path, tmp], check=True, stderr=subprocess.DEVNULL)
        with open(tmp, 'rb') as f:
            return f.read()
    finally:
        os.unlink(tmp)


def project(name, o):
    c = P[name]
    archive = os.path.join(o.sources, c['file'])
    if not os.path.exists(archive):
        return name, ['missing: ' + c['url']]
    if sha(archive) != c['sha']:
        return name, ['WRONG CHECKSUM']
    trees, bad, facts = {}, [], []
    top = os.path.join(o.work, name)
    if os.path.exists(top):
        shutil.rmtree(top)
    for who, prog in (('gnu', o.gnu), ('zig', o.zmake)):
        # The names have one length, for messages that are broken into lines by width.
        base = os.path.join(top, who)
        os.makedirs(base + '/bin')
        os.makedirs(base + '/tmp')
        os.makedirs(base + '/src')
        shutil.copy(prog, base + '/bin/make')
        subprocess.run(['tar', 'xf', archive, '-C', base + '/src', '--strip-components=1'], check=True)
        trees[who] = base

    def run(who, args, timeout=o.timeout):
        base = trees[who]
        env = dict(ENV, PATH=base + '/bin:' + os.environ['PATH'], TMPDIR=base + '/tmp')
        if o.shell:
            args = args + ['SHELL=' + o.shell]
        try:
            r = subprocess.run(['make'] + args, cwd=base + '/src', env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               stdin=subprocess.DEVNULL, timeout=timeout)
            text, code = r.stdout, r.returncode
        except subprocess.TimeoutExpired as e:
            text, code = e.stdout or b'', 'timeout'
        t = text.decode('utf-8', 'replace').replace(base, '@')
        # Names of temporary files, of the job server and of processes.
        t = re.sub(r'/(cc|tmp\.|GMfifo|GmIn)[A-Za-z0-9]{4,}', r'/\1#', t)
        return t.split('\n'), code

    def both(step, args, ordered=True):
        with concurrent.futures.ThreadPoolExecutor(2) as ex:
            (a, x), (b, y) = ex.map(lambda w: run(w, args), ('gnu', 'zig'))
        for who, t in (('gnu', a), ('zig', b)):
            with open(os.path.join(top, step + '.' + who), 'w') as f:
                f.write('\n'.join(t))
        if not ordered:
            a, b = sorted(a), sorted(b)
        same = a == b and x == y
        facts.append('%s %d lines%s' % (step, len(a) - 1, '' if same else ' DIFFER'))
        if not same:
            d = list(difflib.unified_diff(a, b, 'gnu', 'zmake', lineterm='', n=0))
            bad.append('%s: status %s and %s, %d lines differ\n    ' % (step, x, y, len(d)) + '\n    '.join(s[:200] for s in d[:o.lines]))
        return x

    if 'setup' in c:
        for who in trees:
            env = dict(ENV, PATH=trees[who] + '/bin:' + os.environ['PATH'])
            subprocess.run(c['setup'], shell=True, cwd=trees[who] + '/src', env=env, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if 'config' in c:
        both('config', c['config'], ordered=False)
    jobs = c.get('jobs', 1)
    if not c.get('big'):
        both('dry', ['-n'] + c['args'])
    if both('build', ['-j%d' % jobs] + c['args'], ordered=jobs == 1) != 0:
        bad.append('build: GNU make fails too')
    a, b = products(trees['gnu'] + '/src'), products(trees['zig'] + '/src')
    if set(a) != set(b):
        bad.append('files: ' + ' '.join(sorted(set(a) ^ set(b))[:20]))
    diff = []
    for n in set(a) & set(b):
        x, y = open(a[n], 'rb').read(), open(b[n], 'rb').read()
        # They hold times.
        if n in ('config.log', 'configure.log', 'templates/boilerplates.made'):
            continue
        if x != y and x.replace(b'/gnu/', b'/zig/') != y and not (x[:4] == b'\x7fELF' and without_debug(a[n], o) == without_debug(b[n], o)):
            diff.append(n)
    facts.append('%d files' % len(a))
    if diff:
        bad.append('contents: %d: ' % len(diff) + ' '.join(sorted(diff)[:10]))
    if 'more' in c:
        both('more', c['more'])
    both('again', c['args'])
    for who in trees:
        os.utime(os.path.join(trees[who], 'src', c['touch']))
    both('touched', ['-n'] + c['args'])
    return name, [', '.join(facts)] + bad


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--gnu', required=True)
    p.add_argument('--zmake', required=True)
    p.add_argument('--sources', required=True)
    p.add_argument('--work', required=True)
    p.add_argument('--shell', help='SHELL for both makes')
    p.add_argument('--timeout', type=int, default=600)
    p.add_argument('--lines', type=int, default=12)
    p.add_argument('project', nargs='*')
    o = p.parse_args()
    for k in ('gnu', 'zmake', 'sources', 'work'):
        setattr(o, k, os.path.abspath(os.path.expanduser(getattr(o, k))))
    failed = 0
    with concurrent.futures.ThreadPoolExecutor(4) as ex:
        for f in concurrent.futures.as_completed([ex.submit(project, n, o) for n in (o.project or P)]):
            name, r = f.result()
            print('%s: %s' % (name, 'same' if len(r) == 1 and ' lines' in r[0] else 'DIFFERENT'))
            for x in r:
                print('  ' + x)
            failed += len(r) > 1
            sys.stdout.flush()
    sys.exit(1 if failed else 0)


main()
