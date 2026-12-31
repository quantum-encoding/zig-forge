# cognitive-tools

Three commands that read the states recorded by `cognitive-watcher` on Linux. They only read, from
`/var/lib/cognitive-watcher/cognitive-states.db`. The watcher is no longer maintained; see
[LEGACY.md](../src/LEGACY.md).

## Use

They need SQLite 3.

```sh
zig build
zig-out/bin/cognitive-stats                          # totals, most frequent states, busiest sessions
zig-out/bin/cognitive-query recent 20
zig-out/bin/cognitive-query search "Thinking"
zig-out/bin/cognitive-query session 12345            # by process id
zig-out/bin/cognitive-export -o states.csv
```

`cognitive-query timeline` is not implemented.

| Option of `cognitive-export` | |
|---|---|
| `-o`, `--output FILE` | Default: `cognitive-states.csv` |
| `--start DATE`, `--end DATE` | As `YYYY-MM-DD HH:MM:SS` |
| `--pid N` | One session |
| `--state PATTERN` | With `%` for any text |
| `--limit N` | At most N records |
| `--include-raw` | The raw text too, which may hold commands and file names |

[CONFIDENCE_SCORING.md](CONFIDENCE_SCORING.md) explains the scores of `cognitive-confidence`.

Licence: GPL-3.0 or commercial, as the parent project.
