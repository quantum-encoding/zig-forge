# Zigix GCE Acceptance Test Results — 2026-12-15, non-blocking reads, `O_EXCL`, ext4 image checksums

Captured by `tools/gce-acceptance-test.sh` against the tree in which
`O_NONBLOCK` makes a pipe or socket read return EAGAIN, `O_CREAT|O_EXCL`
refuses an existing name, SIGKILL ends a process waiting in `accept` or
(aarch64) `nanosleep`, and the image builder writes ext4 metadata checksums
Linux accepts. Built with Zig 0.16.0 on a workstation; images carry Mozilla's
CA list and http_sentinel's three client binaries. This is the kernel before
the aarch64 move to the upper address half (`../gce-20261215-kernel-half`).

| | arm64 | x86_64 |
|---|---|---|
| Machine | c4a-standard-4 (Neoverse-V2, Axion) | c4d-standard-4 (AMD Turin) |
| CPUs online / user code ran on | 4 / 4 | 4 / 4 |
| filesystem tests | 22/22 | 22/22 |
| ext4 tests | 8/8 | 8/8 |
| SIMD state (`[fpu-test]`) | PASS 8/8 | PASS 8/8 |
| poll + sockets (`[poll-test]`) | PASS 20/20 | PASS 22/22 |
| memory after fork (`[cow-test]`) | PASS 6/6 | PASS 6/6 |
| refused pointers (`[uaccess-test]`) | PASS 7/7 | PASS 7/7 |
| `O_NONBLOCK` (`[nonblock-test]`) | PASS 6/6 | PASS 6/6 |
| `O_EXCL` (`[excl-test]`) | PASS 6/6 | PASS 6/6 |
| SIGKILL of a waiting process (`[sigkill-test]`) | PASS 5/5 | PASS 5/5 |
| loopback TCP, http_sentinel client | PASS | PASS |
| HTTP by hostname / HTTPS (not gated) | PASS / PASS | PASS / PASS |
| HTTP sequential | 30/30 | 30/30 |
| HTTP concurrent 5x8 | 40/40 | 40/40 |
| HTTP post-burst / post-reap | 10/10, 10/10 | 10/10, 10/10 |
| 90s sustained hammer | 1104/1104 | 1128/1128 |
| faults after load | 0 | 0 |
| verdict | PASS | PASS |

## What the previous kernels did

`unfixed-kernels.txt` has the three new tests' lines from boots of the kernel
before these changes (33408c8) on the same machine types: x86_64 1/6, 4/6,
4/5; aarch64 3/6, 4/6, 3/5.

- x86_64 ignored `O_NONBLOCK` at `pipe2`, `socket` and `accept4`, and
  `fcntl(F_SETFL)` replaced the whole flag word, access mode included.
- aarch64 stored the flag and never consulted it on a socket; `readv` on an
  empty socket returned 0.
- Neither arch looked at `O_EXCL`: a second `O_CREAT|O_EXCL` opened the file.
- TCP `bind` to port 0 left the socket without a port, so `listen` failed
  (EINVAL). The listening checks and the `accept` kill check fail on the old
  kernels for this reason.
- aarch64 `nanosleep` spun in the kernel for the whole sleep with the process
  runnable; a SIGKILL sent meanwhile did not end it within the test's wait.

## ext4 images and Linux's checker

`e2fsck.txt` has the output of `e2fsck -fn` (1.47.0): exit status 8 on an
image from the previous builder, 0 on the root partitions of both
architectures' disk images from this tree.

What was wrong in the builder, in the order the checker reported it: no
superblock checksum (and no checksum type); inode and group-descriptor
checksums with a final inversion Linux does not apply (the kernel read them
the same way, so the two agreed with each other and with nothing else);
directory blocks without the checksum tail; no block- or inode-bitmap
checksums; backup superblocks and descriptor copies neither written nor
marked in use; unset padding bits at the end of the inode bitmap. The kernel's
inode and group-descriptor checksum code changed with the builder.

One more, not a checksum: `/bin` had two entries named `zsh` (the shell was
added once as the shell and once from the directory of programs). Both runs
in this folder booted images with that duplicate; the builder no longer
writes it, and the images in `../gce-20261215-kernel-half` are without it.

Not covered: what the filesystem looks like to `e2fsck` after Zigix has
written to it. See that folder's README.
