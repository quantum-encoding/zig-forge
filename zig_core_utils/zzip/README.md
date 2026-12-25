# zzip

`zzip` makes ZIP archives with stored and deflated members, ZIP64 where it is needed, and
adds, replaces and deletes members of existing ones.

    zzip -r archive dir                add or replace
    zzip -ry archive . -x '*.o'        keep symbolic links, leave some out
    zzip -d archive 'dir/*'            delete
    zzip -u archive -r dir             only what is newer or new (-f: only newer)
    zzip -f archive                    all of its members whose files are newer
    zzip -r - dir | ssh host ...       to a pipe

Options, messages and the headers it writes follow Info-ZIP's zip 3.0. The format is the
module `zip` of `../zunzip`.

- A changed archive is written beside the old one and takes its name when it is complete and
  on the disk. After a failure or a signal the old one is as it was.
- Members that are not replaced are copied as they are, also encrypted ones and those with
  methods that zzip does not know. What stands before an archive (a self-extractor) stays.
- An archive with bytes after its end is refused, as they would be lost.
- Names never start with `/` or hold `..`.
- Data that would not get smaller is stored. (zip keeps it compressed, a little larger.)

## Not supported

Encryption (`-e`), moving files (`-m`), testing (`-T`), split archives, comments (`-z`, `-c`;
an existing one is kept), repair (`-F`), conversion of line ends (`-l`), `-n`, `-t`, `-b`, and
use as a filter without names. `-d` of the last member leaves an empty archive, not no archive.

## Tests

    zig build test           the program on its own
    zig build anchors        read by unzip and CPython, compared with zip on the same files
    zig build anchors-big    files of 4 GiB - 1, 4 GiB and 5 GiB; minutes, and 4.3 GB of disk

Last run on x86_64 Linux: 2, 184 and 19 checks. unzip 6.0 cannot find the member after one of
exactly 4 GiB - 1 bytes in our archives, and in libarchive's archive of such a file neither; CPython
and zunzip read them.
