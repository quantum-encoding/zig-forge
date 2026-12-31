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
  such step. `tools/cost.zig` times 117 hostile one-line scripts under a fixed budget.
- The memory limit covers everything the runtime allocates. Passing it ends the script with
  `error.OutOfMemory`, which it cannot catch; so does a regular expression whose backtracking
  needs more. The runtime stays sound and can be used again or destroyed.
- JavaScript calls do not recurse on the native stack. Native recursion (parser, compiler,
  callbacks, proxies) is checked against `native_stack` and throws a RangeError.
- Compiled bytecode is verified before it runs: every instruction must see one consistent
  stack depth on every path.
- BigInts are capped at 2^20 bits, strings at 2^29 - 24 units, buffers below 2^32 - 1 bytes.

## Intl

`Intl` (ECMA-402) has `Collator`, `DateTimeFormat`, `DisplayNames`, `ListFormat`, `Locale`,
`NumberFormat`, `PluralRules`, `RelativeTimeFormat` and `Segmenter`, and the `toLocale*` methods
and `localeCompare` use them. Its data is English:

- Locales are `en`, `en-US` and `en-GB`. Any other well-formed locale gives `en-US`, never an
  error, and `resolvedOptions()` and `supportedLocalesOf()` say so. The keywords `hc`, `kn` and
  `kf` of a tag such as `en-US-u-hc-h23` are followed.
- Dates use the Gregorian calendar, numbers the digits 0 to 9.
- Named time zones follow the rule now in force in the IANA database (2026f) for all dates, so
  a date before a zone's last change of rules can be off by an hour. Local time comes from the
  host. `tools/gen_zones.py` writes the table.
- `Collator` orders by letters, then accents, then capitals; beyond Latin letters it goes by
  code point, not by the Unicode collation tables.
- `Segmenter` follows UAX #29 without dictionaries: Chinese and Japanese words come out letter
  by letter.
- Names of languages, regions, scripts and currencies are there for the common ones; others
  give their code.

`src/intl/anchors.txt` holds what ICU 79 answers to some 330 expressions, written by
`tools/intl.js`; the tests compare the engine with it.

## Not supported

- Proper tail calls.
- Anything after ES2023: iterator helpers, Set methods, `v`-flag and modifier regular
  expressions, resizable buffers, `Array.fromAsync`,
  `Promise.withResolvers`, `using`, Temporal.
- Languages other than English in `Intl`: see above. `Intl.DurationFormat` is missing.
- Blocking `Atomics.wait` and agents: a runtime is single-threaded.
- `Error.prototype.stack`.

## Tests

`zig build test` runs the unit and containment tests and compiles the engine for
x86_64-freestanding and aarch64-freestanding. The checks below are run separately.

### test262

The suite is <https://github.com/tc39/test262> at commit
`3bdf15a6e251c469fea90cc613486b84272785a7` (GitHub's tarball of it has sha256
`85e9e9fecb4ccfcb45271d563a928643750b6b6a556a97d8571f934999956dd6`).

```sh
zig build worker -Doptimize=ReleaseSafe -p zig-out/safe
python3 -I tools/test262.py <test262 dir> zig-out/safe/bin/test262-worker [--stress]
```

A file counts once and passes only if it passes in every mode it applies to (sloppy, strict,
module). `staging/` is not run. `test262/skip.txt` lists the skipped features with reasons: all
but tail calls are newer than ES2023, or ECMA-402. `test262/failures.txt` lists the known
failures; the runner rejects any other failure and will not let the list grow.

Recorded 30 Dec 2026 on Apple silicon, macOS 27: 49188 files, 40806 pass, 12 fail, 8370 skip. The 12
failures use the ES2024 `v` flag without declaring the feature.

`--intl` runs `intl402/` instead, without `Temporal` and `DurationFormat`. Recorded 31 Dec 2026 on
x86_64 Linux: 1255 files, 981 pass, 124 fail, 150 skip. `test262/intl402.txt` lists the failures,
each with its reason; most ask for a language other than English.

With `--stress`, which collects garbage at every allocation and fills freed memory with a
pattern that traps, the result was the same on 25 Dec 2026: 40716 pass, 12 fail (run with
`--timeout 120`: two files that decode a million characters one by one are slow this way). The files on
modules, `import()` and `JSON` ran this way on 30 Dec 2026: 1375 pass, none fail.

<details><summary>Per directory</summary>

| directory | pass | fail | skip |
|---|---|---|---|
| annexB/built-ins | 201 | 0 | 28 |
| annexB/language | 845 | 0 | 0 |
| built-ins/AbstractModuleSource | 0 | 0 | 8 |
| built-ins/AggregateError | 25 | 0 | 0 |
| built-ins/Array | 2913 | 0 | 181 |
| built-ins/ArrayBuffer | 84 | 0 | 138 |
| built-ins/ArrayIteratorPrototype | 28 | 0 | 0 |
| built-ins/AsyncDisposableStack | 0 | 0 | 104 |
| built-ins/AsyncFromSyncIteratorPrototype | 38 | 0 | 0 |
| built-ins/AsyncFunction | 18 | 0 | 0 |
| built-ins/AsyncGeneratorFunction | 23 | 0 | 0 |
| built-ins/AsyncGeneratorPrototype | 48 | 0 | 0 |
| built-ins/AsyncIteratorPrototype | 4 | 0 | 9 |
| built-ins/Atomics | 204 | 0 | 194 |
| built-ins/BigInt | 77 | 0 | 0 |
| built-ins/Boolean | 51 | 0 | 0 |
| built-ins/DataView | 477 | 0 | 83 |
| built-ins/Date | 606 | 0 | 8 |
| built-ins/DisposableStack | 0 | 0 | 93 |
| built-ins/Error | 46 | 0 | 47 |
| built-ins/FinalizationRegistry | 47 | 0 | 0 |
| built-ins/Function | 508 | 0 | 1 |
| built-ins/GeneratorFunction | 23 | 0 | 0 |
| built-ins/GeneratorPrototype | 61 | 0 | 0 |
| built-ins/Infinity | 6 | 0 | 0 |
| built-ins/Iterator | 5 | 0 | 718 |
| built-ins/JSON | 145 | 0 | 21 |
| built-ins/Map | 158 | 0 | 49 |
| built-ins/MapIteratorPrototype | 11 | 0 | 0 |
| built-ins/Math | 312 | 0 | 15 |
| built-ins/NaN | 6 | 0 | 0 |
| built-ins/NativeErrors | 94 | 0 | 0 |
| built-ins/Number | 340 | 0 | 0 |
| built-ins/Object | 3388 | 0 | 27 |
| built-ins/Promise | 626 | 0 | 110 |
| built-ins/Proxy | 310 | 0 | 1 |
| built-ins/Reflect | 153 | 0 | 0 |
| built-ins/RegExp | 1508 | 12 | 377 |
| built-ins/RegExpStringIteratorPrototype | 17 | 0 | 0 |
| built-ins/Set | 198 | 0 | 186 |
| built-ins/SetIteratorPrototype | 11 | 0 | 0 |
| built-ins/ShadowRealm | 0 | 0 | 64 |
| built-ins/SharedArrayBuffer | 61 | 0 | 44 |
| built-ins/String | 1231 | 0 | 7 |
| built-ins/StringIteratorPrototype | 7 | 0 | 0 |
| built-ins/SuppressedError | 0 | 0 | 22 |
| built-ins/Symbol | 92 | 0 | 6 |
| built-ins/Temporal | 0 | 0 | 4628 |
| built-ins/ThrowTypeError | 14 | 0 | 0 |
| built-ins/TypedArray | 1231 | 0 | 222 |
| built-ins/TypedArrayConstructors | 728 | 0 | 16 |
| built-ins/Uint8Array | 0 | 0 | 70 |
| built-ins/WeakMap | 102 | 0 | 39 |
| built-ins/WeakRef | 29 | 0 | 0 |
| built-ins/WeakSet | 85 | 0 | 0 |
| built-ins/decodeURI | 55 | 0 | 0 |
| built-ins/decodeURIComponent | 56 | 0 | 0 |
| built-ins/encodeURI | 31 | 0 | 0 |
| built-ins/encodeURIComponent | 31 | 0 | 0 |
| built-ins/eval | 10 | 0 | 0 |
| built-ins/global | 29 | 0 | 0 |
| built-ins/isFinite | 15 | 0 | 0 |
| built-ins/isNaN | 15 | 0 | 0 |
| built-ins/parseFloat | 54 | 0 | 0 |
| built-ins/parseInt | 55 | 0 | 0 |
| built-ins/undefined | 8 | 0 | 0 |
| harness | 119 | 0 | 0 |
| language/arguments-object | 263 | 0 | 0 |
| language/asi | 102 | 0 | 0 |
| language/block-scope | 145 | 0 | 0 |
| language/comments | 52 | 0 | 0 |
| language/computed-property-names | 48 | 0 | 0 |
| language/destructuring | 18 | 0 | 1 |
| language/directive-prologue | 62 | 0 | 0 |
| language/eval-code | 347 | 0 | 0 |
| language/export | 3 | 0 | 0 |
| language/expressions | 10826 | 0 | 415 |
| language/function-code | 217 | 0 | 0 |
| language/future-reserved-words | 55 | 0 | 0 |
| language/global-code | 42 | 0 | 0 |
| language/identifier-resolution | 14 | 0 | 0 |
| language/identifiers | 268 | 0 | 0 |
| language/import | 16 | 0 | 113 |
| language/keywords | 25 | 0 | 0 |
| language/line-terminators | 41 | 0 | 0 |
| language/literals | 453 | 0 | 83 |
| language/module-code | 594 | 0 | 7 |
| language/punctuators | 11 | 0 | 0 |
| language/reserved-words | 27 | 0 | 0 |
| language/rest-parameters | 21 | 0 | 0 |
| language/source-text | 1 | 0 | 0 |
| language/statementList | 80 | 0 | 0 |
| language/statements | 9222 | 0 | 235 |
| language/types | 113 | 0 | 0 |
| language/white-space | 67 | 0 | 0 |
| **total** | 40806 | 12 | 8370 |

</details>

### Other checks

- `tools/differ.py` builds programs from a grammar (`tools/differ.js`) whose callbacks change
  the arrays, maps and objects being worked on, and compares every result with Node's and
  QuickJS's. Results: `AUDIT.md`.
- `tools/compare_numbers.py` compares number formatting and parsing with Node: 265188 results
  over random bit patterns and edge values, none different from Node v26.15.1.
- `tools/fuzz.zig` mutates scripts, modules, patterns and JSON under random memory,
  instruction and stack limits: 78972 cases on this engine and 295824 before the work on speed,
  no crash and no leak.
- `tools/mutate.py` breaks one rule at a time: 101 of 101 noticed, see `MUTATIONS.md`.

## Speed

User time against QuickJS 2026-06-04 (its own Makefile, `-O2 -flto`), both without a JIT: on
average 1.30 times QuickJS's over 26 small kernels and 1.43 times over 8 Octane programs
(geometric means; below 1 is faster than QuickJS). Before inline caches and the fast loop it was
4.5 and 3.5. Slowest: `bigint`, `prop_poly` (a site that sees several shapes) and typed arrays.

Recorded 25 Dec 2026 on a rented 8-core x86_64 machine (AMD EPYC 7B12), ReleaseFast, the best of
5 runs. Times on such a machine vary by some 10% from run to run.

```sh
zig build -Doptimize=ReleaseFast
python3 -I tools/bench/bench.py --runs 5 --octane <octane dir> zig-out/bin/zig-js-run <qjs>
```

<details><summary>Per script</summary>

| script | zig_js ms | QuickJS ms | ratio |
|---|---:|---:|---:|
| loop | 418 | 273 | 1.53 |
| float | 237 | 201 | 1.18 |
| call | 182 | 180 | 1.01 |
| fib | 135 | 145 | 0.93 |
| closure | 160 | 170 | 0.94 |
| prop_get | 168 | 120 | 1.40 |
| prop_set | 139 | 121 | 1.15 |
| prop_poly | 340 | 129 | 2.63 |
| method | 268 | 300 | 0.89 |
| global | 88 | 68 | 1.28 |
| alloc | 195 | 304 | 0.64 |
| construct | 289 | 345 | 0.84 |
| array_get | 200 | 102 | 1.96 |
| array_push | 232 | 125 | 1.86 |
| array_hof | 97 | 67 | 1.45 |
| typed | 240 | 104 | 2.31 |
| sort | 287 | 152 | 1.89 |
| concat | 118 | 137 | 0.86 |
| chars | 282 | 154 | 1.83 |
| regexp | 15 | 16 | 0.91 |
| map | 125 | 75 | 1.67 |
| json | 350 | 571 | 0.61 |
| forof | 64 | 49 | 1.30 |
| generator | 88 | 66 | 1.33 |
| exceptions | 24 | 18 | 1.31 |
| Octane richards | 288 | 253 | 1.14 |
| Octane deltablue | 378 | 335 | 1.13 |
| Octane crypto | 171 | 129 | 1.32 |
| Octane raytrace | 731 | 344 | 2.13 |
| Octane earley-boyer | 169 | 140 | 1.21 |
| Octane regexp | 774 | 494 | 1.57 |
| Octane splay | 1665 | 985 | 1.69 |
| Octane navier-stokes | 231 | 151 | 1.53 |
| bigint | 32 | 11 | 2.97 |

</details>

## Data

`src/unicode_tables.zig` and `src/unicode.bin` are generated from the Unicode Character
Database 17.0.0 by `tools/gen_unicode.py`, which refuses input whose sha256 differs from the
list it carries.

The names, symbols and patterns in `src/intl` were typed by hand, not generated from a CLDR file,
and then corrected against what ICU answers, so they say what CLDR's English says.
`src/intl/anchors.txt` is the output of ICU 79 with CLDR 49 data, taken through Node.

All of this counts as Unicode data here, under the licence in `UNICODE-LICENSE.txt`.
`src/intl/zones.txt` comes from the IANA time zone database, which is in the public domain.
