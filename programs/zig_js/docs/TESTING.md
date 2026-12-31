# How zig_js is tested

`zig build test` runs the unit and containment tests and compiles the engine for
x86_64-freestanding and aarch64-freestanding. The checks below are run separately.

## test262

The suite is <https://github.com/tc39/test262> at commit
`3bdf15a6e251c469fea90cc613486b84272785a7` (GitHub's tarball of it has sha256
`85e9e9fecb4ccfcb45271d563a928643750b6b6a556a97d8571f934999956dd6`).

```sh
zig build worker -Doptimize=ReleaseSafe -p zig-out/safe
python3 -I tools/test262.py <test262 dir> zig-out/safe/bin/test262-worker [--stress]
```

A file counts once and passes only if it passes in every mode it applies to (sloppy, strict,
module). `staging/` is not run. `test262/skip.txt` lists the skipped features with reasons: all
but tail calls are newer than ES2023, or ECMA-402; the README names those that are missing. `test262/failures.txt` lists the known
failures; the runner rejects any other failure and will not let the list grow.

Recorded 31 Dec 2026 on Apple silicon, macOS 27: 49188 files, 42682 pass, none fail, 6506 skip.

`--intl` runs `intl402/` instead, without `Temporal` and `DurationFormat`. Recorded 31 Dec 2026 on
Apple silicon: 1255 files, 981 pass, 124 fail, 150 skip. `test262/intl402.txt` lists the failures,
each with its reason; most ask for a language other than English.

With `--stress`, which collects garbage at every allocation and fills freed memory with a
pattern that traps, the result was the same on 25 Dec 2026: 40716 pass, 12 fail (run with
`--timeout 120`: two files that decode a million characters one by one are slow this way). The files on
modules, `import()` and `JSON` ran this way on 30 Dec 2026: 1375 pass, none fail. Those on `Iterator`,
`Promise`, `Map`, `Set`, `Object.groupBy`, `RegExp`, `DataView`, `ArrayBuffer` and `Uint8Array` did on
31 Dec 2026: 4443 pass, none fail.

<details><summary>Per directory</summary>

| directory | pass | fail | skip |
|---|---|---|---|
| annexB/built-ins | 202 | 0 | 27 |
| annexB/language | 845 | 0 | 0 |
| built-ins/AbstractModuleSource | 0 | 0 | 8 |
| built-ins/AggregateError | 25 | 0 | 0 |
| built-ins/Array | 2995 | 0 | 99 |
| built-ins/ArrayBuffer | 193 | 0 | 29 |
| built-ins/ArrayIteratorPrototype | 28 | 0 | 0 |
| built-ins/AsyncDisposableStack | 0 | 0 | 104 |
| built-ins/AsyncFromSyncIteratorPrototype | 38 | 0 | 0 |
| built-ins/AsyncFunction | 18 | 0 | 0 |
| built-ins/AsyncGeneratorFunction | 23 | 0 | 0 |
| built-ins/AsyncGeneratorPrototype | 48 | 0 | 0 |
| built-ins/AsyncIteratorPrototype | 4 | 0 | 9 |
| built-ins/Atomics | 217 | 0 | 181 |
| built-ins/BigInt | 77 | 0 | 0 |
| built-ins/Boolean | 51 | 0 | 0 |
| built-ins/DataView | 549 | 0 | 11 |
| built-ins/Date | 606 | 0 | 8 |
| built-ins/DisposableStack | 0 | 0 | 93 |
| built-ins/Error | 58 | 0 | 35 |
| built-ins/FinalizationRegistry | 47 | 0 | 0 |
| built-ins/Function | 509 | 0 | 0 |
| built-ins/GeneratorFunction | 23 | 0 | 0 |
| built-ins/GeneratorPrototype | 61 | 0 | 0 |
| built-ins/Infinity | 6 | 0 | 0 |
| built-ins/Iterator | 451 | 0 | 272 |
| built-ins/JSON | 145 | 0 | 21 |
| built-ins/Map | 207 | 0 | 0 |
| built-ins/MapIteratorPrototype | 11 | 0 | 0 |
| built-ins/Math | 317 | 0 | 10 |
| built-ins/NaN | 6 | 0 | 0 |
| built-ins/NativeErrors | 94 | 0 | 0 |
| built-ins/Number | 340 | 0 | 0 |
| built-ins/Object | 3415 | 0 | 0 |
| built-ins/Promise | 647 | 0 | 89 |
| built-ins/Proxy | 310 | 0 | 1 |
| built-ins/Reflect | 153 | 0 | 0 |
| built-ins/RegExp | 1887 | 0 | 10 |
| built-ins/RegExpStringIteratorPrototype | 17 | 0 | 0 |
| built-ins/Set | 384 | 0 | 0 |
| built-ins/SetIteratorPrototype | 11 | 0 | 0 |
| built-ins/ShadowRealm | 0 | 0 | 64 |
| built-ins/SharedArrayBuffer | 105 | 0 | 0 |
| built-ins/String | 1238 | 0 | 0 |
| built-ins/StringIteratorPrototype | 7 | 0 | 0 |
| built-ins/SuppressedError | 0 | 0 | 22 |
| built-ins/Symbol | 92 | 0 | 6 |
| built-ins/Temporal | 0 | 0 | 4628 |
| built-ins/ThrowTypeError | 14 | 0 | 0 |
| built-ins/TypedArray | 1445 | 0 | 8 |
| built-ins/TypedArrayConstructors | 736 | 0 | 8 |
| built-ins/Uint8Array | 68 | 0 | 2 |
| built-ins/WeakMap | 141 | 0 | 0 |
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
| language/destructuring | 19 | 0 | 0 |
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
| language/literals | 536 | 0 | 0 |
| language/module-code | 597 | 0 | 4 |
| language/punctuators | 11 | 0 | 0 |
| language/reserved-words | 27 | 0 | 0 |
| language/rest-parameters | 21 | 0 | 0 |
| language/source-text | 1 | 0 | 0 |
| language/statementList | 80 | 0 | 0 |
| language/statements | 9228 | 0 | 229 |
| language/types | 113 | 0 | 0 |
| language/white-space | 67 | 0 | 0 |
| **total** | 42682 | 0 | 6506 |

</details>

## Other checks

- `tools/differ.py` builds programs from a grammar (`tools/differ.js`) whose callbacks change
  the arrays, maps and objects being worked on, and compares every result with Node's and
  QuickJS's. Results: `AUDIT.md`.
- `tools/compare_numbers.py` compares number formatting and parsing with Node: 265188 results
  over random bit patterns and edge values, none different from Node v26.15.1.
- `tools/fuzz.zig` mutates scripts, modules, patterns and JSON under random memory,
  instruction and stack limits: 78972 cases on this engine and 295824 before the work on speed,
  no crash and no leak.
- `tools/mutate.py` breaks one rule at a time: 101 of 101 noticed, see `MUTATIONS.md`.
