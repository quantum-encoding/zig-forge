# Mutations

`python3 -I tools/mutate.py ZIG`: each row breaks one rule, and the tests named notice it.

| mutation | file | result | tests red |
|---|---|---|---|
| `checksum`: a table with a wrong checksum is taken | `src/table.zig` | red | 1: a table is taken whole or refused |
| `signature`: any table is taken for bytecode | `src/table.zig` | red | 1: a table is taken whole or refused |
| `table-short`: a table may be shorter than its header | `src/table.zig` | red | 1: a table is taken whole or refused |
| `table-long`: a table may be longer than its bytes | `src/table.zig` | red | 1: a table is taken whole or refused |
| `read-end`: a number may lie past the end | `src/code.zig` | red | 2: bytes changed at random; damaged bytecode is run, and ends |
| `package-end`: a length may reach past what it lies in | `src/code.zig` | red | 3: a table cut anywhere; bytes changed at random; damaged bytecode is run, and ends |
| `package-back`: a length may end before itself | `src/code.zig` | red | 2: bytes changed at random; damaged bytecode is run, and ends |
| `search-up`: a plain name is not looked for upwards | `src/namespace.zig` | red | 1: a plain name is looked for upwards, one with a path is not |
| `search-path`: a name with a path is looked for upwards | `src/code.zig` | red | 1: a plain name is looked for upwards, one with a path is not |
| `twice`: a name may be given twice | `src/namespace.zig` | red | 1: a broken term is left out and the rest stays |
| `limit-names`: names without end | `src/namespace.zig` | red | 1: names end at the limit |
| `limit-depth`: one more than the depth is allowed | `src/interpreter.zig` | red | 1: operators inside each other end at the limit |
| `limit-steps`: four times the steps are allowed | `src/interpreter.zig` | red | 3: a buffer and a package count by their size and end at the limit; searching counts; steps end at the limit |
| `limit-search`: searching costs nothing | `src/interpreter.zig` | red | 1: searching counts |
| `limit-buffer`: a big buffer costs nothing | `src/interpreter.zig` | red | 1: a buffer and a package count by their size and end at the limit |
| `limit-package`: a big package costs nothing | `src/interpreter.zig` | red | 1: a buffer and a package count by their size and end at the limit |
| `limit-memory`: memory without end | `src/memory.zig` | red | 1: a buffer and a package count by their size and end at the limit |
| `width-any`: any table says how wide numbers are | `src/interpreter.zig` | red | 2: an SSDT does not say how wide numbers are; numbers have 32 bits when the first table is of revision 1 |
| `width-cut`: numbers of 32 bits are not cut | `src/interpreter.zig` | red | 1: numbers have 32 bits when the first table is of revision 1 |
| `else-taken`: the Else of a taken If runs, too | `src/interpreter.zig` | red | 1: every kind of object |
| `part-outside`: a part may lie outside its buffer | `src/interpreter.zig` | red | 1: a part of a buffer keeps inside it |
| `extra-elements`: elements past the end of a package are kept | `src/interpreter.zig` | red | 1: what a package has no place for is given back |
| `leave-out`: after a broken term nothing is loaded | `src/interpreter.zig` | red | 1: a broken term is left out and the rest stays |
| `own-value`: a name shares its value with where it came from | `src/interpreter.zig` | red | 1: a name made in a method has its value for itself |
| `touch-none`: regions are read when nothing may be touched | `src/field.zig` | red | 1: the embedder says how far it goes |
| `touch-reads`: regions are written when they may only be read | `src/field.zig` | red | 1: the embedder says how far it goes |
| `table-written`: a table can be written through a region | `src/field.zig` | red | 1: fields: every access, its width and its order |
| `region-end`: an access may lie past its region | `src/field.zig` | red | 1: what never ends is ended, and leaves nothing behind |
| `preserve`: the neighbours of a field are overwritten | `src/field.zig` | red | 1: fields: every access, its width and its order |
| `access-steps`: accesses cost nothing | `src/field.zig` | red | 1: a long field ends at the limit, and not only after its last access |
| `serialized`: a method may take locks in any order | `src/interpreter.zig` | red | 2: time, locks and events; what never ends is ended, and leaves nothing behind |
| `not-held`: a lock that nobody has is given back | `src/interpreter.zig` | red | 1: time, locks and events |
| `sleep-limit`: sleeping has no limit | `src/interpreter.zig` | red | 1: time, locks and events |
| `wait-forever`: a wait without an end sleeps | `src/interpreter.zig` | red | 1: time, locks and events |
| `made-names`: a method's names stay when it ends | `src/interpreter.zig` | red | 2: calls, loops and branches; what never ends is ended, and leaves nothing behind |
| `held-after`: a lock stays taken after an evaluation | `src/interpreter.zig` | red | 2: time, locks and events; what never ends is ended, and leaves nothing behind |
| `circular`: references are followed without end | `src/interpreter.zig` | red | 1: (the suite did not end) |
| `by-zero`: a division by zero gives zero | `src/interpreter.zig` | red | 2: operators and conversions, as acpiexec has them; the devices are started from the outside in, the absent ones not at all |
| `element-operand`: an element's reference is no operand | `src/interpreter.zig` | red | 1: what tables rely on beyond the specification |
| `argument-device`: a device that was handed over is written to | `src/interpreter.zig` | red | 1: what tables rely on beyond the specification |
| `end-tag`: an end tag may be cut off | `src/convert.zig` | red | 1: what tables rely on beyond the specification |
| `absent-init`: an absent device is started | `src/start.zig` | red | 1: the devices are started from the outside in, the absent ones not at all |
| `regions-first`: _REG is called for kinds that nobody serves | `src/start.zig` | red | 1: the devices are started from the outside in, the absent ones not at all |
