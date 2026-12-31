# zig_js

An embeddable ECMAScript 2023 engine in pure Zig: parser, bytecode compiler, interpreter,
garbage collector and standard library, with memory, stack and instruction limits and no
access to files, network, clock or randomness beyond what the host passes in.

There is no JIT. Correctness and containment come before speed.

**Status:** audited, see `AUDIT.md`; not in the forge's promoted table. This file states only
what has been run.

## Embedding

```zig
const js = @import("zig_js");

const rt = try js.Runtime.create(allocator, .{
    .memory_limit = 64 << 20,        // bytes, everything included
    .instruction_limit = 50_000_000, // work units, native loops included
    .native_stack = 512 << 10,       // must be well under the thread's stack
    .hash_seed = random_u32,         // against scripts that aim for hash collisions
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

An embedder with objects of its own, such as a browser's document, has these besides:

- `js.HostClass`: a native object's class, with `finalize`, `trace` (what it keeps alive) and
  `exotic`, for properties the object answers for itself, such as the elements of a live list.
- `Host.roots` and `Host.marked`: the host's part in a collection. Cycles that lead through
  the host's own structures are collected like any other.
- `Host.import_module`: `import()` that waits for the network; `js.module.finishImport`
  settles it. `Host.import_meta` fills in `import.meta`.

## Containment

- Every bytecode instruction charges the instruction budget, and native work charges in
  proportion to its size: loops, copies, allocation, garbage collection, compiling, regular
  expressions, BigInt arithmetic. When the budget runs out, or `interrupt` returns true, the
  script ends with `error.Terminated`. Work that cannot stop half-way (one collection, one
  BigInt operation, one copy) is charged before or after it, so a script can overrun by one
  such step. `tools/cost.zig` times 163 hostile one-line scripts under a fixed budget.
- The memory limit covers everything the runtime allocates. Passing it ends the script with
  `error.OutOfMemory`, which it cannot catch; so does a regular expression whose backtracking
  needs more. The runtime stays sound and can be used again or destroyed.
- JavaScript calls do not recurse on the native stack. Native recursion (parser, compiler,
  callbacks, proxies) is checked against `native_stack` and throws a RangeError.
- Compiled bytecode is verified before it runs: every instruction must see one consistent
  stack depth on every path.
- BigInts are capped at 2^20 bits, strings at 2^29 - 24 units, buffers below 2^32 - 1 bytes.

## Intl

`Intl` (ECMA-402) works in English: `en`, `en-US` and `en-GB`. Any other well-formed locale
gives `en-US`, never an error. See [its limits](docs/INTL.md).

## Tests and details

`zig build test` runs the tests.

- [How it is tested, and against what](docs/TESTING.md)
- [Speed](docs/SPEED.md)
- [What `Intl` does](docs/INTL.md)
- [What the audit covered](AUDIT.md)

## Not supported

- Proper tail calls.
- Of what came after ES2023: `Array.fromAsync`, `using`, `JSON.rawJSON`, `Math.sumPrecise`,
  `Atomics.pause` and `waitAsync`, `Iterator.concat`, Temporal. The rest is there: `Iterator` and its
  helpers, the Set methods, `groupBy`, `Promise.withResolvers` and `Promise.try`, `getOrInsert`,
  buffers that change their size, `transfer`, `Float16Array`, `Uint8Array` to and from base64 and
  hex, regular expressions with the `v` flag, modifiers and names used twice, `RegExp.escape` and
  `Error.isError`.
- Languages other than English in `Intl`, and `Intl.DurationFormat`.
- Blocking `Atomics.wait` and agents: a runtime is single-threaded.
- `Error.prototype.stack`.

## Data

`src/unicode_tables.zig` and `src/unicode.bin` are generated from the Unicode Character
Database 17.0.0 by `tools/gen_unicode.py`, which refuses input whose sha256 differs from the
list it carries.

The names, symbols and patterns in `src/intl` were typed by hand, not generated from a CLDR file,
and then corrected against what ICU answers, so they say what CLDR's English says.
`src/intl/anchors.txt` is the output of ICU 79 with CLDR 49 data, taken through Node.

All of this counts as Unicode data here, under the licence in `UNICODE-LICENSE.txt`.
`src/intl/zones.txt` comes from the IANA time zone database, which is in the public domain.
