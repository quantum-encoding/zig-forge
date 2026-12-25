# Vectors

## made

Made by `tools/make_vectors.sh` on Debian 12 on 25 December 2026 with GNU tar 1.35
(https://ftp.gnu.org/gnu/tar/tar-1.35.tar.xz, sha256
4d62ff37342ec7aed748535323930c7cf94acf71c3591882b26a7ea50f3edc16), bsdtar 3.6.2, CPython
3.11.2, GNU cpio 2.13, busybox, Info-ZIP's zip 3.0, 7z 26.02, and the package zipfile-zstd 0.0.4
for `cpython-zstd.zip`. The first word of a name is the program.

## go

`src/archive/tar/testdata/*.tar` and `src/archive/zip/testdata/*.zip` of Go 1.25.0
(https://github.com/golang/go, commit 6e676ab2b809d46623acb5988248d95d1eb7939c), under the
licence in `go/LICENSE`.

## expected.txt

What other programs find in these archives, written by `tools/expect.py`: CPython for tar,
libarchive 3.6.2 for cpio and for three tar files that CPython reads wrongly, Go 1.25.0 for
ZIP (`tools/judge.go`). `src/tests.zig` and `src/zip_tests.zig` name the archives of Go that
are refused here.

Where the two do not agree with each other, the reason was looked up in the archive:
libarchive 3.6.2 reads the time "-1.75" as -1 and +0.75 seconds, and drops a hole at the end
of a file; CPython takes a sparse file's map for data when its size is 0, and joins fields of
GNU headers to the name.

Go was taken for ZIP because libarchive 3.6.2 does not read the times of NTFS and of old Unix
fields, and reads others as UTC that have a time zone. Two things differ from Go here: a month
0 is made January 1980, not November 1979, and a directory without a mode has 777, not 666.
