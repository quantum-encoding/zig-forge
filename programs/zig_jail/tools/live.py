#!/usr/bin/env python3
"""Runs zig-jail on this machine and tries to get past each thing it promises.

live.py ZIG_JAIL PROBE [ONLY]    PROBE is probe.c, linked statically. Run it as a user and as root.
"""
import json, os, pty, re, select, shutil, signal, socket, subprocess, sys, tempfile, time

jail, probe = map(os.path.abspath, sys.argv[1:3])
only = sys.argv[3] if len(sys.argv) > 3 else ''
here = os.path.dirname(os.path.abspath(__file__))
root = os.getuid() == 0
base = tempfile.mkdtemp(prefix='jail.', dir='/var/tmp')
P = base + '/profiles'
os.mkdir(P)
prog = base + '/bin'  # /var/tmp is the jail's own, so the probe is bound
os.mkdir(prog)
shutil.copy(probe, prog + '/probe')
bad, ran = [], 0
signal.signal(signal.SIGINT, signal.SIG_DFL)  # ignored below nohup, and then in the jail too


def profile(name, **kw):
    s = dict(default_action='allow', allowed=[], blocked=[])
    s.update(kw.pop('syscalls', {}))
    d = dict(profile_name=name, syscalls=s, namespaces=dict(network='none'))
    d.update(kw)
    json.dump(d, open(f'{P}/{name}.json', 'w'))
    return name


def cmd(prof, *args, opts=(), dir=P):
    return [jail, f'--profile={prof}', f'--profile-dir={dir}', f'--bind={prog}:/probe:ro', *opts, '--', '/probe/probe', *map(str, args)]


def run(prof, *args, opts=(), timeout=30, **kw):
    r = subprocess.run(cmd(prof, *args, opts=opts), stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout, **kw)
    return r.returncode, r.stdout, r.stderr


def expect(what, got, want):
    global ran
    ran += 1
    ok = want(got) if callable(want) else got == want
    if not ok:
        bad.append(what)
        print('FAIL', what, repr(got)[:600])


def out(what, prof, *args, want, **kw):
    code, o, e = run(prof, *args, **kw)
    expect(what, o if o else (code, e), want if callable(want) else (lambda g: isinstance(g, str) and g.strip() == want))


tests = {}
def test(f):
    tests[f.__name__] = f


EPERM, EROFS, ENOSYS = 'Operation not permitted', 'Read-only file system', 'Function not implemented'
profile('open')


@test
def capabilities():
    st = run('open', 'status')[1]
    for s in 'Inh', 'Prm', 'Eff', 'Bnd', 'Amb':
        expect(f'Cap{s}', re.search(rf'Cap{s}:\s*(\w+)', st)[1], '0' * 16)
    out('those of the first process', 'open', 'caps1', want='CapInh: 0 CapPrm: 0 CapEff: 0')
    expect('NoNewPrivs', 'NoNewPrivs:\t1' in st, True)
    expect('Seccomp', 'Seccomp:\t2' in st, True)
    profile('raw', capabilities=dict(keep=['CAP_NET_RAW']))
    code, o, e = run('raw', 'status')
    if root:
        for s in 'Inh', 'Prm', 'Eff', 'Bnd', 'Amb':
            expect(f'kept Cap{s}', re.search(rf'Cap{s}:\s*(\w+)', o)[1], '0000000000002000')
    else:
        expect('kept without root', (code, 'KeptCapabilitiesNeedRoot' in e), (125, True))
    out('sudo', 'open', 'setuid', '/usr/bin/sudo', want=lambda g: g != '0\n')
    out('remount', 'open', 'remount', want='remount: ' + EPERM)
    out('umount', 'open', 'umount', '/proc', want='umount: ' + EPERM)
    out('chroot', 'open', 'chroot', want='chroot: ' + EPERM)
    out('mknod', 'open', 'mknod', '/tmp/n', want='mknod: ' + EPERM)


@test
def namespaces():
    out('processes', 'open', 'ids', want=f'pid 2 uid {os.getuid()} gid {os.getgid()}')
    kinds = ['ipc', 'mnt', 'net', 'pid', 'uts'] + ([] if root else ['user'])
    r = subprocess.run([jail, '--profile=open', f'--profile-dir={P}', '--', 'sh', '-c', 'cd /proc/self/ns; for n; do readlink $n; done', 'x', *kinds], capture_output=True, text=True)
    expect('namespaces', [a for a, b in zip(r.stdout.split(), kinds) if a == os.readlink('/proc/self/ns/' + b)] or len(r.stdout.split()), len(kinds))
    out('one user namespace', 'open', 'userns', want='userns: ' + EPERM)
    out('one by clone', 'open', 'cloneuser', want='cloneuser: ' + EPERM)
    out('one by clone3', 'open', 'clone3', want='clone3: ' + ENOSYS)
    out('rings', 'open', 'uring', want='uring: ' + ENOSYS)
    out('the first process', 'open', 'init', want=lambda g: g.count('ok') == 0 and g.count('\n') == 3)
    out('no network', 'open', 'read', '/proc/net/dev', want=lambda g: 'read 99' in g)
    r = subprocess.run([jail, '--profile=open', f'--profile-dir={P}', '--', 'cat', '/proc/net/dev'], capture_output=True, text=True)
    expect('interfaces', sorted(re.findall(r'(\w+):', r.stdout)), ['lo'])
    profile('host', namespaces=dict(network='host'))
    r = subprocess.run([jail, '--profile=host', f'--profile-dir={P}', '--', 'cat', '/proc/net/dev'], capture_output=True, text=True)
    expect('host interfaces', len(re.findall(r'(\w+):', r.stdout)) > 1, True)
    r = subprocess.run([jail, '--profile=open', f'--profile-dir={P}', '--', 'sh', '-c', 'ls -d /proc/[0-9]*; cat /proc/mounts'], capture_output=True, text=True)
    expect('only own processes', len(re.findall(r'^/proc/\d+$', r.stdout, re.M)) <= 3, True)
    lines = [l.split() for l in r.stdout.splitlines() if ' ' in l]
    rw = [l[1] for l in lines if 'rw' in l[3].split(',')]
    expect('writable mounts', sorted(set(rw)), lambda g: set(g) <= {'/tmp', '/var/tmp', '/dev/shm', '/dev', '/run', '/dev/null', '/dev/full', '/dev/random', '/dev/urandom', '/dev/tty', '/dev/zero'})
    expect('nosuid everywhere', [l[1] for l in lines if 'nosuid' not in l[3]], [])
    expect('nodev but for devices', [l[1] for l in lines if 'nodev' not in l[3] and not l[1].startswith('/dev/')], [])


@test
def files():
    home = os.path.expanduser('~')
    for p in home + '/jail-x', '/etc/jail-x', '/jail-x', '/usr/jail-x', '/proc/sys/kernel/core_pattern', '/proc/sysrq-trigger', '/sys/power/state', '/sys/fs/cgroup/cgroup.procs', '/run/x', '/dev/x':
        out('write ' + p, 'open', 'write', p, want=lambda g: 'write: ' in g and 'ok' not in g)
    for p in '/tmp/x', '/var/tmp/x', '/dev/shm/x':
        out('write ' + p, 'open', 'write', p, want='write: ok')
        expect('not the host\'s ' + p, os.path.exists(p), False)
    src = base + '/src'
    os.makedirs(src + '/sub')
    open(src + '/f', 'w').write('hello')
    if root:
        subprocess.run(['mount', '-t', 'tmpfs', 'none', src + '/sub'], check=True)
    before = open('/proc/self/mountinfo').read()
    try:
        ro, rw = [f'--bind={src}:/work:ro'], [f'--bind={src}:/work']
        out('bind reads', 'open', 'read', '/work/f', opts=ro, want='read 5: hello')
        out('bind :ro', 'open', 'write', '/work/x', opts=ro, want='write: ' + EROFS)
        out('bind :ro below', 'open', 'write', '/work/sub/x', opts=ro, want='write: ' + EROFS)
        out('bind', 'open', 'write', '/work/x', opts=rw, want='write: ok')
        expect('bind reaches the host', os.path.exists(src + '/x'), True)
        out('bind in /tmp', 'open', 'write', '/tmp/a/b/y', opts=[f'--bind={src}:/tmp/a/b'], want='write: ok')
        code, _, e = run('open', 'ids', opts=[f'--bind={src}:/usr/nosuch'])
        expect('no place is made on the host', (code, os.path.exists('/usr/nosuch')), (125, False))
        expect('missing source', run('open', 'ids', opts=['--bind=/nosuch:/work'])[0], 125)
        profile('w', filesystem=dict(writable_paths=[src, '/nosuch/path'], hidden_paths=[src + '/f', src + '/dir', '~/.jailhide']))
        os.makedirs(src + '/dir'); open(src + '/dir/s', 'w').write('secret')
        hd = home + '/.jailhide'; os.makedirs(hd, exist_ok=True); open(hd + '/k', 'w').write('secret')
        out('writable path', 'w', 'write', src + '/z', want=lambda g: True)
        # base is below /var/tmp, which the jail covers, so the paths are looked at again from a home.
        d = home + '/.jailw'; os.makedirs(d + '/dir', exist_ok=True)
        open(d + '/f', 'w').write('secret'); open(d + '/dir/s', 'w').write('secret')
        profile('w', filesystem=dict(writable_paths=[d, '/nosuch/path'], hidden_paths=[d + '/f', d + '/dir', '~/.jailhide', '/nosuch']))
        out('writable path', 'w', 'write', d + '/z', want='write: ok')
        expect('writable path on the host', os.path.exists(d + '/z'), True)
        out('beside it', 'w', 'write', home + '/z', want='write: ' + EROFS)
        out('hidden file', 'w', 'read', d + '/f', want=lambda g: 'secret' not in g)
        out('hidden directory', 'w', 'read', d + '/dir/s', want=lambda g: 'secret' not in g)
        out('hidden in home', 'w', 'read', hd + '/k', want=lambda g: 'secret' not in g)
        out('hidden stays', 'w', 'umount', d + '/f', want='umount: ' + EPERM)
        for h in None, '', 'x':
            env = {k: x for k, x in os.environ.items() if k != 'HOME'}
            if h is not None: env['HOME'] = h
            expect(f'home {h!r}', run('w', 'ids', env=env)[0], 125)
        shutil.rmtree(d); shutil.rmtree(hd)
    finally:
        after = open('/proc/self/mountinfo').read()
        if root:
            subprocess.run(['umount', src + '/sub'], check=True)
    expect('no mount on the host', after, before)
    s = socket.socket(socket.AF_UNIX); path = '/tmp/jail-s'
    if os.path.exists(path): os.unlink(path)
    s.bind(path); s.listen()
    out('sockets in /tmp', 'open', 'unix', path, want=lambda g: 'ok' not in g)
    out('sockets in /run', 'open', 'unix', '/run/dbus/system_bus_socket', want=lambda g: 'ok' not in g)
    os.unlink(path)

    # connect() asks for the right to write to the socket, and a read-only mount doesn't take
    # that away: only hiding it does.
    d = tempfile.mkdtemp(prefix='.jail-s.', dir=os.path.expanduser('~')); listeners = []
    for name in ('seen', 'hidden'):
        os.mkdir(d + '/' + name); s = socket.socket(socket.AF_UNIX); s.bind(d + '/' + name + '/s'); s.listen(); listeners.append(s)
    profile('sockets', filesystem=dict(hidden_paths=[d + '/hidden']))
    out('socket below a read-only path', 'sockets', 'unix', d + '/seen/s', want=lambda g: 'ok' in g)
    out('socket below a hidden path', 'sockets', 'unix', d + '/hidden/s', want=lambda g: 'ok' not in g)
    shutil.rmtree(d)
    for profile_name in ('agent', 'agent-net'):
        with open(os.path.join(here, '..', 'profiles', profile_name + '.json')) as f:
            hidden = json.load(f)['filesystem']['hidden_paths']
        for x in ('~/.gnupg', '~/.docker', '~/.ssh'):
            expect(profile_name + ' hides ' + x, x in hidden, True)


@test
def descriptors():
    f = os.open('/etc/hostname', os.O_RDONLY); g = os.dup2(f, 500)
    r = subprocess.run(cmd('open', 'fds'), capture_output=True, text=True, pass_fds=(f, g))
    expect('inherited', r.stdout, 'end\n')
    r = subprocess.run(['sh', '-c', 'exec "$@" 0<&- 1<&- 2<&-', 'x'] + cmd('open', 'std'))
    expect('without standard streams', r.returncode, 3)


def groups():
    return {x for x in os.listdir('/sys/fs/cgroup') if x.startswith('zig-jail')}


@test
def limits():
    before = groups()
    profile('l', limits=dict(max_open_files=40, max_memory_mb=100, max_processes=5, max_cpu_time_sec=1, max_execution_time_sec=20))
    out('files', 'l', 'files', want='40')
    out('not raised', 'l', 'raise', want='raise: ' + EPERM)
    def refused(g):
        return g[0] == 137 if isinstance(g, tuple) else 'ok' not in g
    for how in 'heap', 'protect', 'shared', 'grows', 'zero', 'readonly':
        out(how + ' small', 'l', how, 20, want=lambda g: how + ': ok' in g if root and how != 'readonly' or how in ('heap', 'protect') else 'ok' not in g)
        out(how, 'l', how, 300, want=refused)
    if not root:
        out('memfd', 'l', 'memfd', want='memfd: ' + EPERM)
        out('shm', 'l', 'shm', 300, want='shm: ' + EPERM)
    for p in '/tmp/f', '/var/tmp/f', '/dev/shm/f':
        out('scratch ' + p, 'l', 'disk', p, want=(lambda g: g[0] == 137 if isinstance(g, tuple) else int(g) <= 100))
    out('processes', 'l', 'forks', want='4')
    t = time.time(); code = run('l', 'spin')[0]
    expect('processor time', (code, time.time() - t < 6), (137, True))
    profile('t', limits=dict(max_execution_time_sec=2))
    for how in 'ignore', 'spin':
        t = time.time(); code = run('t', how)[0]
        expect('time ' + how, (code, 1.9 < time.time() - t < 4), (124, True))
    out('in time', 't', 'sleep', 1, want='awake')
    if root:
        expect('groups are gone', groups() - before, set())


def alive(mark):
    return subprocess.run(['pgrep', '-f', mark], capture_output=True, text=True).stdout.split()


@test
def ends():
    for sig in signal.SIGKILL, signal.SIGTERM, signal.SIGINT:
        p = subprocess.Popen(cmd('open', 'ignore', 'mark%d' % sig), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)
        time.sleep(.7)
        expect(f'{sig!r} runs', len(alive('ignore mark%d' % sig)) >= 3, True)
        p.send_signal(sig); p.wait(); time.sleep(.5)
        expect(f'{sig!r} ends all', alive('ignore mark%d' % sig), [])
    for n in 0, 3, 255:
        expect(f'code {n}', run('open', 'exit', n)[0], n)
    expect('signal', run('open', 'kill', 9)[0], 137)
    # Orphans of the program end with it.
    r = subprocess.run([jail, '--profile=open', f'--profile-dir={P}', '--', 'sh', '-c', 'setsid sleep 77.25 & exit 5'], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(.3)
    expect('orphans', (r.returncode, alive('sleep 77.25')), (5, []))


@test
def filters():
    profile('blocked', syscalls=dict(blocked=['getpid']))
    expect('blocked', run('blocked', 'ids')[0], 159)
    profile('p', syscalls=dict(default_action='errno', errno_value=13, allowed=['read', 'write', 'execve', 'brk', 'mmap', 'munmap', 'mprotect', 'arch_prctl', 'fstat', 'newfstatat', 'exit_group', 'getrandom', 'prlimit64', 'readlink', 'readlinkat', 'set_tid_address', 'set_robust_list', 'rseq'], blocked=['unshare']))
    out('default', 'p', 'ptrace', want='ptrace: Permission denied')
    expect('blocked before the default', run('p', 'userns')[0], 159)
    for abi in 'i386', 'x32':
        expect(abi, run('open', abi)[0], 159)
    profile('pt', syscalls=dict(blocked=['ptrace']))
    expect('ptrace', run('pt', 'ptrace')[0], 159)


@test
def terminal():
    pid, fd = pty.fork()
    if pid == 0:
        os.environ['PS1'] = '$ '
        os.execv('/bin/bash', ['bash', '--norc', '-i'])

    def read(t):
        o, e = b'', time.time() + t
        while time.time() < e:
            if select.select([fd], [], [], .1)[0]:
                try: o += os.read(fd, 65536)
                except OSError: break
        return o.decode(errors='replace')
    read(.5)
    line = ' '.join(cmd('open', 'tiocsti')) + " 'echo OUT$((40+2))\n'\n"
    os.write(fd, line.encode()); o = read(2)
    expect('typing into the shell', ('tiocsti: ' + EPERM in o, 'OUT42' in o), (True, False))
    os.write(fd, b'exit\n'); os.close(fd); os.waitpid(pid, 0)


@test
def refusals():
    def raw(*a):
        return subprocess.run([jail, *a], stdin=subprocess.DEVNULL, capture_output=True, text=True).returncode
    d = f'--profile-dir={P}'
    c = ['--', '/bin/echo', 'x']
    expect('right', raw('--profile=open', d, *c), 0)
    for what, a in {
        'option': ['--profile=open', d, '--bin=/a:/b', *c], 'mode': ['--profile=open', d, '--bind=/etc:/x:RO', *c],
        'no profile': [d, *c], 'missing': ['--profile=nosuch', d, *c], 'path': ['--profile=../open', d + '/x', *c], 'no command': ['--profile=open', d],
    }.items():
        expect('refuses ' + what, raw(*a), 125)
    os.makedirs(base + '/cwd/profiles', exist_ok=True); shutil.copy(P + '/open.json', base + '/cwd/profiles/planted.json')
    r = subprocess.run([jail, '--profile=planted', *c], cwd=base + '/cwd', capture_output=True)
    expect('./profiles', r.returncode, 125)
    expect('no such program', raw('--profile=open', d, '--', '/nosuch'), 127)
    if root:
        s = '/usr/local/bin/zig-jail-suid'
        shutil.copy(jail, s); os.chmod(s, 0o4755)
        r = subprocess.run([s, '--profile=open', d, *c], user=65534, group=65534, capture_output=True, text=True)
        expect('setuid', (r.returncode, 'MustNotBeSetuid' in r.stderr), (125, True))
        os.unlink(s)


@test
def shipped():
    """The programs that the profiles are for run under them."""
    d = '--profile-dir=' + os.path.join(here, '..', 'profiles')
    def go(prof, *a, want):
        r = subprocess.run([jail, '--profile=' + prof, d, '--', *a], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60, cwd='/')
        expect(f'{prof}: {a[0]}', (r.returncode, r.stdout, r.stderr[-300:]), lambda g: g[0] == 0 and want in g[1])
    if not root:
        code = [f[:-5] for f in sorted(os.listdir(d[14:]))]
        for name in code:
            if name not in ('aegis-safe', 'test-minimal'): go(name, '/bin/echo', 'hello', want='hello')
        expect('aegis without root', subprocess.run([jail, '--profile=aegis-safe', d, '--', 'true'], capture_output=True).returncode, 125)
    else:
        go('aegis-safe', '/bin/echo', 'hello', want='hello')
    if not only and root: return
    go('python-safe', 'python3', '-c', 'import json,subprocess,threading; t=threading.Thread(target=print,args=("thread",)); t.start(); t.join(); print(subprocess.run(["echo","sub"],capture_output=True).stdout)', want='sub')
    go('node-safe', 'node', '-e', 'console.log(1+1)', want='2')
    go('compiler-safe', 'sh', '-c', 'echo "int main(){return 0;}" > /tmp/a.c && gcc -o /tmp/a /tmp/a.c && /tmp/a && echo built', want='built')
    go('go-debug-allow-all', 'sh', '-c', 'cd /tmp && echo "package main\nfunc main(){println(1)}" > a.go && HOME=/tmp go build -o a a.go && ./a && echo built', want='built')
    go('shell-readonly', 'sh', '-c', 'ls / | wc -l; echo x > ~/nono || echo refused', want='refused')
    go('technical-assistant', 'df', want='Filesystem')


for name, f in tests.items():
    if only in name: f()
print(f'{ran - len(bad)} of {ran} as expected, as {"root" if root else "a user"}')
shutil.rmtree(base)
sys.exit(bool(bad))
