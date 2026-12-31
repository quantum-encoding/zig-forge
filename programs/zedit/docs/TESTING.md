# How zedit is tested

```sh
zig build test                                             # everything but the terminal
python3 -I tools/e2e.py zig-out/bin/zedit /path/to/tmux    # in a real terminal emulator
python3 -I tools/mutate.py <zig> <scratch dir>             # MUTATIONS.md: 76 of 76 caught
```

| anchor | what is compared | result |
|---|---|---|
| Unicode `GraphemeBreakTest.txt` 17.0.0 [1] | cluster boundaries, forwards and backwards, text whole and cut into 1- and 2-byte pieces | 766 of 766 lines |
| Markus Kuhn's `UTF-8-test.txt` [2] | every code point and refused byte against CPython 3.14's decoder; the file on tmux's screen | 22,593 units, 380 refused bytes, all the same |
| CPython `re`, asked exhaustively for every span [3] | leftmost-longest matches of 3,000 random patterns | 3,000 of 3,000 |
| GNU grep 3.12 `-oE` [3] | the same patterns | 2,995; in the other 5 grep disagrees with CPython |
| GNU sed 4.10 `-E s///g` [3] | what groups `\1`, `\2` hold | 2,976 of 2,994; the 18 others are repeated groups that can match nothing or hold an anchor, where sed departs from the POSIX rule |
| `std.zig.Tokenizer` | colours of every token in 11 of this program's own source files and a page of odd cases | all tokens (over 30,000) |
| `std.json.Scanner` | colours of every token of a document | all tokens |
| tmux 3.8a | `tools/e2e.py`: screen, cursor, clipboard, terminal modes, files, `kill -9` | 14 of 14 scenarios, on the static x86_64 build and on the aarch64 one under qemu-user |
| Linux, by ptrace | the program killed at each system call while saving: plain file, symbolic link, hard link | 177 of 177, nothing lost |

The crash tests on a simulated disk (`src/save_test.zig`) stop at each of 343 operations over 12
scenarios and look at 4,752 states a disk could be in after a power cut (each name change kept
or not; unsynced data old, new, half written or zero). In every one the last recorded text is in
the file or recovered. 2,648 more runs fail each operation with each kind of error.

Fuzzed with random input on every `zig build test`: patterns and texts, the colouring of any bytes
in any state, damaged and forged
journals, keys with mouse and pastes on random bytes at random screen sizes, and every
allocation of a session failing in turn.

The shell, C, TOML and Markdown colouring is checked only against examples marked up by hand; no
outside reference was used for those four.

On a 1 GiB file of 15 million lines (`tools/large_file.py`, the static ReleaseSafe build, a 16-core
machine at a load of 36): first screen 37 ms, all loaded 5.1 s, to the end 5 ms, to the middle
line 7 ms, a word found almost a whole file away 1.6 s, everything cut 0.9 s, that undone 6 ms, saved
with fsync 5.7 s. Memory peaked at 2.5 GiB, the cut copy of the whole text included.

[1] <https://www.unicode.org/Public/17.0.0/ucd/auxiliary/GraphemeBreakTest.txt>, sha256
`e2d134d2c52919bace503ebb6a551c1855fe1a1faec18478c78fff254a1793ec`, © Unicode, Inc.,
[Unicode License](https://www.unicode.org/license.txt).
[2] <https://www.cl.cam.ac.uk/~mgk25/ucs/examples/UTF-8-test.txt>, sha256
`b51cfe9a8d2689c90b10a13a3624092d546e0837c6ff835b6e5d713c5749c8c6`, CC BY 4.0.
[3] `src/vectors/regex.golden`, written by `tools/gen_regex_golden.py`.
