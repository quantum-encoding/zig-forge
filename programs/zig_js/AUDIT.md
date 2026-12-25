# Audit of zig_js

25 December 2026, by an agent that had not written it. Audited: the engine at `e02c7020`
(branch `task/zig-js-fast`), which includes the corrections listed below. The work on speed that
followed is by the auditor and was read by another session; see "The speed work" below.

## Verdict

**Promote for exactly this scope:** running untrusted ECMAScript 2023 scripts and modules,
parsed from source text, inside one process, when the host sets `memory_limit`,
`instruction_limit` (or `interrupt`) and a `native_stack` well under the thread's real stack,
and passes a random `hash_seed`.

Not in that scope: protection from side channels, running a hostile script beside secrets in
the same address space without a process boundary, and everything the README lists as not
supported.

## Checked, and how

| what | how | result |
|---|---|---|
| Source | all of `src/` read against ECMA-262 and the rules in `heap.zig`; the generated Unicode tables were regenerated instead | corrections below |
| README | first sentence and every number run again | numbers corrected |
| test262 | tarball fetched again, sha256 as recorded; whole suite, ReleaseSafe | 40716 pass, 12 fail, 8460 skip; no change |
| Garbage collector rooting | whole suite with a collection at every allocation, freed memory overwritten and kept out of use | 40716 pass, 12 fail; two files needed a longer time limit |
| Allocation failure | every allocation of the unit scripts refused in turn | no leak, no crash |
| Memory, time and depth limits | 117 one-line scripts that each try to get much work for few units | worst: 0.72 s for 10 million units |
| Limits near their edge | value stack nearly full, runtime with next to no memory, growth in place | tests |
| Typed arrays | buffers detached while an operand is converted; range arithmetic of views | tests |
| Regular expressions | backtracking charged and bounded in memory; nesting bounded | tests |
| Host functions | constructors that return anything, detaching and collecting from inside a call | tests |
| Differential | `tools/differ.py`: programs from a grammar, against Node 26.15.1 and QuickJS 2026-06-04 | 184926 programs, below |
| Differential under a collection at every allocation | same tool, `--stress` | 5130 programs, below |
| Mutated input | `tools/fuzz.zig` under random limits, ReleaseSafe | 295824 cases, no crash |
| Numbers | `tools/compare_numbers.py` against Node | 265188 results, none different |
| Unicode data | 13 files fetched again, sha256 as recorded; tables regenerated | byte-identical |
| Mutations | the author's 20 and 45 of the auditor's own | 65 of 65 noticed, `MUTATIONS.md` |
| `zig-lens --strict` | | clean |

**Differential results.** Every program on which zig_js stood alone was looked at. The causes:
duplicate named groups in regular expressions (ES2025), the order of properties of built-in
objects, the text of native functions, what the global object calls itself, which of two errors comes first in
`TypedArray.prototype.set` (zig_js follows the specification), programs that broke the built-ins
the generator itself uses, and programs that need more than the memory or time given.

## Corrected

- Ownership between an object and the native code building it, when an allocation fails.
- Rooting of values held only by native code in several built-ins.
- What native work costs: allocation, collection, copying, compiling, interning, sorting and
  scanning all charge the instruction budget in proportion to their size.
- The range checks around conversions that run script code.
- References kept alive by `WeakRef` are released when a script ends, not only after a job.
- The tools: numbers, options and limits; `zig build test` compiles all of them.

Each has a test in `src/hostile_tests.zig` that failed before the change.

## The speed work

`src/fast.zig` (a loop for instructions that cannot allocate, throw or call out), `src/cache.zig`
(inline caches) and direct paths for iterators, arrays, regular expressions and arguments. The
engine at `9da88c33`, before the correction below:

| what | result |
|---|---|
| test262, whole suite | 40716 pass, 12 fail, 8460 skip: the same files as before |
| test262, a collection at every allocation | the same, no file over its time limit |
| Differential, Node and QuickJS | 151860 programs, and 2904 with a collection at every allocation; 9 stood alone, all from the causes above |
| Mutated input under random limits, ReleaseSafe | 78972 cases, no crash |
| Mutations of the caches, the loop, the direct paths (32) and the accounting (4) | 36 more, all noticed |
| Hostile one-line scripts | 117, worst 0.72 s for 10 million units |

**Read by another session** (the conductor's, 25 December 2026): `fast.zig`, `cache.zig` and every
other change in `src/`, with 33 cases of its own against Node. It found one fault: a class field
stored through a filled cache was also added to an object that takes no more properties. That is
corrected and tested; `cache.zig` now lists what a shape does not hold and who checks it. Of the
33 cases 32 agree with Node; the other needs resizable buffers, which are not supported.

test262 runs a site too few times to notice such a fault, so `tools/differ.js` now also runs one
property site over objects of one shape that differ in what the shape does not hold (frozen,
sealed, not extensible, another prototype). Checks repeated with the correction in place:

| what | result |
|---|---|
| test262, whole suite | the same: 40716 pass, 12 fail |
| test262, a collection at every allocation | 1200 files sampled, no failure |
| Differential | 130384 programs, 43330 of them such sites, and 3600 (1159) with a collection at every allocation; 8 stood alone, from the causes above |
| Same generator on the engine before the correction | finds the fault within 45 seconds |
| Mutations of the caches, the loop and appending | 25 of 25 noticed |

The work also closed two gaps in the accounting: calls and scope walks charge for their size, and hash
tables that lose entries as fast as they gain them stay quick to search.

## Known and accepted

- One indivisible step (a collection, a BigInt operation, a copy) can overrun the budget.
- A regular expression that needs more backtracking memory than the limit ends the script; the
  script cannot catch that.
- Close to the memory limit a script may be ended although a collection would have made room.
- An exception thrown while running a promise job is not reported unless the host asks.
- Looking up module exports is linear in their number, and charged.

## Not checked

- Timing side channels.
- 32-bit targets. The freestanding builds are compiled, not run.
- Runtimes used from more than one thread: not supported.
- Big-endian machines.
- arm64: the suites ran on x86_64 Linux.
