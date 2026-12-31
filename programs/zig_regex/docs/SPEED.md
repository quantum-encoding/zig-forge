# Speed of zig_regex

Megabytes a second for finding all matches in 0.9 MB of film subtitles (`en-sampled.txt` of
BurntSushi/rebar, sha256 `0d40805f...065d76ea`), and microseconds to compile the pattern, on
25 December 2026 on one core of an AMD EPYC 7B12 (Google Cloud e2-standard-4), compiled for that
processor with ReleaseFast: `zig build bench && zig-out/bin/bench en-sampled.txt`. Beside it rust's
regex 1.11.1 with the same patterns, on the same machine right after. Both find the same number of
matches.

| Pattern | matches | find | groups | stream | compile | rust find | rust groups | rust compile |
|---|---|---|---|---|---|---|---|---|
| `Sherlock Holmes` | 513 | 13839 | 13222 | 6066 | 3 | 26843 | 27069 | 3 |
| the same, `(?i)` | 522 | 4533 | 4455 | 3790 | 15 | 6940 | 5613 | 139 |
| five names | 714 | 4563 | 4447 | 3474 | 5 | 9237 | 9055 | 40 |
| the same, `(?i)` | 725 | 499 | 498 | 270 | 32 | 2791 | 2320 | 275 |
| `\w+` | 175218 | 71 | 67 | 73 | 3 | 118 | 61 | 6 |
| `\w+` by Unicode | 175191 | 71 | 66 | 73 | 1490 | 115 | 56 | 284 |
| `[a-zA-Z]+ing` | 4808 | 431 | 424 | 205 | 3 | 480 | 425 | 10 |
| `Holmes.{0,25}Watson\|Watson.{0,25}Holmes` | 23 | 6756 | 6751 | 3670 | 19 | 8436 | 8079 | 248 |
| `(\w+)\s+(\w+)` | 71899 | 116 | 66 | 112 | 5 | 193 | 68 | 14 |
| `[\w.+-]+@[\w-]+\.[\w.-]+` | 1 | 523 | 523 | 235 | 6 | 76792 | 78742 | 17 |
| `\pL{8,13}` | 11455 | 350 | 341 | 190 | 2506 | 418 | 340 | 2743 |
| `(?m)^.*$` | 30001 | 182 | 177 | 193 | 7 | 349 | 179 | 54 |

Rust's is faster at finding everywhere here, and by far when a pattern begins with anything and has a
rare byte further on, as an address has `@`: it looks for that byte first, which is not done here.
Without AVX2 the first lines are at 60 to 70 percent of these. Patterns with large Unicode classes
take a millisecond or two to compile, so compile them once.
