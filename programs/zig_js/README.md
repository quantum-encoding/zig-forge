# zig_js

An embeddable ECMAScript 2023 engine in pure Zig: parser, bytecode compiler, interpreter,
garbage collector and standard library, with memory, stack and instruction limits and no
access to files, network, clock or randomness beyond what the host passes in.

There is no JIT. Correctness and containment come before speed.

**Status: in development.** Not audited, not in the forge's promoted table, and not yet run
over the whole of test262. This file states only what has been run.

## Embedding

```zig
const js = @import("zig_js");

const rt = try js.Runtime.create(allocator, .{
    .memory_limit = 64 << 20,        // bytes, everything included
    .instruction_limit = 50_000_000, // work units, native loops included
    .native_stack = 512 << 10,       // must be well under the thread's stack
});
defer rt.destroy();

rt.enter();                          // values returned below stay alive until leave()
defer rt.leave();
const v = js.evalScript(rt, "[1,2,3].map(x => x * x).join()") catch |e| switch (e) {
    error.Throw => ...,              // rt.exception holds the thrown value
    error.OutOfMemory, error.Terminated => ..., // limits: scripts cannot catch these
};
try rt.runJobs();                    // promise reactions run only when the host asks
```

`js.Host` holds the capabilities, each optional: `now`, `tz_offset`, `random`, `interrupt`,
`load_module`, `rejection`. With none set, `Date` stands at the epoch in UTC, `Math.random`
uses a fixed seed, and every `import` fails.

## Containment

- Every bytecode instruction and every native loop charges the instruction budget; when it
  runs out, or `interrupt` returns true, the script ends with `error.Terminated`.
- JavaScript calls do not recurse on the native stack. Native recursion (parser, compiler,
  callbacks, proxies) is checked against `native_stack` and throws a RangeError.
- Compiled bytecode is verified before it runs: every instruction must see one consistent
  stack depth on every path.
- BigInts are capped at 2^20 bits, strings at 2^29 - 24 units, buffers below 2^32 - 1 bytes.

## Not supported

- Proper tail calls.
- Anything after ES2023: iterator helpers, Set methods, `v`-flag and modifier regular
  expressions, resizable buffers, import attributes and JSON modules, `Array.fromAsync`,
  `Promise.withResolvers`, `using`, Temporal.
- ECMA-402 (`Intl`): the `toLocale*` methods ignore locales.
- Blocking `Atomics.wait` and agents: a runtime is single-threaded.
- `Error.prototype.stack`.

## Tests

`zig build test` runs the unit tests. test262 is driven separately, against a checkout of
<https://github.com/tc39/test262> at commit `3bdf15a6e251c469fea90cc613486b84272785a7`:

```sh
zig build worker -Doptimize=ReleaseSafe -p zig-out/safe
python3 -I tools/test262.py <test262 dir> zig-out/safe/bin/test262-worker
```

`test262/skip.txt` lists the skipped features with reasons. `intl402/` and `staging/` are not
run.

## Data

`src/unicode_tables.zig` and `src/unicode.bin` are generated from the Unicode Character
Database 17.0.0 by `tools/gen_unicode.py`, which refuses input whose sha256 differs from the
list it carries. Unicode data is under the licence in `UNICODE-LICENSE.txt`.
