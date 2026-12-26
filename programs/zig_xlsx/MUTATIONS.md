# zig_xlsx mutation record

`tools/mutate.py ZIG WORKDIR [JOBS [PATTERN]]` breaks a copy of the code in one place at a time
and runs the tests on it. It switches off every check that refuses input (`if (...) return
error.X`), and makes the changes listed in `tools/mutations.txt`.

Run on 26 December 2026 with the forge's Zig 0.17.0-p2, Debug, x86_64 Linux: **42 of 45 were
noticed.** `zip` ran again after its last test.

The three that no test notices, because what they refuse is refused by a later check as well:

- `zip:82`, fewer than 22 bytes: no end record is found in them.
- `zip:91`, a directory that starts behind the end: its first entry does not fit.
- `zip:250`, an entry of more than 512 MiB: the limit of all unpacked parts, or the data's end.
