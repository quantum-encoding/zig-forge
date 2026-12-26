# zig_toml

Parses TOML 1.0.0 documents into a tree of values, in Zig without libc. It does not write TOML.

```zig
const toml = @import("zig_toml");

var doc = try toml.parseToml(allocator, text);
defer doc.deinit(allocator);
const port = switch (doc.get("port") orelse return error.NoPort) {
    .integer => |i| std.math.cast(u16, i) orelse return error.InvalidPort,
    else => return error.InvalidPort,
};
```

- The tree owns its strings: `text` can be freed after parsing.
- Integers are `i64`, and larger ones are `error.Overflow`. Floats are `f64`.
- Dates and times are the document's own text, checked for form and ranges.
- Line endings in multi-line strings stay as they are, `\r\n` too.
- Errors say what is wrong. For the place use `Parser` and read `line` and `col` after `parse`.

## Documents of strangers

- Tables and arrays nest up to 512 deep, headers, dotted keys and inline values added up;
  `Parser.max_depth` sets another limit. An element of an array of tables counts once, though it is
  an array and a table.
- Tables hash their keys with a secret that `parseToml` gets from the operating system for each
  document (Linux, Android, Apple's systems, and the BSDs with libc). Elsewhere, on Windows too, the
  secret is a fixed one, and a document made for it takes time by the square of its keys.
- There is no limit for the size. The tree takes up to 80 times the document's bytes (short keys
  with a table each); set a limit for the text.

## Tests

`zig build test` runs the unit tests, examples of the specification (`tier1_anchors.zig`), and all
717 cases that [toml-test](https://github.com/toml-lang/toml-test) has for TOML 1.0.0:
`src/vectors/toml-test.jsonl`, made by `tools/vectors.py` from commit `96fd0884`, under the licence
beside it. `tools/partner.py` compares the parser with CPython's `tomllib`. See `AUDIT.md`.
