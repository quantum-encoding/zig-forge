# Guardian Shield v9: what it enforces

A BPF-LSM layer that confines the process trees of AI coding agents and build tools.
This file is the authority on what is enforced, what proves it, and what is open.
`INSTALL.md` covers installing, loading and unloading. Every row below was checked against
the source and a running kernel on 2026-12-22; older documents under `../docs/` were not.

## Verified on

| Kernel | Escape suite | Bypass, supply-chain and attacker suites |
|---|---|---|
| 6.1.0 (Debian 12, x86_64, Secure Boot) | 89/89 | pass |
| 6.12.95 (Debian 12 backports, x86_64, Secure Boot) | 88/88, before the last vector was added | pass |
| 6.12.122 (Debian 13, x86_64, Secure Boot) | 88/88, before the last vector was added | pass |
| 7.0.0 (Ubuntu 26.04, x86_64, Secure Boot) | 89/89 | pass |
| 6.12.122 (Debian 13, arm64) | 90/90 | not run |
| 7.3.9 (Arch Linux, x86_64) | 90/90 | pass |

The four x86_64 Secure Boot rows used an object built from the headers of a 7.3.9 kernel, not one
built on each system. `/dev/mem` accounts for the 89 and 90: Secure Boot kernels refuse it to
everyone, so that vector is skipped there. Secure Boot puts these kernels in lockdown integrity mode, which does not affect the
shield. All four distributions have `bpf` in the active LSM list without a kernel parameter.
Ordinary agent work (npm, pip, git, gdb, bubblewrap, package installs) was tried on Ubuntu.

All runs were in disposable VMs with the distribution's own kernel and `bpf` in the active LSM
list. `tests/run_escape_suite.sh` was also run against the previous release, with its tag table
shrunk to 512 entries so that one vector could fill it. Of the 60 vectors the suite had then, 18
behaved as intended; the other 42 were escapes or false denials. The bypass, supply-chain and
attacker suites passed both before and after: they only cover files with short paths, in one mount
namespace, reached by the process they started with.

## How it decides

**Who.** `sched_process_exec` tags a process AGENT or TAINTED (build tool) when it starts a
listed launcher, and AGENT when it runs as an account in `agent_users`. The launcher is recognised by the executable's own name or the name it was
invoked as, so symlinked and script launchers count. The tag is inherited by fork, kept across
exec, and removed when the last thread exits. `comm` is never used for a decision.

**What.** The absolute path is rebuilt from the dentry, across mounts and regardless of chroot,
length or depth, then matched against a longest-prefix trie. A file reached through a mount
outside the host mount namespace is also matched by filesystem and path inside it, so a bind
mount cannot rename a guarded file. A path that cannot be walked to its root is refused.

**Lifting the tag.** A program in `exempt_exes` runs without the tag for as long as its own
image runs. The file must be root-owned, not writable by others, and reached through the host
mount namespace, and it must not be traced or started with `LD_*`/`GCONV_*` in its environment.
`{"path": …, "children": true}` extends the exemption to everything it starts while it runs as
real root, not as root of a user namespace. `trusted_exes`
never applies inside a confined tree.

## Audit

Line numbers are for `bpf/guardian_shield.bpf.c` unless a file is named. "Escape suite" is
`tests/run_escape_suite.sh`. All 26 programs in the object are loaded in every configuration;
the last column says which switch makes them deny.

| Protection | Hook | Test | Verdict | Switch (default) |
|---|---|---|---|---|
| Process tag by launcher name or account; exec, fork, exit | `gs_exec` :1253, `gs_fork` :1267, `gs_exit` :1317 | escape suite: process tag | enforced | `agent_exes`, `agent_users`, `build_exes` |
| No untagged child when the tag table is full | `gs_task_alloc` :1295 | escape suite | enforced | `max_tagged_processes` (65536) |
| Unlink, rmdir, mkdir, create, symlink | :1340 to :1366 | bypass suite, escape suite | enforced | `enforce_fs` (on) |
| Rename and hard link, including exchange and directories above a guarded path | `gs_path_link` :1372, `gs_path_rename` :1380 | bypass suite, escape suite | enforced | `enforce_fs`, `enforce_cred_read` (on) |
| chmod, chown, truncate | :1388, :1394, :1403 | escape suite | enforced | `enforce_fs` (on) |
| Open for write | `gs_file_open` :1488 | bypass suite, escape suite | enforced | `enforce_fs` (on) |
| Credential reads | `gs_file_open` :1488 | supply-chain suite, escape suite | enforced | `enforce_cred_read` (on) |
| `/dev/mem`, `/dev/kmem`, `/dev/port` | `gs_file_open` | escape suite (`/dev/mem`) | enforced | `enforce_mem` (on) |
| Raw block devices (agent trees) | `gs_file_open` | escape suite | enforced; loop devices are allowed | `enforce_mem` (on) |
| ptrace, `/proc/<pid>/mem`, `process_vm_*`, `/proc/<pid>/environ` outside the own tree | `gs_ptrace` :1514 | escape suite (attach, inspect) | enforced; build tools keep read-level access | `enforce_mem` (on) |
| Module and kexec loading, from file or memory | `gs_kernel_read_file` :1586, `gs_kernel_load_data` :1592 | escape suite | enforced | `enforce_mem` (on) |
| `bpf()` from a confined tree; from anyone untrusted under `hardening_mode` | `gs_bpf` :1603 | escape suite, attacker suite | enforced | `enforce_mem` (on) |
| The shield's own pins, loader, object, config, logs | loader `collectSelfPaths` :820 | escape suite | enforced | `self_protect` (on) |
| Signals to processes outside the own tree | `gs_task_kill` :1548 | escape suite | enforced when on | `enforce_signals` (off) |
| Capabilities | `gs_capable` :1619 | attacker suite (hardening) | **detect only** for agents | `enforce_priv` (off) |
| mount, move_mount | :1679, :1695 | attacker suite (hardening) | allowed for agents; guarded files stay guarded behind any mount (escape suite) | `enforce_priv` (off) |
| Connect to public addresses | `gs_socket_connect` :1836 | supply-chain suite | enforced when on; the template ships **detect only** | `enforce_egress` (template: off) |
| Datagrams, raw sends, TCP fast open | `gs_socket_sendmsg` :1844 | escape suite | as above | `enforce_egress` |
| Daemon sockets that act as root on request | `gs_unix_connect` :1742 | escape suite | enforced for listed stream sockets; `agents_only` spares build-tool trees | `privileged_sockets` (empty) |
| Reload and crash restart without a gap; detached agent processes keep their tag | loader `adoptTags` :1315 | escape suite | enforced | — |
| Enforcement verdict, tamper-evident log | loader `verifyPins` :1622, `evidence_log.zig` | `zig build test`, escape suite: status | in place | — |

### The "Gaps 1-8" of `guardian_shield_comprehensive_protection.md`

| Claimed gap | Verdict |
|---|---|
| 1. Direct syscalls bypass the library | Closed. The document's sample hooks a function that does not exist (`file_unlink`) and compares a bare file name. |
| 2. Kernel memory, process injection | Closed for confined trees. |
| 3. Kernel modules | Closed for confined trees, including compressed modules and loading from memory. No signature check. |
| 4. Network | Outbound: enforced or logged, see above. Listening sockets (`bind`): **not covered**. |
| 5. Privilege escalation | Setuid programs: **not covered**, but the tag survives them. Capabilities: detect only. |
| 6. Container escape | The document's `task_setns` hook does not exist. Private mount namespaces no longer hide guarded files. Entering namespaces is not blocked. |
| 7. Exfiltration volume tracking | **Not covered.** Credential reads and public destinations are the controls. |
| 8. Covert channels | **Not covered**, and not planned. |

### Files that were not live

`guardian_shield_lsm_filesystem.bpf.c`, `guardian_shield_lsm_memory.bpf.c` and
`build_and_deploy.sh` were leftovers: the first two held only comments, and the third tried to
build them. They have been removed. `bpf/guardian_shield.bpf.c` is the only BPF source.

## Open, by severity

1. **Work done by someone else.** The tag follows process trees. A service that runs commands on
   request (a user service manager, a terminal multiplexer, cron, an SSH server on the same
   host) runs them outside the tree. Only sockets listed in `privileged_sockets` are denied, and the
   list ships empty. Which services to deny depends on what the agents need. A client of such a
   service must not be exempt, or it carries the request past the block.
2. **Root inside an agent tree** can still ask the service manager to stop the shield, install
   packages, or reboot. Do not give agents passwordless sudo.
3. **An exempt program does whatever it is told with its own hands.** `git clean` deletes files
   in a guarded tree. Exempt as few programs as possible.
4. **Egress is log-only by default**, has no IPv6 allowlist, and does not stop data leaving
   through an allowed host or a local DNS resolver.
5. **Rename over a guarded file** is allowed when the zone does not list `rename`, because
   editors and compilers save that way. A zone that only blocks `unlink,rmdir` stops accidents,
   not a deliberate overwrite.
6. **A skipped check is an allowed operation.** The kernel does not run a BPF program that is
   already running on the same CPU. Checks run with preemption off (kernel 6.15 and later), which
   leaves only the entry and exit paths. Older kernels have the wider gap only when they run with
   full preemption; the Debian 12 and 13 cloud kernels are built for voluntary preemption. `skipped_checks` in the status file counts occurrences.
7. **Build-tool trees are not write-restricted.** They cannot read credentials or, with egress
   enforcement, reach unknown hosts, but they can write to shell startup files.
8. **Not hooked:** extended attributes, ACLs, timestamps, listening sockets, datagram and abstract unix
   sockets.
9. **Descriptors opened before a process was confined**, or passed to it, keep working.
10. **A stop and start** (not a reload) forgets agent processes that detached from their parents.
11. **Boot-time and offline attacks** are out of reach for anything loaded from user space.

## Requirements and build

Kernel 5.19 or later on x86_64 with `CONFIG_BPF_LSM`, `CONFIG_SECURITY_PATH`, BTF and `bpf` in the active
LSM list. On arm64 the hooks cannot attach on 6.1; 6.12 works. Only the kernels listed at the top
have been tested. Structure offsets are
relocated when the object is loaded; hooks that changed make the loader refuse to start.

```
zig build               # object, loader, bypass harness (Zig 0.16 or 0.17)
zig build test          # unit tests: event log, mount table
```

In a disposable VM, from an unprivileged account:

```
sudo GS_VM_TEST=1 tests/run_escape_suite.sh zig-out/bin
sudo GS_VM_TEST=1 tests/run_vm_suites.sh zig-out/bin
```

Measured cost in a 3-CPU arm64 VM: an `open`+`close` by a confined process took about 3.5 to 5 µs,
against about 1.2 µs without the shield. Other processes only pay for the tag lookup.

## Notes for whoever changes the BPF code

- `walk_and_match` and the exec helpers are global functions so that the verifier checks each
  once. Inlining them exceeds its complexity limits.
- A `bpf_loop` counter that starts from a constant is followed iteration by iteration. Start it
  from a value read from a map.
- The path buffers are per CPU. Use them only between `check_begin` and `check_end`.
- LSM links cannot be force-detached. They go away when their last reference does, which is why
  the loader keeps none after pinning and `--unpin` re-opens each link before dropping it.
