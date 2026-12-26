# Audit, 26 December 2026

By a Claude session that did not write version 2, against `49ec5694`, on Debian 12 (x86_64, Linux 6.1), with Zig 0.17.0 and the forge's patches. The same session wrote version 3. No person has reviewed it.

## Read

All of `src/` and the profiles. What was found went through all of it, so version 3 is written anew.

## Found in version 2, and mended

| What |
|---|
| Run by root, a profile with `drop_all` left the program all 41 capabilities. |
| Names that its table of system calls lacked were skipped with a warning. `ptrace`, `bpf`, `perf_event_open` and the loading of kernel modules were "blocked" in the profiles and allowed where the default is `allow`. |
| Limits, `network: none`, protected and writable paths, rules on arguments, network filters and audit settings were in the profiles, and nothing enforced them. The read-only shell could write. |
| The program could type commands into the terminal of the shell that had started it, and they ran (`TIOCSTI`). |
| `--bind` mounts were made on the host and stayed there. With `:ro`, what was mounted below stayed writable, and `:RO` was taken for writable. |
| Descriptors that zig-jail had inherited were open in the program. |
| The program saw all processes of the host, and outlived zig-jail. |
| Unknown options were ignored. A profile's name could lead out of the directory, and one in the current directory was taken when the one in `/etc` could not be read. |
| A profile with more than about 250 system calls ended zig-jail with a panic. |
| `technical-assistant` blocked `write`, so that no program could say anything under it. `node-safe` ended Node, `python-safe` ended whatever Python started. |

`io_uring`, which passes no filter, was allowed in three profiles. That was read, not tried.

## Run

| What | How much | Result |
|---|---|---|
| `tools/live.py`: tries to get past each promise, as a user and as root | 148 and 132 checks | all as expected |
| `zig build test` | 12 tests | pass; the filter is run by an interpreter of its own, for each rule |
| `tools/mutate.py` | 59 mutations | all noticed, `MUTATIONS.md` |
| The table of system calls against libseccomp's | 362 names | the same |
| 13 of the probes under bubblewrap 0.12 with a like setting | | zig-jail refuses what bubblewrap refuses, and also new user namespaces, rings, i386's calls, inherited descriptors and the first process's files |
| Python, Node, gcc, Go, git, make and shell tools under the shipped profiles | | run |

`zig-lens --strict` has no gating finding.

## Who uses it

`zig_ai` can run its agent's commands in it. `scripts/smoke/zig_jail.sh` runs the program.

## Not looked at

- The kernel: a fault in a call that a profile allows is a way out. The profiles allow many.
- Kernels other than 6.1, distributions that keep user namespaces from users, and containers around it.
- Whether each shipped profile needs all that it allows. `aegis-safe`, `joplin-safe`, `web-safe` and `harvester-safe` were tried with `echo`, `python3` or `cat`, not with the programs that they are for.
- Abstract sockets and services on localhost with the host's network: the program reaches them.
- Which programs keep a socket with a path below the home directory: the profiles hide the usual places, and any other is reached.
- Side channels, and the terminal's own reading of what the program prints.
