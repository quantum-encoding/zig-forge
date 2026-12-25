# Mutation tests

Each mutation breaks one rule in a copy of the source and runs one suite; the last column says what
turned red (cut short). One that does not compile would count as a failure of the list, not as caught.
The list is `test/mutations.json`. Again with:

    cd ../zunzip && python3 -I test/mutate.py ~/.local/zig-0.17.0-p2/zig zmount

Recorded 25 Dec 2026 with Zig 0.17.0 (patched forge toolchain): 14 mutations, 14 red.

| mutation | file | suite | result | red |
|---|---|---|---|---|
| remount-drops: remounting drops nosuid and so on | `src/main.zig` | anchors | red | new mounts: umount -A u: status; new mounts: umount -A u: mounts ; new mounts: umount a: status; new mounts: umount a: mounts ; new mounts: umount a: words; bin… |
| bind-flags: the flags of a bind mount are lost, as the kernel loses them | `src/main.zig` | anchors | red | new mounts: umount -A u: status; new mounts: umount -A u: mounts ; new mounts: umount a: status; new mounts: umount a: mounts ; new mounts: umount a: words; bin… |
| bind-keeps: a bind mount with options loses those of its source | `src/main.zig` | anchors | red | new mounts: umount -A u: status; new mounts: umount -A u: mounts ; new mounts: umount a: status; new mounts: umount a: mounts ; new mounts: umount a: words; bin… |
| later-wins: the first of two options wins | `src/mnt.zig` | test | red | options |
| quotes: commas in quotes divide | `src/mnt.zig` | test | red | options |
| user-restricts: "user" does not imply nosuid,nodev,noexec | `src/mnt.zig` | test | red | options |
| unknown-x-mount: X-mount. options that are not known are passed over | `src/mnt.zig` | test | red | options |
| octal: \\040 is not decoded | `src/mnt.zig` | test | red | fstab; lists of mounts |
| journal: the journal of ext3 is taken for a file system | `src/mnt.zig` | test | red | file systems by their first blocks |
| ext4: ext4 is taken for ext3 | `src/mnt.zig` | test | red | file systems by their first blocks |
| negated: -t noext4 selects ext4 | `src/mnt.zig` | test | red | choice by type and options |
| noauto: -a mounts what is marked noauto | `src/main.zig` | anchors | red | new mounts: umount -A u: status; new mounts: umount -A u: mounts ; new mounts: umount a: status; new mounts: umount a: mounts ; new mounts: umount a: words; bin… |
| already: -a mounts again what is mounted | `src/main.zig` | anchors | red | new mounts: umount -A u: status; new mounts: umount -A u: mounts ; new mounts: umount a: status; new mounts: umount a: mounts ; new mounts: umount a: words; bin… |
| nofail: -a fails for a missing device that may be missing | `src/main.zig` | anchors | red | new mounts: umount -A u: status; new mounts: umount -A u: mounts ; new mounts: umount a: status; new mounts: umount a: mounts ; new mounts: umount a: words; bin… |
