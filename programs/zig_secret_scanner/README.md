# zig_secret_scanner

`zss` looks for passwords, keys and tokens in files: cloud and API keys, database addresses with a password,
private keys, and random-looking strings.

```sh
zig build
./zig-out/bin/zss scan .
./zig-out/bin/zss scan -s high src/ config/
./zig-out/bin/zss patterns                     # what it knows
```

Exit code 0: nothing found. 1: something found. 2: error.

| Option of `scan` | |
|---|---|
| `-s`, `--severity` | Lowest level to report: `critical`, `high`, `medium`, `low` |
| `-f`, `--format` | `text`, `json` or `sarif` |
| `-o`, `--output` | Writes to a file |
| `-q`, `--quiet` | Exit code only |
| `--no-color` | Plain text |
| `--no-redact` | Shows the secrets in full. Without it the middle is masked |

## Before each push

`zss hook install`, in the top folder of a repository, writes `.git/hooks/pre-push`, which stops a push when the
folder holds a secret of level high or above. If there is a `pre-push` hook of another kind, it changes nothing;
with `--force` it keeps that one as `pre-push.before-zss`, which then no longer runs. `zss hook uninstall` removes
only the hook from zss. Where `zss` is not found, the hook prints a warning and lets the push through.

## Limits

- It reads the files as they are now, not the history of the repository.
- It skips files over 10 MB, images, archives and other binary types, and folders such as `.git`, `node_modules`,
  `vendor`, `build`, `dist`, `target` and `zig-out`.
- It can miss a secret and can report a harmless string.

In a pipeline: `zss scan -f sarif -o results.sarif .`, then upload the file. `zig build test` runs the tests.

## License

MIT
