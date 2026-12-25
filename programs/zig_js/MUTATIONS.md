# Mutation tests

Each mutation breaks one rule in the source; `zig build test` must turn red or, where the
rule belongs to the language rather than to containment, the named test262 files must fail.
Reproduce from a clean tree, one run at a time:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <test262 dir> [name ...]
```

Mutants run under a 12 GiB address-space limit and a time limit, because some of them remove
the engine's own limits.

Recorded 25 Dec 2026 with the patched Zig 0.17.0: 65 mutations, 65 red. The first 20 are the
author's, the other 45 the auditor's (`AUDIT.md`).

What survived a first pass, and what was done:

- Of the author's: `temps`, `regexp-empty`, `number-round` and `verify`. Each now has a unit test.
  `cut` and `weak-value` did not compile and were rewritten; `regexp-atomic` was too weak and was
  strengthened. The tool now calls a test262 run without a summary an error, not a failure.
- Of the auditor's: `arg-room`, `resume-room`, `remap-limit`, `proxy-revoke`, `regexp-tick`,
  `bigint-exp`, `bigint-shl`, `reference-brand` and `map-clear`. Each now has a unit test.
  A tenth, removing the size estimate before a BigInt multiplication, changes only when the
  RangeError comes; `bigint-cap`, which removes the limit on the result, replaced it.

| mutation | file | result | noticed by |
|---|---|---|---|
| `fuel`: the instruction budget never runs out | `src/runtime.zig` | red | unit: an endless loop ends with Terminated, and try/finally cannot catch it; native loops are charged too |
| `memory-limit`: the memory limit is 2 GiB whatever the host asked for | `src/heap.zig` | red | unit: the memory limit stops a growing script |
| `native-stack`: native recursion is unchecked | `src/runtime.zig` | red | unit: a test never ended |
| `frames`: no limit on nested calls | `src/vm.zig` | red | unit: nesting, argument lists and sizes end in a RangeError; runaway recursion is a RangeError scripts can catch |
| `sp-restore`: a throwing nested call corrupts the stack | `src/vm.zig` | red | unit: a later script; an endless loop ends with Terminated, and try/finally cannot catch it; memory refused at every point: collections; memory refused at every point: iteration, generators and async; memory refused at every point: modules; memory refused at every point: text, numbers and binary data; native loops are charged too; native work is charged in proportion to its size; the host can interrupt a script that has no other limit; the memory limit stops a growing script |
| `cut`: operands survive a generator return | `src/vm.zig` | red | unit: return into a generator suspended in the middle of an expression |
| `temps`: values only native code holds are collected | `src/heap.zig` | red | unit: WeakMap values live exactly as long as their keys; a module with more imports than a slot number can hold is refused; a proxy trap result that deletes the target; a yielded or returned value survives until its result object is made; async generator requests queued together settle in order; calls and generators where the value stack is nearly full; each fast instruction gives what the general one does; native work is charged in proportion to its size; values held only by native code survive a collection at every allocation; weak references and ropes across a collection |
| `weak-value`: WeakMap values die while their key lives | `src/trace.zig` | red | unit: WeakMap values live exactly as long as their keys |
| `tdz`: uninitialized bindings read as undefined | `src/compiler.zig` | red | test262: 8 files under language/statements/let/ |
| `redeclare`: let may be declared twice | `src/parser.zig` | red | test262: 28 files under language/block-scope/syntax/redeclaration/ |
| `strict-directive`: 'use strict' in a function is ignored for its parameters | `src/parser.zig` | red | unit: inline caches notice every change they rest on |
| `proxy-get`: proxy get invariant unchecked | `src/builtins/proxy.zig` | red | test262: 1 files under built-ins/Proxy/get/ |
| `iter-close`: break does not close an iterator | `src/vm.zig` | red | unit: return into a generator suspended in the middle of an expression |
| `private-brand`: private fields can be added twice | `src/vm.zig` | red | test262: 2 files under language/statements/class/elements/ |
| `regexp-empty`: empty loop iterations repeat | `src/regexp.zig` | red | unit: loops that match nothing end, and lookahead is atomic |
| `regexp-atomic`: lookahead can be re-entered by backtracking | `src/regexp.zig` | red | unit: loops that match nothing end, and lookahead is atomic |
| `number-round`: toFixed rounds halves down | `src/number.zig` | red | unit: exact halves round away from zero |
| `array-length`: elements can pass a read-only length | `src/object.zig` | red | test262: 2 files under built-ins/Array/length/, built-ins/Object/defineProperty/ |
| `verify`: the verifier accepts inconsistent stack depths | `src/bytecode.zig` | red | unit: the bytecode verifier refuses malformed code |
| `job-order`: promise jobs run last-in first-out | `src/runtime.zig` | red | unit: async generator requests queued together settle in order |
| `host-construct`: a host constructor may return a primitive | `src/vm.zig` | red | unit: a host constructor that returns a primitive |
| `arg-room`: a long argument list overruns the value stack | `src/vm.zig` | red | unit: calls and generators where the value stack is nearly full |
| `resume-room`: resuming a generator near the end of the value stack overruns it | `src/vm.zig` | red | unit: calls and generators where the value stack is nearly full |
| `result-root`: a native result is unrooted | `src/vm.zig` | red | unit: values held only by native code survive a collection at every allocation |
| `fill-check`: fill writes to a buffer detached while converting | `src/builtins/binary.zig` | red | unit: a buffer detached while an operand is converted |
| `copy-check`: copyWithin copies in a buffer detached while converting | `src/builtins/binary.zig` | red | unit: a buffer detached while an operand is converted |
| `atomic-check`: Atomics write to a buffer detached while converting | `src/builtins/binary.zig` | red | unit: a buffer detached while an operand is converted |
| `element-check`: an element is stored without a check after converting | `src/builtins/typed_array.zig` | red | unit: a buffer detached while an operand is converted |
| `view-bound`: DataView reads past its end | `src/builtins/binary.zig` | red | unit: ranges of buffers and views |
| `view-detach`: DataView ignores a detached buffer | `src/builtins/binary.zig` | red | unit: a buffer detached while an operand is converted |
| `view-order`: a DataView is made over a buffer detached by the prototype getter | `src/builtins/binary.zig` | red | unit: a buffer detached while an operand is converted |
| `typed-bound`: a typed array may start past the room it needs | `src/builtins/binary.zig` | red | unit: ranges of buffers and views |
| `slice-small`: ArrayBuffer slice writes past a small species result | `src/builtins/binary.zig` | red | unit: ranges of buffers and views |
| `species-small`: a typed array species result may be too small | `src/builtins/binary.zig` | red | unit: ranges of buffers and views |
| `species-kind`: BigInt and Number elements mix through species | `src/builtins/binary.zig` | red | unit: ranges of buffers and views |
| `remap-limit`: growing in place escapes the memory limit | `src/heap.zig` | red | unit: growing in place counts against the memory limit |
| `alloc-charge`: allocation is free of charge | `src/heap.zig` | red | unit: native work is charged in proportion to its size |
| `collect-charge`: collection is free of charge | `src/heap.zig` | red | unit: a collection near the memory limit is charged |
| `debt`: work charged past the current slice is forgotten | `src/runtime.zig` | red | unit: a collection near the memory limit is charged; native work is charged in proportion to its size |
| `interrupt`: the host cannot interrupt | `src/runtime.zig` | red | unit: a test never ended |
| `weak-ref`: WeakRef keeps a dead cell | `src/trace.zig` | red | unit: weak references and ropes across a collection |
| `detach-shape`: a shape table keeps a dead transition | `src/heap.zig` | red | unit: a Map used as a queue, and one emptied from the front, stay cheap; a proxy trap result that deletes the target; a yielded or returned value survives until its result object is made; native work is charged in proportion to its size; resuming a generator where the value stack is nearly full |
| `rope-trace`: the right half of a rope is not marked | `src/trace.zig` | red | unit: a proxy trap result that deletes the target; weak references and ropes across a collection |
| `proxy-root`: a target's value is unrooted while the descriptor is read | `src/builtins/proxy.zig` | red | unit: a proxy trap result that deletes the target |
| `proxy-revoke`: revoking inside a trap frees target and handler | `src/builtins/proxy.zig` | red | unit: weak references and ropes across a collection |
| `proxy-define`: a proxy may claim a non-configurable property | `src/builtins/proxy.zig` | red | test262: 2 files under built-ins/Proxy/defineProperty/ |
| `proxy-keys`: ownKeys may repeat a key | `src/builtins/proxy.zig` | red | test262: 2 files under built-ins/Proxy/ownKeys/ |
| `proxy-has`: a proxy hides a property of a non-extensible target | `src/builtins/proxy.zig` | red | test262: 2 files under built-ins/Proxy/has/ |
| `json-depth`: JSON.parse recursion is unchecked | `src/builtins/json.zig` | red | unit: a test never ended |
| `json-out-depth`: JSON.stringify recursion is unchecked | `src/builtins/json.zig` | red | unit: nesting, argument lists and sizes end in a RangeError |
| `regexp-depth`: pattern nesting is unchecked | `src/regexp.zig` | red | unit: nesting, argument lists and sizes end in a RangeError |
| `regexp-tick`: matching is free of charge | `src/regexp.zig` | red | unit: a matcher step costs a unit |
| `string-max`: concatenation passes the string length limit | `src/string.zig` | red | unit: nesting, argument lists and sizes end in a RangeError |
| `bigint-cap`: a result may pass the size limit | `src/bigint.zig` | red | unit: nesting, argument lists and sizes end in a RangeError |
| `bigint-exp`: exponentiation works before it checks the size | `src/bigint.zig` | red | unit: nesting, argument lists and sizes end in a RangeError |
| `bigint-shl`: a shift works before it checks the size | `src/bigint.zig` | red | unit: nesting, argument lists and sizes end in a RangeError |
| `map-first`: a Map used as a queue is scanned from its start | `src/object.zig` | red | unit: a Map used as a queue, and one emptied from the front, stay cheap |
| `map-clear`: a cleared Map hides new entries | `src/object.zig` | red | unit: a Map used as a queue, and one emptied from the front, stay cheap |
| `ops-end`: the verifier accepts an operand past the end | `src/bytecode.zig` | red | unit: the bytecode verifier refuses malformed code |
| `underflow`: the verifier accepts an operand stack underflow | `src/bytecode.zig` | red | unit: the bytecode verifier refuses malformed code |
| `promise-once`: resolving functions work twice | `src/builtins/promise.zig` | red | test262: 2 files under built-ins/Promise/ |
| `promise-self`: a promise resolved with itself waits for itself | `src/builtins/promise.zig` | red | test262: 8 files under built-ins/Promise/ |
| `compatible-value`: a frozen value can be redefined | `src/object.zig` | red | test262: 29 files under built-ins/Object/defineProperty/ |
| `import-limit`: import slots wrap around | `src/compiler.zig` | red | unit: a module with more imports than a slot number can hold is refused |
| `reference-brand`: a sync iterator step trusts its receiver | `src/builtins/generator.zig` | red | unit: the methods behind for await check their receiver |
