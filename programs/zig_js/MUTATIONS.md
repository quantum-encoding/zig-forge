# Mutation tests

Each mutation breaks one rule in the source; `zig build test` must turn red or, where the
rule belongs to the language rather than to containment, the named test262 files must fail.
Reproduce from a clean tree, one run at a time:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <test262 dir> [name ...]
```

Mutants run under a 12 GiB address-space limit and a time limit, because some of them remove
the engine's own limits.

Recorded 25 Dec 2026 with the patched Zig 0.17.0, the last seven on 30 Dec 2026: 108 mutations,
108 red. The first 20 are the author's, the next 45 the auditor's (`AUDIT.md`), then 36 go with the
work on speed and seven with the hooks for a host's objects.

What survived a first pass, and what was done:

- Of the author's: `temps`, `regexp-empty`, `number-round` and `verify`. Each now has a unit test.
  `cut` and `weak-value` did not compile and were rewritten; `regexp-atomic` was too weak and was
  strengthened. The tool now calls a test262 run without a summary an error, not a failure.
- Of the auditor's: `arg-room`, `resume-room`, `remap-limit`, `proxy-revoke`, `regexp-tick`,
  `bigint-exp`, `bigint-shl`, `reference-brand` and `map-clear`. Each now has a unit test.
  A tenth, removing the size estimate before a BigInt multiplication, changes only when the
  RangeError comes; `bigint-cap`, which removes the limit on the result, replaced it.
- Of the last 36: `cache-edit`, `cache-end`, `cache-trace`, `fast-room`, `define-extensible`,
  `iter-next` and `exec-replaced`. Each now has a unit test. Six did not compile at first and were rewritten.

| mutation | file | result | noticed by |
|---|---|---|---|
| `fuel`: the instruction budget never runs out | `src/runtime.zig` | red | unit: an endless loop ends with Terminated, and try/finally cannot catch it; native loops are charged too |
| `memory-limit`: the memory limit is 2 GiB whatever the host asked for | `src/heap.zig` | red | unit: the memory limit stops a growing script |
| `native-stack`: native recursion is unchecked | `src/runtime.zig` | red | unit: a test never ended |
| `frames`: no limit on nested calls | `src/vm.zig` | red | unit: nesting, argument lists and sizes end in a RangeError; runaway recursion is a RangeError scripts can catch |
| `sp-restore`: a throwing nested call corrupts the stack | `src/vm.zig` | red | unit: a later script; an endless loop ends with Terminated, and try/finally cannot catch it; memory refused at every point: collections; memory refused at every point: iteration, generators and async; memory refused at every point: modules; memory refused at every point: text, numbers and binary data; native loops are charged too; native work is charged in proportion to its size; the host can interrupt a script that has no other limit; the memory limit stops a growing script |
| `cut`: operands survive a generator return | `src/vm.zig` | red | unit: return into a generator suspended in the middle of an expression |
| `temps`: values only native code holds are collected | `src/heap.zig` | red | unit: WeakMap values live exactly as long as their keys; a call costs what clearing its variables takes; a module with more imports than a slot number can hold is refused; a proxy trap result that deletes the target; a yielded or returned value survives until its result object is made; calls and generators where the value stack is nearly full; each fast instruction gives what the general one does; values held only by native code survive a collection at every allocation; weak references and ropes across a collection |
| `weak-value`: WeakMap values die while their key lives | `src/trace.zig` | red | unit: WeakMap values live exactly as long as their keys |
| `tdz`: uninitialized bindings read as undefined | `src/compiler.zig` | red | test262: 8 files under language/statements/let/ |
| `redeclare`: let may be declared twice | `src/parser.zig` | red | test262: 28 files under language/block-scope/syntax/redeclaration/ |
| `strict-directive`: 'use strict' in a function is ignored for its parameters | `src/parser.zig` | red | unit: inline caches notice every change they rest on |
| `proxy-get`: proxy get invariant unchecked | `src/builtins/proxy.zig` | red | test262: 1 files under built-ins/Proxy/get/ |
| `iter-close`: break does not close an iterator | `src/vm.zig` | red | unit: arrays grow and iterators step the same when a script has changed the rules; return into a generator suspended in the middle of an expression |
| `private-brand`: private fields can be added twice | `src/vm.zig` | red | test262: 2 files under language/statements/class/elements/ |
| `regexp-empty`: empty loop iterations repeat | `src/regexp.zig` | red | unit: loops that match nothing end, and lookahead is atomic |
| `regexp-atomic`: lookahead can be re-entered by backtracking | `src/regexp.zig` | red | unit: loops that match nothing end, and lookahead is atomic |
| `number-round`: toFixed rounds halves down | `src/number.zig` | red | unit: exact halves round away from zero |
| `array-length`: elements can pass a read-only length | `src/object.zig` | red | unit: arrays grow and iterators step the same when a script has changed the rules |
| `verify`: the verifier accepts inconsistent stack depths | `src/bytecode.zig` | red | unit: the bytecode verifier refuses malformed code |
| `job-order`: promise jobs run last-in first-out | `src/runtime.zig` | red | unit: async generator requests queued together settle in order |
| `host-construct`: a host constructor may return a primitive | `src/vm.zig` | red | unit: a host constructor that returns a primitive |
| `arg-room`: a long argument list overruns the value stack | `src/vm.zig` | red | unit: calls and generators where the value stack is nearly full |
| `resume-room`: resuming a generator near the end of the value stack overruns it | `src/vm.zig` | red | unit: calls and generators where the value stack is nearly full |
| `result-root`: a native result is unrooted | `src/vm.zig` | red | unit: each fast instruction gives what the general one does; values held only by native code survive a collection at every allocation |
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
| `detach-shape`: a shape table keeps a dead transition | `src/heap.zig` | red | unit: calls and generators where the value stack is nearly full; each fast instruction gives what the general one does; tables that lose entries as fast as they gain them stay clean |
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
| `call-locals`: a call clears its variables for free | `src/vm.zig` | red | unit: a call costs what clearing its variables takes |
| `scope-walk`: walking out of nested scopes is free | `src/vm.zig` | red | unit: reading a variable costs the scopes in between |
| `table-marks`: tables keep the marks of removed entries | `src/churn.zig` | red | unit: tables that lose entries as fast as they gain them stay clean |
| `bound-level`: a bound function without arguments is called for free | `src/vm.zig` | red | unit: every level of a bound function costs a unit |
| `cache-add`: a dictionary gains a property and keeps its id | `src/shape.zig` | red | unit: inline caches notice every change they rest on |
| `cache-edit`: attributes change and the shape keeps its id | `src/object.zig` | red | unit: inline caches notice every change they rest on |
| `cache-class`: a proxy shares its shape with ordinary objects | `src/cache.zig` | red | unit: arrays grow and iterators step the same when a script has changed the rules |
| `cache-length`: a cached length answers for an array | `src/cache.zig` | red | unit: inline caches notice every change they rest on |
| `cache-proto`: a prototype's shape is not checked | `src/cache.zig` | red | unit: inline caches notice every change they rest on |
| `cache-readonly`: a store uses the cache of a read-only property's read | `src/cache.zig` | red | unit: inline caches notice every change they rest on |
| `cache-extensible`: a cached store extends a non-extensible object | `src/cache.zig` | red | unit: inline caches notice every change they rest on |
| `cache-define`: a cached class field is added to a non-extensible object | `src/cache.zig` | red | unit: inline caches notice every change they rest on |
| `cache-chain`: a cached store misses a new setter on a prototype | `src/cache.zig` | red | unit: inline caches notice every change they rest on |
| `cache-end`: a cached store ignores the rest of a long prototype chain | `src/cache.zig` | red | unit: inline caches notice every change they rest on |
| `cache-lex`: a new top-level let is not noticed | `src/scope.zig` | red | unit: a later script |
| `cache-const`: a cached store writes a constant | `src/cache.zig` | red | unit: inline caches notice every change they rest on |
| `cache-trace`: a cached shape is collected | `src/bytecode.zig` | red | unit: a cache keeps the shape it leads to |
| `fast-frames`: fast calls ignore the frame limit | `src/fast.zig` | red | unit: nesting, argument lists and sizes end in a RangeError; runaway recursion is a RangeError scripts can catch |
| `fast-locals`: fast calls clear their variables for free | `src/fast.zig` | red | unit: a call costs what clearing its variables takes |
| `fast-scope`: fast reads walk out of nested scopes for free | `src/fast.zig` | red | unit: reading a variable costs the scopes in between |
| `fast-room`: fast calls ignore the end of the value stack | `src/fast.zig` | red | unit: calls with many locals end at the value stack |
| `fast-hole`: an array hole reaches the script | `src/fast.zig` | red | test262: 20 files under built-ins/Array/prototype/ |
| `fast-class`: a class constructor is called without new | `src/fast.zig` | red | test262: 3 files under language/statements/class/ |
| `fast-tdz`: an uninitialized binding reaches the script | `src/fast.zig` | red | test262: 2 files under language/statements/let/ |
| `append-proto`: push ignores setters on Array.prototype | `src/object.zig` | red | unit: arrays grow and iterators step the same when a script has changed the rules |
| `append-exotic`: push ignores a proxy on the prototype chain | `src/object.zig` | red | unit: arrays grow and iterators step the same when a script has changed the rules |
| `append-length`: push ignores a read-only length | `src/object.zig` | red | unit: arrays grow and iterators step the same when a script has changed the rules |
| `append-extensible`: push extends a non-extensible array | `src/object.zig` | red | unit: arrays grow and iterators step the same when a script has changed the rules |
| `define-extensible`: a non-extensible array from a species constructor grows | `src/object.zig` | red | unit: inline caches notice every change they rest on |
| `iter-next`: for-of ignores a replaced next | `src/vm.zig` | red | unit: inline caches notice every change they rest on |
| `iter-raw`: yield* results reach the loop unopened | `src/vm.zig` | red | unit: arrays grow and iterators step the same when a script has changed the rules |
| `iter-kind`: a Set iterator accepts a Map iterator's next | `src/vm.zig` | red | unit: arrays grow and iterators step the same when a script has changed the rules; inline caches notice every change they rest on |
| `exec-replaced`: a replaced exec is not called | `src/builtins/regexp.zig` | red | unit: inline caches notice every change they rest on |
| `exec-flags`: a changed flags property is ignored | `src/builtins/regexp.zig` | red | unit: inline caches notice every change they rest on |
| `exec-lastindex`: lastIndex is not converted | `src/builtins/regexp.zig` | red | unit: inline caches notice every change they rest on; matching gives the same with and without a script watching |
| `instance-own`: a native Symbol.hasInstance is not called | `src/convert.zig` | red | unit: arrays grow and iterators step the same when a script has changed the rules |
| `host-cache`: a property only the host knows of is read from a cache | `src/cache.zig` | red | unit: a host object answers for properties of its own |
| `host-roots`: what the host holds is collected | `src/runtime.zig` | red | unit: one collector for both sides: cycles through the host live and die whole |
| `host-marked`: the host never hears what dies | `src/heap.zig` | red | unit: one collector for both sides: cycles through the host live and die whole |
| `host-trace`: what a host object keeps alive is collected | `src/object.zig` | red | unit: one collector for both sides: cycles through the host live and die whole |
| `host-set`: a refused write goes to an ordinary property | `src/object.zig` | red | unit: a host object answers for properties of its own |
| `host-delete`: a fixed property of the host can be deleted | `src/object.zig` | red | unit: a host object answers for properties of its own |
| `host-meta`: import.meta stays empty | `src/module.zig` | red | unit: import() waits for the host, and import.meta is the host's to fill |
