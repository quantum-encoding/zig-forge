# zdmesg

`zdmesg` shows and controls the log of the Linux kernel, from `/dev/kmsg`, from syslog(2), or
from a file in either form.

Options and output follow dmesg of util-linux 2.42: times (`-T`, `-e`, `-d`, `-t`,
`--time-format`), choice by level, facility and time (`-l`, `-f`, `-k`, `-u`, `--since`,
`--until`), `-x`, `-r`, `-J`, colours, `-w`, and `-C`, `-c`, `-D`, `-E`, `-n` to control it. `src/kmsg.zig`
reads the records and needs no operating system.

Any program may write to the log, so bytes that would act on the terminal are shown as `\x1b`,
as dmesg does; so are characters that reverse the direction of text, which dmesg lets through.

## Not supported

A pager (`-H` is `-e` without one); JSON for `-w`; `terminal-colors.d`; `--force-prefix`. Times without
exactly six digits after the point, which no kernel writes, are not taken as times. Where a system
has neither `/dev/kmsg` nor syslog(2), only `-F` and `-K` work.

The log of a running kernel reads the same as with dmesg (`../audit/cases/zdmesg.t`). Clearing it and
changing what goes to the console were tested only as far as the refusal that a user without rights gets.

## Tests

    zig build test       unit tests, fuzzing, freestanding build
    zig build anchors    against dmesg on the same generated logs

Last run on x86_64 Linux: 5 unit tests, 351 comparisons, 5364 runs of the coverage-guided fuzzer.
