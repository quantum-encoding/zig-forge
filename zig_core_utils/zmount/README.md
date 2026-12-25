# zmount

`zmount` mounts file systems on Linux, by hand or from `/etc/fstab`, changes mounts and lists them;
`../zumount` detaches them.

    zmount                                     list (-t TYPES: some)
    zmount [-t TYPE] [-o OPTIONS] SOURCE DIR
    zmount DIR                                 as /etc/fstab says
    zmount -a [-t TYPES] [-O OPTIONS]          all of /etc/fstab
    zmount --bind|--rbind|--move OLD NEW,  zmount -o remount,ro DIR,  zmount --make-rprivate DIR
    zumount DIR|SOURCE...,  -a, -R, -A, -l, -f, -r

Options, output and exit status follow mount and umount of util-linux 2.42. `src/mnt.zig` has fstab,
options, the kernel's lists and the recognition of file systems (ext2, ext3, ext4, FAT, exFAT, XFS,
Btrfs, ISO 9660, squashfs, erofs, NTFS) and needs no operating system.

- Remounting keeps `nosuid`, `nodev`, `noexec` and so on unless they are named. mount(2) would drop them.
- A bind mount with options is taken away again if the options cannot be set. The kernel ignores them in
  the first call, so `--bind -o ro` would otherwise leave a writable mount.
- An option that asks for something this program cannot do is an error, not passed over.
- Neither program runs set-user-ID; both refuse it.

`LABEL=` and `UUID=` are looked up in `/dev/disk`, or without it in the first blocks of the devices in
`/proc/partitions` (ext, FAT, XFS, Btrfs). FAT labels are taken from the boot sector.

## Not supported

Loop devices (`-o loop`, or a file as source); helpers (`mount.nfs` and so on); mounts by users other than root
(`user` in fstab only restricts); ID-mapped mounts; `-F`, `-l`, `-N`, `--onlyonce`, `--beneath`; swap.
`remount` does not take options from fstab. On a system
without mount(2) both programs can only list. macOS: listing does not work either, as there is no `/proc`.

The tests here run in a user namespace, where the kernel allows only tmpfs, bind mounts and the like.
`../audit/cases/zmount.t` mounts ten real file systems from loop devices on a test machine and compares
with util-linux; no disk of a real computer was mounted.

## Tests

    zig build test       unit tests, fuzzing, freestanding build
    zig build anchors    the same commands with util-linux and with these, each in its own namespace;
                         needs ../zumount to be built, and user namespaces

Last run on x86_64 Linux: 7 unit tests, 279 checks, 20796 runs of the coverage-guided fuzzer.
