# zuseradd

`zuseradd` makes a user in `/etc/passwd`, `shadow`, `group` and `gshadow`, with a home directory; its
siblings `../zuserdel`, `../zusermod` and `../zgroupadd` remove and change users and make groups.

    zuseradd -m -s /bin/zsh -G wheel,video ann      then: passwd ann
    zusermod -aG audio ann;  zusermod -L ann;  zusermod -d /home/anna -m -l anna ann
    zuserdel -r anna
    zgroupadd -r media
    zuseradd -P /mnt/image ...                      in the files of an image; -R: chroot there

Options, choice of numbers, files and exit status follow shadow-utils 4.20. The files are those of
passwd(5), shadow(5) and group(5); `gshadow` is optional. `src/accounts.zig` changes the
text of the files and needs no operating system.

## Crashes and other programs

- All four programs take the locks of shadow-utils: `.pwd.lock` and `passwd.lock`,
  `group.lock`, `gshadow.lock`, `shadow.lock`. They wait 15 seconds for one, and take over a lock whose
  process is gone.
- New files are written beside the old ones, flushed, and renamed. If more than one changes, a journal,
  `/etc/.accounts.journal`, first says which is to replace what, with hashes. After a crash the next of
  these programs finishes the change, unless a file was changed by others meanwhile; then it says so
  and leaves all as they are. What was being written and had no name yet is removed unread. Until that next run some files can be new and some old. They are
  replaced in such an order that a new user appears last and a removed one goes first.
- The files before a change stay as `passwd-` and so on.
- Lines that are not changed keep every byte. Values with `:` or control characters are refused, and so are
  files with two entries of one name.

## Home directories

`zuseradd -m --whole` makes the user and the home directory, or neither: the home is made as `/home/.ann~new` and
is on the disk before the account is written; then it gets its name. `/etc/.accounts.home` says so meanwhile, and after
a crash the next of these programs finishes it or removes the directory. `zuserdel -r --whole` removes both or neither
in the same way, and nothing where the home has to stay. Without `--whole` the home
comes after the account, as with shadow-utils, and a home that cannot be made is exit status 12 with the account there.

That other name is none that an account can have. If something has it all the same, or an earlier home under it could not be removed yet,
nothing is begun and nothing is removed.

A new home is its user's alone (0700), if `HOME_MODE` in `/etc/login.defs` does not say otherwise. `UMASK` there has no part in it, unlike
in shadow-utils. Homes that are there keep their mode. They are filled while only root can enter them. Links in `/etc/skel` are copied as links, set-user-ID bits are
not. `zusermod -u` gives away only files that belong to the user, by handle, so that names exchanged
meanwhile lead nowhere else. `zuserdel -r` keeps a home that is `/`, holds another user's home, belongs to
someone else, is a mount point, or has `..` in its path. If something is mounted below the home, `zuserdel -r` says where, and the user
stays as well (status 13).

## Names, and rules about them

A new user or group has a letter a-z or `_` first, then those, digits and `-`, at most 32 in all. Others that are in the files already
can be changed and removed.

Whoever gets a name gets what is allowed to it. So no user is removed, or gets another name, while a line of `/etc/zsudo.conf`, or of the file of the
same form that `RUN_RULES` in `/etc/login.defs` gives, names it: as who may, as whom, as a group, or among a command's arguments. The program says which line (status 14).

## Not supported

`/etc/subuid` and `subgid`: no ranges are given, and old ones stay. `useradd -D`, `-K`, `-Z`, `--btrfs-subvolume-home`,
`--badname`; `usermod -v`, `-w` and so on; `groupadd -K`. Moving a home to another file system (`usermod -m`
says so). Names with capitals or dots for new users. Accounts without `/etc/shadow`. NIS and LDAP. Logging of changes. macOS, whose accounts are elsewhere.

Setting a password from a hash with `-p` shows it in the list of processes; `--password-fd N` reads it from a
descriptor, and `passwd` asks for the password.

## Tests

    zig build test       unit tests, fuzzing, freestanding build
    zig build whole      --whole and --password-fd, stopped at every step; no root, and not only on Linux
    zig build anchors    all four programs with --prefix on copies, in a user namespace: compared with
                         shadow-utils command by command; stopped at every step and continued; run at
                         the same time as each other and shadow-utils; hostile homes and journals

Last run on x86_64 Linux: 11 unit tests; 390 comparisons, 399 checks after a stop, 7 of running at the same
time, 20 of homes and odd files; 27565 runs of the coverage-guided fuzzer.

The check for running processes needs this system's own accounts, and was not tested.
