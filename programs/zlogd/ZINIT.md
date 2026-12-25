# Wiring zlogd into zinit

A plan, not something that exists: zinit (`zigix_dev/userspace/zinit`) is another session's work
and has not been changed. What zlogd offers below is implemented and tested on Linux.

## What the Zigix kernel has and lacks

Read from `zigix_dev/kernel` in this tree on 25 Dec 2026, not tried:

- `socket()` accepts `AF_INET` only (`kernel/net/socket_syscalls.zig`). `/dev/log` and zlogd's
  output socket need `AF_UNIX` datagram and stream sockets, `SO_PASSCRED` with
  `SCM_CREDENTIALS` on `recvmsg`, and `SO_PEERCRED`.
- There is no `/dev/kmsg`. The kernel's ring (`kernel/klog/ring.zig`) already holds level,
  subsystem, tick and fields; a device returning one record per `read` in the format of
  Documentation/ABI/testing/dev-kmsg is enough.
- There is no `/proc/sys/kernel/random/boot_id`. zinit can pass `--boot-id`.
- There is no `setresuid`, so zlogd cannot give up root by itself (it then refuses to run). zinit
  has `setgid` and `setuid`: it must change ids in the child before `execve`, and zlogd starts
  without root, which it accepts without `--user`.

## Step 1: service output over pipes (nothing new needed in the kernel)

1. zinit makes `/var/log/zlog`, mode 0750, owned by the log user (990:990 here), then a pipe for each service, and keeps both ends open itself, so a
   service can be restarted, and zlogd too, without losing what is in the pipe.
2. zinit starts zlogd before any service, after `setgid(990)` and `setuid(990)` in its child:

   ```
   /bin/zlogd --dir /var/log/zlog --socket none --kmsg none
              --boot-id <32 random hex digits, new each boot>
              --service zhttpd=10 --service zsshd=11 --ready-fd 9
   ```

   with the pipes' read ends as descriptors 10 and 11, and a pipe's write end as 9.
3. zinit waits until it reads a newline from descriptor 9 (or until zlogd exits: then it says so
   on the console and goes on without a log).
4. In each service's child, before `execve`: the pipe's write end onto descriptors 1 and 2, all
   other pipe ends closed.
5. zinit restarts zlogd if it exits, with a delay that grows. A service blocks when its pipe is
   full, so while zlogd stays down zinit must read the pipes itself or make them non-blocking.
6. At shutdown: stop the services, then SIGTERM to zlogd, wait for it (it syncs), unmount.

Entries from this path carry the unit's name but no pid.

## Step 2: with UNIX sockets

0. Binding `/dev/log` needs root, so by now the kernel needs `setresuid`, `setresgid` and
   `setgroups` too, and zlogd is started as root with `--user 990:990`.
1. `--socket /dev/log`, and `--output-socket /run/zlogd-output` in place of `--service`.
2. For each start of a service zinit connects to the output socket and writes
   `ZLOGD1 unit=NAME pid=PID\n`, then gives the connection to the service as descriptors 1
   and 2. The pid is known only after `fork`, so the parent writes the line and the child waits
   on a pipe until it has.
3. zlogd accepts registrations only from its own starting user or root, by `SO_PEERCRED`.
   Datagrams on `/dev/log` from the registered pid carry the unit's name as well; those from the
   service's children do not.

## Step 3: with /dev/kmsg

Leave out `--kmsg none`. zinit itself can then log through `/dev/kmsg` before zlogd runs.

## Checks for whoever does it

- `zlog -u zhttpd` shows what zhttpd printed; `zlog verify` reports 0 problems.
- `kill -9` of zlogd: zinit restarts it and no entry is missing.
- Cut the power during a flood and boot again: `zlog` works and the first note after "started"
  says whether something was cut off.
- `/proc/<zlogd>/status` shows no root ids (where Zigix has it).
