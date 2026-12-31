# zig-code-query

Finds functions and their callers in a SurrealDB database that [zig-ingest](../zig-ingest) has filled. It can also
store documents in the database and search them.

```sh
zig build
export ZCQ_USER=reader ZCQ_PASS=...
zig-out/bin/zig-code-query find hash
zig-out/bin/zig-code-query callers Keccak
```

| Command | Answer |
|---|---|
| `find TERM` | Functions with this in their name |
| `callers NAME`, `callees NAME`, `context NAME` | Who calls it, what it calls, both |
| `file PATH` | The functions of a file |
| `stats` | The size of the database |
| `ingest FILE`, `ingest-folder DIR` | Stores documents |
| `documents`, `search TERM` | Lists and searches them |

`ZCQ_URL`, `ZCQ_NS` and `ZCQ_DB` choose the database. `ZCQ_AUTH` takes a whole Authorization header in place of user and
password. The C interface is `include/zig_code_query.h`. `zig build test` runs the tests.
