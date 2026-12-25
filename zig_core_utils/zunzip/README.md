# zunzip

`zunzip` lists, tests and extracts ZIP archives with stored and deflated members, ZIP64
included, and its module `zip` reads and writes that format for other programs.

    zunzip archive.zip                 extract here
    zunzip archive -d dir 'src/*' -x '*.o'
    zunzip -l archive.zip              list (-v: sizes, methods, check values)
    zunzip -t archive.zip              test
    zunzip -p archive.zip member       to standard output

Options, output and exit status follow Info-ZIP's unzip 6.0. `src/zip.zig` needs no
operating system: the caller gives it memory and a function that reads bytes.

## What an archive cannot do

- Leave the directory. A name with `..` is refused, a leading `/` is dropped with a warning,
  and every directory on the way is opened by itself and never through a symbolic link, also
  one that was there before.
- Make a symbolic link that leads out. Links are made last, and one that is absolute, climbs
  above the target directory, or has `..` after a name is refused.
- Hide data. Members that share bytes (the usual zip bomb), a local header that contradicts
  the directory, two end records, a wrong number of members, and data after the last block
  are refused.
- Fill the disk unasked. A member never gives more than it declares, a size that deflate
  cannot reach is refused, and so is an archive that would grow to more than 1 GiB and 200
  times its size, unless `--max-size=SIZE` allows it.
- Replace a file with damaged data. A file gets its name when it is complete and its CRC-32
  was right; until then the old one stays.
- Set set-user-ID, set-group-ID or sticky bits, make devices or pipes, or send control
  characters to the terminal.

Differences from unzip, each on purpose: refused members give status 2; control characters
in names are kept on disk (unzip drops them); `-v` shows the sign of -100%.

## Not supported

Encryption; methods other than 0 and 8; archives in several files; reading an archive from a
pipe; `-a`, `-L`, `-X`, `-K`, `-M`, `-W`; patterns for the archive's name; access times.
Directories larger than 128 MiB are refused.

## Tests

    zig build test       unit tests on other programs' archives, damage, fuzzing; freestanding build
    zig build anchors    against unzip, zip, CPython, bsdtar and 7z; hostile archives
    zig build test --fuzz

`src/testdata/SOURCES.md` says where the archives are from, `MUTATIONS.md` which broken rule
turns which test red. Last run on x86_64 Linux: 20 unit tests, 358 comparisons;
21173 runs of the coverage-guided fuzzer without a finding.
