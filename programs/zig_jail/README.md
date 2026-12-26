# zig-jail

Runs a program on Linux (x86_64) with fewer rights: its own namespaces and root directory, limits, no capabilities, and a seccomp filter, all as a profile says.

```bash
zig build -Doptimize=ReleaseSafe
sudo mkdir -p /etc/zig-jail && sudo cp -r profiles /etc/zig-jail/

zig-jail --profile=minimal -- /bin/echo hello
zig-jail --profile=python-safe --bind=$PWD:/work:ro -- python3 /work/script.py
zig-jail --profile=compiler-safe --bind=$PWD:/work -- make -C /work
```

`--profile-dir=DIR` takes profiles from another directory. Nothing is searched beside it.

**Version 3 is incompatible with 2.** The program writes only where it is told it may, profiles with unknown keys are refused, and `./profiles` is not searched.

## What the program gets

| | |
|---|---|
| Files | The host's, read-only, with all that is mounted below. `/tmp`, `/var/tmp` and `/dev/shm` are its own and gone at the end; `/run` is empty; `/dev` has `null`, `full`, `random`, `urandom`, `tty`, `zero`. |
| Processes | Only its own. All end with the program, with zig-jail, or when the time is over. |
| Network | None, or the host's. |
| Capabilities | None, in no set, but for those that the profile keeps (as root only). Setuid programs give no rights. |
| Descriptors | 0, 1 and 2. |
| System calls | Those of the profile, x86_64 only: a call by i386's or x32's numbers ends the program. |

Refused in every profile: new namespaces, `io_uring` (what is asked for through a ring passes no filter), kernel keyrings, and the two terminal calls that would type into the shell outside. `clone3` answers ENOSYS, and the C libraries then use `clone`.

If any step fails, the program is not started. Exit codes: the program's own, 128 + its signal, 124 when its time is over, 125 when the jail could not be made, 127 when the program could not be run.

## Profiles

```json
{
  "profile_name": "example",
  "syscalls": { "default_action": "errno", "errno_value": 13, "allowed": ["read", "getrandom"], "blocked": ["ptrace"] },
  "capabilities": { "keep": [] },
  "namespaces": { "network": "none" },
  "filesystem": { "writable_paths": ["/srv/out"], "hidden_paths": ["~/.ssh"] },
  "limits": { "max_open_files": 256, "max_memory_mb": 512, "max_processes": 16, "max_cpu_time_sec": 60, "max_execution_time_sec": 120 }
}
```

`default_action` is `kill`, `errno` or `allow`; a call in `blocked` ends the program in each case. All but `profile_name` and `syscalls` may be left out: then there is no network, nothing to write to, no capability and no limit.

The shipped profiles hide keys and browsers' data in the home directory. Everything else that the user can read, the program can read too: add to `hidden_paths` what it must not.

That goes for sockets with a path too. The program can connect to every one that it can see and that the user may write to, without a network and on a read-only path: for that the kernel asks for rights on the socket and not for a writable mount. Whatever listens there, a key agent or a container daemon, then acts for the program outside the jail. `/run` and `/tmp` are the jail's own, and the profiles hide `~/.gnupg`, `~/.docker`, `~/.colima`, `~/.lima`, `~/.rd`, `~/.local/share/containers`, `~/.local/share/keyrings` and `~/.1password`. Sockets elsewhere must be added.

## Limits

| | As a user | As root |
|---|---|---|
| `max_memory_mb` | each process, and the temporary files together once more | everything together |
| `max_processes` | all processes and threads | the same |
| `max_cpu_time_sec` | each process: one that starts others gets more | the same |
| `max_execution_time_sec` | everything, by the clock | the same |
| `max_open_files` | each process | the same |

As a user, with a memory limit, the program gets no shared anonymous memory, no `memfd_create`, no System V shared memory and no `/dev/zero`, because the kernel's limit doesn't count those.

As root, the limits on memory and processes need cgroup v2 at `/sys/fs/cgroup`.

## What it doesn't do

- Protect the kernel from faults in the calls that a profile allows.
- Filter where the program connects to. With the host's network it also reaches services on localhost and abstract sockets.
- Clean the environment: variables with secrets are passed on.
- Limit what is written to paths that may be written to.
- Run setuid or with file capabilities: it refuses.

It needs Linux 5.14, and for use without root a system that lets users make user namespaces (some, such as Ubuntu 24.04, don't without a setting).

## Tests

`zig build test` runs the unit tests. `tools/live.py` tries to get out, as a user and as root. [AUDIT.md](AUDIT.md) says what was run, [MUTATIONS.md](MUTATIONS.md) what the tests notice.

MIT License. Copyright 2025 QUANTUM ENCODING LTD.
