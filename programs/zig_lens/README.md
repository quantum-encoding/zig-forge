# zig_lens

`zig-lens` reads source code and reports what is in it: functions, types, imports, unsafe operations, and code that
is often a security fault. Zig, Rust, C, Python, JavaScript, TypeScript, Svelte and Go. It never runs the code.

```sh
zig build
./zig-out/bin/zig-lens src/                           # summary in the terminal
./zig-out/bin/zig-lens src/ --format json --output report.json
./zig-out/bin/zig-lens src/ --strict                  # for a pipeline: exit code 2 on a finding that counts
```

| Option | |
|---|---|
| `--format` | `terminal`, `json`, `markdown` or `dot` (Graphviz) |
| `--compact` | Short JSON, for an AI model |
| `--compile` | All sources in one Markdown document |
| `--report DIR` | All reports into a folder |
| `--imports`, `--unsafe` | Only the imports, only the unsafe operations |
| `--output FILE` | Writes to a file |
| `--strict` | Exit code 2 on a finding that counts, and on a file or path that could not be read |
| `--rules FILE` | Your own rules in place of the built-in ones |

`--compile` copies the code as it is, with any password in it: look before you send the result to anybody.

## Rules

The built-in rules are in [src/analyzers/default_rules.toml](src/analyzers/default_rules.toml): JSON put together
from text, commands through a shell, secrets compared in variable time, certificate checks turned off, and more.
A comment on the line silences one: `// zig-lens-ignore: EQL-FOR-SECRETS reason`.

## Limits

- Zig is read with the compiler's own parser; the other languages line by line, so unusual code can be missed.
- No finding does not mean no fault.

[user_guide.md](user_guide.md) explains everything at length. `zig build lib` makes a static library with the C
header in [include/](include). `zig build test` runs the tests; [MUTATIONS.md](MUTATIONS.md) records how they were tried.

## Outline as a module

`zig_lens_outline` gives the declarations of one file from bytes in memory, each with its lines and its head:
`outline(arena, "a.zig", source)`. No files, no libc.
