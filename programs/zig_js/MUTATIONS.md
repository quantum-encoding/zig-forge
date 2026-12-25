# Mutation tests

Each mutation breaks one rule in the source; `zig build test` must turn red or, where the
rule belongs to the language rather than to containment, the named test262 files must fail.
Reproduce from a clean tree, one run at a time:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <test262 dir> [name ...]
```

Mutants run under a 12 GiB address-space limit and a time limit, because some of them remove
the engine's own limits.

Recorded 25 Dec 2026 with the patched Zig 0.17.0: 20 mutations, 20 red.

The first pass caught 13. What it missed, and what was done:

- `temps`, `regexp-empty`, `number-round` and `verify` survived. Each now has a unit test.
- `cut` and `weak-value` did not compile and were rewritten.
- `regexp-atomic` was reported red only because its test262 run gave no summary. The tool now
  calls that an error; the mutation itself was too weak and was strengthened.

| mutation | file | result | noticed by |
|---|---|---|---|
| `fuel`: the instruction budget never runs out | `src/runtime.zig` | red | unit: an endless loop ends with Terminated, and try/finally cannot catch it; native loops are charged too |
| `memory-limit`: the memory limit is 2 GiB whatever the host asked for | `src/heap.zig` | red | unit: a test never ended |
| `native-stack`: native recursion is unchecked | `src/runtime.zig` | red | unit: runaway recursion is a RangeError scripts can catch |
| `frames`: no limit on nested calls | `src/vm.zig` | red | unit: runaway recursion is a RangeError scripts can catch |
| `sp-restore`: a throwing nested call corrupts the stack | `src/vm.zig` | red | unit: an endless loop ends with Terminated, and try/finally cannot catch it; native loops are charged too; the memory limit stops a growing script |
| `cut`: operands survive a generator return | `src/vm.zig` | red | unit: return into a generator suspended in the middle of an expression |
| `temps`: values only native code holds are collected | `src/heap.zig` | red | unit: values held only by native code survive a collection at every allocation; WeakMap values live exactly as long as their keys |
| `weak-value`: WeakMap values die while their key lives | `src/trace.zig` | red | unit: WeakMap values live exactly as long as their keys |
| `tdz`: uninitialized bindings read as undefined | `src/compiler.zig` | red | test262: 8 files under language/statements/let/ |
| `redeclare`: let may be declared twice | `src/parser.zig` | red | test262: 28 files under language/block-scope/syntax/redeclaration/ |
| `strict-directive`: 'use strict' in a function is ignored for its parameters | `src/parser.zig` | red | test262: 98 files under language/function-code/, language/statements/function/ |
| `proxy-get`: proxy get invariant unchecked | `src/builtins/proxy.zig` | red | test262: 1 files under built-ins/Proxy/get/ |
| `iter-close`: break does not close an iterator | `src/vm.zig` | red | unit: return into a generator suspended in the middle of an expression |
| `private-brand`: private fields can be added twice | `src/vm.zig` | red | test262: 2 files under language/statements/class/elements/ |
| `regexp-empty`: empty loop iterations repeat | `src/regexp.zig` | red | unit: loops that match nothing end, and lookahead is atomic |
| `regexp-atomic`: lookahead can be re-entered by backtracking | `src/regexp.zig` | red | unit: loops that match nothing end, and lookahead is atomic |
| `number-round`: toFixed rounds halves down | `src/number.zig` | red | unit: exact halves round away from zero |
| `array-length`: elements can pass a read-only length | `src/object.zig` | red | test262: 2 files under built-ins/Array/length/, built-ins/Object/defineProperty/ |
| `verify`: the verifier accepts inconsistent stack depths | `src/bytecode.zig` | red | unit: the bytecode verifier refuses malformed code |
| `job-order`: promise jobs run last-in first-out | `src/runtime.zig` | red | test262: 42 files under built-ins/Promise/ |
