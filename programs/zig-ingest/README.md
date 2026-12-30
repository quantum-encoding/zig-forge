# zig-ingest

Reads Zig source files and writes their functions, and which function calls which, into a SurrealDB
database. Ask it questions with [zig-code-query](../zig-code-query-native).

```sh
zig build
zig-out/bin/zig-ingest ./src --dry-run          # reads and counts; needs no database
export ZI_SURREAL_AUTH="Basic $(printf %s 'USER:PASSWORD' | base64 | tr -d '\n')"
zig-out/bin/zig-ingest ./src --db my_project
```

| Option | Default |
|---|---|
| `--url` | `http://127.0.0.1:8000/sql` |
| `--ns` | `zig` |
| `--db` | `stdlib_016` |
| `--verbose` | off |

It is also a library, for Zig (`src/lib.zig`) and for C (`include/zig_ingest.h`). `zig build test` runs the tests.
