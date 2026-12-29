# zig_acpi

`zig_acpi` reads and runs ACPI's bytecode (AML) in pure Zig: it loads a machine's DSDT and SSDTs,
builds the tree of names in them, and evaluates methods.

It is written from the ACPI specification 6.5. Where that leaves a choice, it does what ACPICA does,
because tables are tested against it. There is no OS call, no libc and no C in it, and the library
compiles for x86_64 and aarch64 freestanding. It touches no hardware: memory, ports, PCI
configuration and time come from functions that the embedder gives.

**Not there yet:** `Load`, `LoadTable` and `Unload` (`error.NotSupported`), general purpose events,
the embedded controller, and fields of buffer access (SMBus, IPMI, GenericSerialBus).

```sh
zig build                  # zig-out/bin/acpi, and the freestanding check
zig build test             # every suite: load, run, hostile
zig-out/bin/acpi DSDT.aml SSDT.aml        # the names in table files
zig-out/bin/acpi -e '\_S5_' DSDT.aml       # a value; every access is printed, none is made
python3 -I tools/compare.py zig-out/bin/acpi ACPIEXEC DSDT.aml[,SSDT.aml...] ...
python3 -I tools/values.py zig-out/bin/acpi ACPIEXEC DSDT.aml[,SSDT.aml...] ...
python3 -I tools/mutate.py ZIG            # mutation tests (MUTATIONS.md)
```

## Using it

```zig
var acpi: Interpreter = try .init(gpa, .{}, .{ .read = read, .write = write, .now = now });
defer acpi.deinit();
try acpi.load(dsdt, .nothing);            // the DSDT first
for (ssdts) |t| acpi.load(t, .nothing) catch |e| log(e);
for (acpi.problems[0..@min(acpi.problem_count, acpi.problems.len)]) |p| log(p);

var start: acpi_lib.start.Start = .{ .i = &acpi };
while (true) switch (try start.run()) {   // \_INI, _REG, then _STA and _INI of every device
    .done => break,
    .again => |t| sleepUntil(t),
};
const s5 = try acpi.space.find(acpi.space.root, .{ .from_root = true, .segments = "_S5_" });
const v = try acpi.evaluate(s5, &.{}, .nothing);
defer acpi.drop(v);
```

`evaluate` is for what does not sleep. Otherwise `begin`, then `run` until it says `.done`; when it
says `.again`, call it at that time. It never waits itself. One evaluation runs at a time, and locks
and events are for that one alone: a wait for an event that nobody can signal is an error.

What an evaluation may do is said with each call:

| `Touch` | |
|---|---|
| `.nothing` | no region at all |
| `.reads` | regions are read. A field behind an index or a bank needs a write first, and is refused |
| `.all` | regions are read and written |

`start.pci` tells which device a region of PCI configuration belongs to. A table whose length or
checksum is wrong is refused. A broken term inside a good table is left out, with the rest of its
block if its end cannot be known; everything else stays. An evaluation that fails gives an error,
`failed` says where, and its locks are given back.

`resource.List` walks what `_CRS` returns: I2C connections, GPIO interrupts and extended interrupts are taken
apart, the rest is named by its first byte.

To learn what a table says on a machine that must not be changed, put a `Shadow` between the interpreter and
your `Host`, and evaluate with `.all`. Writes stay in it, and later reads see them. Only memory and PCI
configuration are read; `plain` says what is memory. A read of a port or a device's register ends the
evaluation, so what the method had not set by then is not set: take the results as a claim, and check it.

```zig
var shadow: acpi_lib.Shadow = .{ .gpa = gpa, .machine = .{ .read = read }, .plain = isMemory, .said = log };
var acpi: Interpreter = try .init(gpa, .{}, shadow.of());
```

## Tables are not trusted

Nothing recurses: blocks, calls and waiting operators lie on a stack in the given memory. Each limit
(`Limits`) ends the loading or the evaluation with an error, and what was made by then stays usable:

| limit | default |
|---|---|
| `memory`, bytes out at one time | 16 MiB |
| `names` | 65,536 |
| `depth`, blocks, calls and operators inside each other | 1024 |
| `steps` of one table or evaluation; accesses, searching and filling memory count, too | 10,000,000 |
| `size` of one buffer in bytes, or one package in elements | 1,048,576 |
| `wait_ns`, sleeping in one evaluation | 60 s |

An access outside its region is refused before the embedder sees it. Which addresses a region may
have is for the embedder to decide: `read` and `write` may refuse any.

## Where it differs from ACPICA

- `CopyObject` replaces data and methods only. ACPICA lets it replace a region or a mutex, too,
  which others may hold on to.
- Errors have fewer names: a string's end and a buffer's are both `OutOfRange`.
- `_REG` is not called for regions that a method makes while it runs.

## How it is checked

ACPICA's `acpiexec` (20261217) is the judge. `tools/compare.py` asks both for the names of the same
tables, and `tools/values.py` for what every name and every method without arguments gives:

| tables | names | values |
|---|---|---|
| `tables/kinds.asl`, `tables/run.asl`: one of each kind, a method for each rule | 40 | 75 |
| QEMU `q35` | 277 | 163 |
| QEMU `pc` | 354 | 185 |
| QEMU `virt`, DSDT and SSDT | 250 | 183 |

All are the same, but for seven methods in `run.asl` that are not asked, as they are refused here on
purpose or never end there. QEMU's tables were dumped from the memory of running machines of QEMU
11.1.4 (`virt` with edk2).

Of ACPICA's own test suite, which is not part of this repository, 492 of 668 tables give the same
results in all their 1252 tests. For 82 the judge says nothing; 94 differ. Those that were
looked at differ for `Load`, for the names of errors, for `CopyObject`, and for a test that wants a
`Stall` of 63 µs to last 99 µs, which with a clock that is exact it does not.

`src/test_hostile.zig` loads tables cut at every byte, loads and runs tables with bytes changed at
random, lets memory end at every allocation, and has a table for each limit. It has not been tried
on a physical machine's tables.
