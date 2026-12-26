# Mutations

Made by `tools/mutate.py`: each breaks one thing, and what is named fails.

| File | Broken | Noticed by |
|---|---|---|
| src/capabilities.zig | bounding set kept | live.py: CapBnd '000001ffffffffff' |
| src/capabilities.zig | other sets kept | live.py: those of the first process 'CapInh: 0 CapPrm: ffff CapEff: f |
| src/capabilities.zig | upper half kept | live.py: those of the first process 'CapInh: 0 CapPrm: 100000000 CapE |
| src/capabilities.zig | kept ones not raised | live.py: kept CapAmb '0000000000000000' |
| src/main.zig | no_new_privs | live.py: ends |
| src/main.zig | no filter | live.py: blocked 0 |
| src/main.zig | network of the host | live.py: namespaces ['net:[4026531840]'] |
| src/main.zig | processes of the host | live.py: processes (125, 'zig-jail: /tmp/root/proc: PERM\nzig-jail: S |
| src/main.zig | IPC of the host | live.py: namespaces ['ipc:[4026531839]'] |
| src/main.zig | first process readable | live.py: the first process 'mem: Read-only file system\nroot: ok\nenv |
| src/main.zig | jail outlives its parent | live.py: <Signals.SIGKILL: 9> runs False |
| src/main.zig | descriptors stay | live.py: inherited 'fd 3\nfd 500\nend\n' |
| src/main.zig | standard streams not filled | live.py: without standard streams 0 |
| src/main.zig | limit open_files | live.py: files '1024\n' |
| src/main.zig | limit cpu_time_sec | live.py: processor time (124, False) |
| src/main.zig | limit memory_mb | live.py: heap 'heap: ok\n' |
| src/main.zig | limit processes | live.py: processes '5000\n' |
| src/main.zig | limit can be raised | live.py: not raised 'raise: ok\n' |
| src/main.zig | group: processes | live.py: processes (137, '') |
| src/main.zig | group: memory | live.py: heap 'heap: ok\n' |
| src/main.zig | group: not joined | live.py: heap 'heap: ok\n' |
| src/main.zig | group: not removed | live.py: groups are gone {'zig-jail.1743764', 'zig-jail.1743756', 'zi |
| src/main.zig | time | live.py: ends |
| src/main.zig | /dev/zero with a data limit | live.py: zero small 'zero: ok\n' |
| src/main.zig | uncounted memory | live.py: shared small 'shared: ok\n' |
| src/main.zig | scratch size | live.py: scratch /tmp/f '1024\n' |
| src/main.zig | setuid | live.py: setuid (0, False) |
| src/main.zig | kept without root | live.py: kept without root (0, False) |
| src/main.zig | ./profiles searched | live.py: ./profiles 0 |
| src/main.zig | relative home | live.py: home None 0 |
| src/namespace.zig | root writable | live.py: write /home/agent/jail-x 'write: ok\n' |
| src/namespace.zig | only the top read-only | live.py: bind :ro below 'write: ok\n' |
| src/namespace.zig | host mounts: only the top read-only | live.py: writable mounts ['/boot/efi', '/dev/full', '/dev/null', '/de |
| src/namespace.zig | setuid files | live.py: nosuid everywhere ['/media', '/opt', '/srv', '/var', '/etc', |
| src/namespace.zig | bind :ro | live.py: bind :ro 'write: ok\n' |
| src/namespace.zig | mounts reach the host | live.py: write /home/agent/jail-x (125, 'zig-jail: pivot_root: INVAL\ |
| src/namespace.zig | /proc writable | live.py: writable mounts ['/dev/full', '/dev/null', '/dev/random', '/ |
| src/namespace.zig | host root still there | live.py: writable mounts ['/', '/boot/efi', '/dev', '/dev/full', '/de |
| src/namespace.zig | own root writable | live.py: write /jail-x 'write: ok\n' |
| src/namespace.zig | nothing hidden | live.py: hidden file 'read 6: secret\n' |
| src/namespace.zig | no /tmp of its own | live.py: write /tmp/x 'write: Read-only file system\n' |
| src/namespace.zig | any mode is writable | unit tests |
| src/seccomp.zig | other architectures | unit tests |
| src/seccomp.zig | x32 | unit tests |
| src/seccomp.zig | blocked allowed | unit tests |
| src/seccomp.zig | rings | unit tests |
| src/seccomp.zig | clone | unit tests |
| src/seccomp.zig | clone3 | unit tests |
| src/seccomp.zig | unshare | live.py: one user namespace 'userns: ok\n' |
| src/seccomp.zig | TIOCSTI | unit tests |
| src/seccomp.zig | keyrings | unit tests |
| src/seccomp.zig | default | unit tests |
| src/seccomp.zig | number not read again | unit tests |
| src/profile.zig | unknown names skipped | unit tests |
| src/profile.zig | rings may be allowed | unit tests |
| src/profile.zig | unknown keys | unit tests |
| src/profile.zig | allowed and blocked | unit tests |
| src/profile.zig | getrandom | unit tests |
| src/profile.zig | path as a name | unit tests |
