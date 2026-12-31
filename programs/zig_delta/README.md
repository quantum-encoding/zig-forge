# zig_delta

Makes and applies patches between two versions of a file, applies the patches of bsdiff 4, and
merges texts three ways as `git merge-file` does. In Zig, without C or packages from outside
this repository.

The library has no input, output or clock of its own. It takes the caller's allocator and
compiles for freestanding targets. The program `zdelta` makes it usable from a shell.

## Patches

```zig
const delta = @import("zig_delta");

const patch = try delta.diff(gpa, old, new, .{});

// Applying takes the patch in parts of any size, and reads the old file at any place.
var a: delta.Applier = try .init(gpa, old_file, .{ .expected = .{ .size = size, .hash = sha256 } });
defer a.deinit();
while (true) {
    const s = try a.apply(patch_part, out); // took s.in bytes, gave s.out
    if (s.done) break; // only now is the result right
}
```

- The old file is hashed before anything is taken from it, and the result before `done`.
- `expected` is what the result has to be, from somebody who is trusted, such as signed
  metadata. **Without it the patch itself says what is right**: that finds damage, not malice.
- Applying takes about 17 MiB, whatever the sizes are. `result_max` bounds the result.
- `delta.Bsdiff` applies patches that begin with `BSDIFF40`. They say nothing about the files
  they belong to, so give `expected` there above all.

[FORMAT.md](FORMAT.md) describes the format in full. `tools/reference.py` is a second
implementation of it. In short: the new file is made of parts of the old one that are nearly
the same, the differences to them, and new bytes. A model that looks at the old file predicts
the differences, which are mostly addresses that moved, and all goes through Zstandard.

## Merge

```zig
var r = try delta.text.merge(gpa, base, ours, theirs, .{ .style = .zdiff3, .ours = "main", .theirs = "topic" });
```

Styles `merge`, `diff3` and `zdiff3`; `.favor` for ours, theirs or both; marker size and
labels. `r.conflicts` is 0 if nobody has to look at it. Lines are compared by
`zig_core_utils/zdiff`.

## zdelta

```sh
zdelta diff OLD NEW PATCH
zdelta apply --sha256 HASH OLD PATCH NEW     # PATCH may be -, or one of bsdiff
zdelta apply --max-size BYTES OLD PATCH NEW  # 64 GiB without it
zdelta info PATCH
zdelta merge --diff3 OURS BASE THEIRS        # as git merge-file
```

`diff` applies each patch before it writes it. Results appear under their name only when they
are whole and right.

## Tests and details

`zig build test` runs the tests.

- [How it is tested, and against what](docs/TESTING.md)
- [What the audit covered](AUDIT.md)

## Not supported

- Making patches for bsdiff, and reading other formats (VCDIFF, courgette, git's pack deltas).
- Files larger than memory when a patch is made: it needs about seven times the old file, and up to
  100 MiB more (819 MiB for node above), and the old file must be smaller than 4 GiB. Applying
  has no such limit.
- Applying in place, over the old file.
- Looking into compressed files or archives: patches between those are about as large as the
  new file.
- Permissions, owners and names: `zdelta apply` makes a file with default permissions.
- bzip2 as a general decoder: one stream, no "randomised" blocks of bzip2 before 0.9.5.
- Merging binary files, renames and whole trees; `merge` drivers and attributes.
