# wasm_runtime

An interpreter for WebAssembly 2.0 without SIMD: it validates a module, then runs it within limits that the host sets.

```zig
const wasm = @import("wasm_runtime");

var module = try wasm.parse(allocator, bytes); // decodes and validates; keeps slices of `bytes`
defer module.deinit();

var instance = try wasm.Instance.initOptions(allocator, &module, .{
    .limits = .{ .fuel = 1_000_000_000, .memory_pages = 256 },
});
defer instance.deinit();

const sum = try instance.call("add", &.{ .{ .i32 = 2 }, .{ .i32 = 3 } });
```

`zig build` makes the command `wasm`:

```
wasm run [--fuel N] [--memory MiB] module.wasm [args...]
wasm info module.wasm
wasm validate module.wasm
```

## Limits

| `Limits` | Default | When it is reached |
|---|---|---|
| `fuel` | none | `error.OutOfFuel` |
| `memory_pages` | 4096 (256 MiB) | `error.MemoryLimit` at the start, -1 from `memory.grow` |
| `table_entries`, of all tables | 1,000,000 | `error.TableLimit` at the start, -1 from `table.grow` |
| `stack_slots`, of 8 bytes, for parameters, locals and operands | 1,048,576 | `error.StackOverflow` |
| `call_depth` | 10,000 | `error.CallStackExhaustion` |

**Without `fuel` a guest that loops never comes back.** An instruction costs one unit, and one more for each 64 bytes that it moves or clears. Set `instance.fuel` anew before a call to give each call its own.

A module may have 64 MiB, and as many functions, locals and so on as the WebAssembly JavaScript Interface lets engines take (`core/binary.zig`). Decoding needs up to 19 times the module's size in memory.

## Imports

- Functions: `instance.import_resolver` gets the two names and the arguments. A result of another type than the import's is `error.HostResultMismatch`. One without a resolver is `error.UnknownImport` when it is called.
- Globals: `Options.globals`, in the order of the imports. A missing one is `error.UnknownImport`.
- A memory or table is made by the instance as the import declares it; the host finds it in `instance.memories` and `instance.tables`.

The start function runs before the first call, or by `instance.start()`, so that the resolver can be set before.

## WASI

`WasiInstance` has these functions of preview 1: `fd_read`, `fd_write` (standard streams only), `fd_close`, `args_get`, `args_sizes_get`, `environ_get`, `environ_sizes_get`, `clock_time_get`, `random_get`, `proc_exit`. All others answer ENOSYS. There are no files and no directories, by path or by descriptor. A program built with a WASI libc may need more than this to start.

`fd_read` waits as long as its input does; fuel does not end that.

## Not there

SIMD, threads, linking modules to one another, a compiler to machine code, and all that came after 2.0 (garbage collection, exceptions, tail calls, 64-bit memory, several memories).

## Tests

`zig build test` runs the unit tests and the specification's test suite (`test/spec-2.0.tar.gz`, tag `wg-2.0`, converted by wabt's `wast2json`; Apache 2.0). [AUDIT.md](AUDIT.md) says what else was run, [MUTATIONS.md](MUTATIONS.md) what the tests notice.
