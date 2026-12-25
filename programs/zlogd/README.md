# zlogd

`zlogd` is a system log service in pure Zig: a library for a crash-safe append-only log format,
a Linux daemon that stores syslog datagrams, kernel messages and services' output in it, and
`zlog`, which reads, follows and checks the log.

It has been run on x86_64 Linux only. It is meant for Zigix, where it has **not** been run: that
kernel has no UNIX sockets, `/dev/kmsg` or `setresuid` yet. [ZINIT.md](ZINIT.md) is the plan
for wiring it into zinit; none of it is done.

```sh
zig build -Doptimize=ReleaseSafe       # zlogd and zlog in zig-out/bin
zig build test                         # all tests, and the core compiled for freestanding targets
python3 -I tools/live_test.py zig-out/bin            # the programs, with logger(1) and glibc sending
zig build vm-init && python3 -I tools/vm_test.py zig-out/bin   # as root in a VM: /dev/kmsg, power cuts
python3 -I tools/fuzz_senders.py zig-out/bin         # hostile messages, against a second reading of the RFCs
python3 -I tools/fuzz_merge.py zig-out/bin           # the order in which zlog prints the two logs
python3 -I tools/fuzz_damage.py zig-out/bin          # damaged files; as root with `50 1 full`: a full disk
python3 -I tools/vm_test.py zig-out/bin reuse <kernel>          # process numbers used again, on a kernel with pidfds for senders
sudo unshare -pf --mount-proc python3 -I tools/root_test.py zig-out/bin   # started as root; process numbers used again
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig          # mutation tests (MUTATIONS.md)
```

## Running it

```sh
zlogd --dir /var/log/zlog --user 990:990 --output-socket /run/zlogd-output
zlog -p err --since 2h          # errors of the last two hours
zlog -u web -f                  # follow one service
zlog -b -1 -k                   # the kernel's messages of the previous boot
zlog -o json | jq .message
```

The log is two logs: the system's in the directory itself, and what ordinary users send in its
subdirectory `user` (see Limits). `zlog` reads both and prints them as one, oldest first.

`zlogd` run without arguments, or `zlog -h`, prints all options.

Started as root, zlogd needs `--user`. It creates the log directory, binds its sockets and opens
`/dev/kmsg`, then drops its groups and ids, checks that it cannot get them back, and sets
no-new-privileges. Everything after that, including reading what is in the log directory, is
done without root. It never hands an existing directory to another user: that is an error.

## Who said what

A log is only useful if it keeps what the system knows apart from what a sender claims.

| | set by | in JSON |
|---|---|---|
| pid, uid, gid | the kernel, for each datagram (`SCM_CREDENTIALS`) | top level |
| unit | init, when it registers a service's output | top level |
| source, time, boot | zlogd | top level |
| severity, facility | the sender, or the kernel for its own messages | top level |
| tag, pid, hostname, message id, time in the message | the sender | under `claimed` |
| message, structured data | the sender | `message`, `structured` |

- `SO_PEERCRED` tells who made a *connection*, so it is used for the output socket, where only
  root or zlogd's starting user may register a unit. Datagrams have no connection; for them the
  kernel attaches the credentials to each one.
- A unit's name goes when its process ends or the connection that named it closes.
- `zlog -u sshd` matches the unit only. Anyone can call itself `sshd`; `zlog -t sshd` finds those,
  and text output marks such names with `~`.
- Facility `kern` from a process becomes `user`. Records a process wrote to `/dev/kmsg` have
  the source `kmsg`, not `kernel`.
- A process with root or `CAP_SYS_ADMIN` can send any pid, and with `CAP_SETUID` any uid; the
  kernel allows it.
- A pid can be used again. Where the kernel attaches the sender's pidfd to a datagram and gives each
  process an inode of its own, a later process with a unit's old pid does not get its name; this was
  run on Linux 7.3.9. There a datagram with a descriptor attached never carries a unit. On older kernels, 6.1 among them, it can get it if zlogd has not yet seen the
  unit's process end.
- Fields are stored with their lengths, so a newline, a NUL or a complete forged entry in a
  message is just part of that message. In text output control characters, bytes that are not
  UTF-8 and characters that reorder text are escaped, so an entry is always one line. JSON output writes those characters as
  `\uXXXX`, numbers of 64 bits as strings, and text that is not UTF-8 as an array of its bytes.

## Limits

| | default |
|---|---|
| message | 32 KiB, then cut and flagged `truncated` |
| line of service output | 8 KiB, then continued in the next entry, flagged `partial` |
| entry | 48 KiB and 96 fields; more is left out, flagged `fields_dropped` |
| rate per sender | 500 units/s, 10000 at once; an entry costs 1 + 1 per KiB |
| the system's log: file, all files, count | 16 MiB, 256 MiB, 1024; the oldest go first |
| the users' log: all files | 64 MiB (`--user-size`), in files of at most an eighth of that |
| space in it per user | an eighth of it at once and per day (`--user-daily`) |
| output connections | 128, including `--service`; more wait |

A sender is a unit, or else a uid: all processes of one user share a bucket, root's daemons too
unless they are registered. The kernel has its own. What was dropped is counted in the log.

What the kernel, root, registered units and zlogd itself say is in the system's log, everything else
in the users' log, so nothing an ordinary user sends removes an entry of the system. In the users' log
one user cannot push out the others quickly, but eight that use all their space at once can. Uids
from 65536 count together in ranges of 65536, as one user may own a whole range (subuid(5)); more than
256 users share what is left over. The day's space counts what entries take in the file, padding included.
It is kept in memory: it is whole again when zlogd restarts.

## What survives a crash

An entry is written to the file as it arrives, so killing zlogd loses nothing it had received.
When the machine loses power, what was synced survives: that happens at most `--sync-ms` (1000)
after an entry arrives, and within about 100 ms for `crit` and worse. Entries after the last sync
may be lost. If the disk or a sync fails, or the disk is full, zlogd carries on, and the log says
how many entries were lost once it can be written again.

After a crash zlogd cuts an unfinished write off the newest file and says so in the log. If the
file has readable entries behind a damaged place, it is left untouched and a new file begun.

This rests on `fsync` telling the truth. On macOS `fsync` does not empty the drive's cache.

## File format

Each of the two logs is a directory of segments named `<16 hex digits>.zlog`. All integers are little-endian. A segment
is divided into blocks of 65536 bytes, counted from its start; no frame crosses a block boundary,
and the space left before one is zero.

| header | |
|---|---|
| 0 | `ZLOGSEG\x01` |
| 8, 12 | version (1), header length (128), u32 |
| 16, 24 | segment number, sequence number of the first entry, u64 |
| 32 | created, ns since 1970, i64 |
| 40 | boot id, 16 bytes |
| 56 | chain value at the end of the segment before, 32 bytes (zero for the first) |
| 88 | zero |
| 124 | CRC-32C of bytes 0 to 123 |

| frame | |
|---|---|
| 0, 4 | `zRec`, payload length u32 (at most 49152) |
| 8 | sequence number u64: one more than the entry before, across segments |
| 16 | chain value, 32 bytes |
| 48 | zero, u32 |
| 52 | CRC-32C of bytes 0 to 51 and the payload |
| 56 | the payload, then zeros to a multiple of 8 |

| payload | |
|---|---|
| 0, 8 | time i64, ns since 1970; monotonic time u64, ns |
| 16 | boot id, 16 bytes |
| 32–35 | severity, facility, source, flags: a byte each |
| 36, 38 | number of fields u16, zero u16 |
| 40 | fields: id u8, name length u8, value length u32, name, value |

Field ids and flags are in `src/entry.zig`. `tools/check_log.py` reads the format without any of
zlogd's code.

After damage a reader goes on at the next block boundary and nowhere else. It could find more by
looking for the next `zRec`, but a sender can put a perfect frame inside a message, and once the
bytes before it were damaged it would be read as an entry. The start of a block is never inside a
message. So one damaged byte can cost up to 64 KiB of entries, and `zlog` says how much.

## Tamper evidence, and what it is worth

Each entry holds SHA-256 over the previous chain value and itself; each file's header holds the
last value of the file before. `zlog verify` recomputes all of it.

- It shows damage, entries changed or removed in the middle, and missing files.
- It does **not** stop, or show, an attacker who can write the files and knows the format. The
  chain has no key: they change an entry and recompute everything after it, or cut off the end.
- To see that, record the head somewhere they cannot reach, regularly: `zlog head` prints
  `NUMBER:VALUE` for the system's log and `user/NUMBER:VALUE` for the users', and
  `zlog verify --expect NUMBER:VALUE`, once for each, later proves that the entries up to
  that number, as far as they are still in the log, are the ones that were there then. Nothing
  records heads for you.
- Entries after the last recorded head have no such protection. Old files removed for space
  look the same as old files removed by someone.
- Nothing is encrypted. Files have mode 0640: the owner's group can read everything.

## Not supported

- Network syslog, in either direction. Sending to or reading journald.
- Zigix (see above) and any daemon but Linux's. `zlog` uses only std.Io and should build for
  macOS; it has not been run there.
- A unit for datagrams from a service's child processes: only the registered pid has one.
- User and group names; `--user` takes numbers.
- Local time: everything is UTC.
- Compression, an index (every query reads the files from the start), searching in text.
- Keyed or signed logs, seccomp filters.
- The RFC 3164 rule that a word after the timestamp is a hostname: local senders leave it out, so
  it is one only if a tag follows or it is an IP address. Otherwise it stays in the message.

## The library

`zig build` exposes the module `zlog`: no OS calls, no libc, no allocation; the caller supplies
storage (`Storage`, nine functions), clock and boot id. `zig build test` compiles it for
x86_64 and aarch64 freestanding.

| file | |
|---|---|
| `src/entry.zig`, `format.zig` | one entry; the segment file |
| `src/log.zig`, `reader.zig`, `verify.zig` | append and recover; read; check |
| `src/syslog.zig`, `kmsg.zig`, `time.zig` | parsers |
| `src/ingest.zig`, `ratelimit.zig` | from what arrives to entries |
| `src/filter.zig`, `render.zig` | selection; text and JSON |
| `src/std_storage.zig`, `linux.zig` | directories through std.Io; Linux system calls |
| `src/zlogd.zig`, `zlog.zig` | the programs |

## What was tested

- Messages: the examples of RFC 5424 and RFC 3164, the kernel's `/dev/kmsg` example, and
  datagrams captured from util-linux `logger` and glibc `syslog(3)` ([vectors](vectors/README.md)).
- Crashes, simulated: the log cut at every byte of every write; at every operation with
  rotation; with every unsynced sector kept, lost, zeroed or garbled at random; and cut again
  during recovery.
- Crashes, real: QEMU killed while messages pour in, then booted again on the same ext4 disk. All
  synced entries were there and the log verified. No cut in these runs happened to leave a torn
  write; those are covered by the simulation and by a torn tail made by hand in the live test.
- Giving up root, the kernel's credentials, and `/dev/kmsg` compared record by record with
  another reader, in the same VM.
- Fuzzing: random and mutated input for every parser and for whole segment files.
- Hostile senders, damaged files and a disk that fills up, against the running programs, checked by
  readers that share no code with them (`tools/fuzz_senders.py`, `tools/fuzz_damage.py`).
- The order of the two logs: pairs written by a program that shares no code with zlogd, with several
  boots and wrong clocks (`tools/fuzz_merge.py`).
- 129 deliberate defects ([MUTATIONS.md](MUTATIONS.md)). [AUDIT.md](AUDIT.md) is a second look by someone else.
