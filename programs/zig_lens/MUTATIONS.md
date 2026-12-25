# zig_lens: mutations of the token-level rules

Each change was made alone in a copy of the program, then `zig build test` ran with a fresh
cache (patched Zig 0.17.0, x86_64 Linux, 2026-12-25). Baseline green, every mutation red.

| File (`src/analyzers/`) | Mutation |
|---|---|
| `zig_shapes.zig` | braces in `writeAll`/`append` pieces read as placeholders |
| `zig_shapes.zig` | placeholders counted outside quoted strings instead of inside |
| `zig_shapes.zig` | escaped, literal and `@tagName` arguments no longer excused |
| `zig_shapes.zig` | `bytes[0..4]` magic checks no longer excused |
| `zig_shapes.zig` | the shell flag need not end in `c` |
| `zig_shapes.zig` | the program before `-c` need not be a shell |
| `zig_shapes.zig` | a lone key built into a buffer reported |
| `zig_shapes.zig` | a template with `{` … `}` over several lines read as a format string |
| `zig_shapes.zig` | any quoted string followed by a colon taken as a key |
| `zig_shapes.zig` | a closed JSON piece treated as open |
| `zig_shapes.zig` | comparison with `""` reported |
| `security_patterns.zig` | `test` blocks not skipped |
| `security_patterns.zig` | test files not skipped |
| `rule_engine.zig` | a comparison with a literal reported inside a secret-named function |
| `default_rules.toml` | `.no_verification` pattern removed |
| `default_rules.toml` | `fstat` pattern removed |
