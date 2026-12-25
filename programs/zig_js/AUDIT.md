# Audit of zig_js

25 December 2026, by an agent that had not written it. Audited: the engine at `e02c7020`
(branch `task/zig-js-fast`), which includes the corrections listed below. Later work
on speed is not covered here.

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
| Garbage collector rooting | whole suite with a collection at every allocation, freed memory overwritten and kept out of use | 40714 pass, 12 fail, 2 over the time limit |
| Allocation failure | every allocation of the unit scripts refused in turn | no leak, no crash |
| Memory, time and depth limits | 111 one-line scripts that each try to get much work for few units | worst: 0.72 s for 10 million units |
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
objects, the text of native functions, which of two errors comes first in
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
