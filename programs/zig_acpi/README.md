# zig_acpi

`zig_acpi` reads ACPI's bytecode (AML) in pure Zig: it loads a machine's DSDT and SSDTs and builds
the tree of names in them, with their numbers, strings, packages, regions and fields.

It is written from the ACPI specification 6.5. There is no OS call, no libc and no C in it, and the
library compiles for x86_64 and aarch64 freestanding. It touches no hardware.

**It does not run methods yet.** Code that a table runs while it is loaded works for constants,
arithmetic, comparisons, `If` and `Else`; a term that needs more is left out, and said.

```sh
zig build                  # zig-out/bin/acpi, and the freestanding check
zig build test             # every suite: load, hostile
zig-out/bin/acpi DSDT.aml SSDT.aml        # the names in table files
python3 -I tools/compare.py zig-out/bin/acpi ACPIEXEC DSDT.aml[,SSDT.aml...] ...
python3 -I tools/mutate.py ZIG            # mutation tests (MUTATIONS.md)
```

## Using it

```zig
var acpi: Interpreter = try .init(gpa, .{});
defer acpi.deinit();
try acpi.load(dsdt);                      // the DSDT first
for (ssdts) |t| acpi.load(t) catch |e| log(e);
for (acpi.problems[0..@min(acpi.problem_count, acpi.problems.len)]) |p| log(p);
const s5 = try acpi.space.find(acpi.space.root, .{ .from_root = true, .segments = "_S5_" });
```

A table whose length or checksum is wrong is refused. A broken term inside a good table is left
out, with the rest of its block if its end cannot be known; everything else stays.

## Tables are not trusted

Nothing recurses: blocks and waiting operators lie on a stack in the given memory. Each limit
(`Limits`) ends the loading with an error, and what was made by then stays usable:

| limit | default |
|---|---|
| `memory`, bytes out at one time | 16 MiB |
| `names` | 65,536 |
| `depth`, blocks and operators inside each other | 256 |
| `steps` for one table; searching and filling memory count by their size | 10,000,000 |
| `size` of one buffer in bytes, or one package in elements | 1,048,576 |

## How it is checked

ACPICA's `acpiexec` is the judge: `tools/compare.py` asks both for the names of the same tables,
and compares their order, kinds and values. The tables of QEMU's `q35`, `pc` and `virt` machines
and `tables/kinds.asl`, which has one of each kind, give the same names. So do the tables of
ACPICA's own test suite that run no code while they are loaded; the suite is not part of this
repository.

`src/test_hostile.zig` loads tables cut at every byte, tables with bytes changed at random, and
one table for each limit. It has not been tried on a physical machine's tables.
