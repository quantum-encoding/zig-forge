# duck_cache_scribe

A daemon that watches one git repository and commits what changes, by itself; after every fifth commit it
pushes. Each commit message is a stamp made by `chronos-stamp` ([chronos_engine](../chronos_engine)).

It runs `git add .`: everything in the folder that `.gitignore` does not exclude is committed and pushed. Use it
on a branch and a remote of its own, never on a folder that holds passwords or keys.

```sh
zig build -Doptimize=ReleaseFast
cp config.json duckcache-scribe-config.json     # then edit it
./zig-out/bin/duckcache-scribe --dry-run        # Linux: logs, runs no git command
./zig-out/bin/duckcache-scribe
```

On macOS the program is `duckcache-scribe-macos` and has no `--dry-run`.

## Configuration

The program reads `duckcache-scribe-config.json`, or else `config.json`, in the current directory.

| Field | |
|---|---|
| `repo_path` | Absolute path of the repository |
| `remote_name`, `branch_name` | Where it pushes |
| `chronos_stamp_path` | Path of the `chronos-stamp` program |
| `agent_id` | Name in the commit messages |
| `debounce_ms` | After a push, changes within this time wait for the next change; 1000 or more is best |

`duckcache-scribe.service` is a systemd unit to adapt: set the path of the program, and `WorkingDirectory` to
the folder with the configuration. `zig build test` runs the tests.

## License

```
MIT License
Copyright (c) 2025 Richard Tune / Quantum Encoding Ltd

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
