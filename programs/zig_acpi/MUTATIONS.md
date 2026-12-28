# Mutations

`python3 -I tools/mutate.py ZIG`: each row breaks one rule, and the tests named notice it.

| mutation | file | result | tests red |
|---|---|---|---|
| `checksum`: a table with a wrong checksum is taken | `src/table.zig` | red | 1: a table is taken whole or refused |
| `signature`: any table is taken for bytecode | `src/table.zig` | red | 1: a table is taken whole or refused |
| `table-short`: a table may be shorter than its header | `src/table.zig` | red | 1: a table is taken whole or refused |
| `table-long`: a table may be longer than its bytes | `src/table.zig` | red | 1: a table is taken whole or refused |
| `read-end`: a number may lie past the end | `src/code.zig` | red | 1: bytes changed at random |
| `package-end`: a length may reach past what it lies in | `src/code.zig` | red | 2: a table cut anywhere; bytes changed at random |
| `package-back`: a length may end before itself | `src/code.zig` | red | 1: bytes changed at random |
| `search-up`: a plain name is not looked for upwards | `src/namespace.zig` | red | 1: a plain name is looked for upwards, one with a path is not |
| `search-path`: a name with a path is looked for upwards | `src/code.zig` | red | 1: a plain name is looked for upwards, one with a path is not |
| `twice`: a name may be given twice | `src/namespace.zig` | red | 1: a broken term is left out and the rest stays |
| `limit-names`: names without end | `src/namespace.zig` | red | 1: names end at the limit |
| `limit-depth`: depth without end | `src/interpreter.zig` | red | 1: operators inside each other end at the limit |
| `limit-steps`: steps without end | `src/interpreter.zig` | red | 3: a buffer and a package count by their size and end at the limit; searching counts; steps end at the limit |
| `limit-search`: searching costs nothing | `src/interpreter.zig` | red | 1: searching counts |
| `limit-buffer`: a big buffer costs nothing | `src/interpreter.zig` | red | 1: a buffer and a package count by their size and end at the limit |
| `limit-package`: a big package costs nothing | `src/interpreter.zig` | red | 1: a buffer and a package count by their size and end at the limit |
| `limit-memory`: memory without end | `src/memory.zig` | red | 1: a buffer and a package count by their size and end at the limit |
| `width-any`: any table says how wide numbers are | `src/interpreter.zig` | red | 2: an SSDT does not say how wide numbers are; numbers have 32 bits when the first table is of revision 1 |
| `width-cut`: numbers of 32 bits are not cut | `src/interpreter.zig` | red | 1: numbers have 32 bits when the first table is of revision 1 |
| `else-taken`: the Else of a taken If runs, too | `src/interpreter.zig` | red | 1: every kind of object |
| `part-outside`: a part may lie outside its buffer | `src/interpreter.zig` | red | 1: a part of a buffer keeps inside it |
| `extra-elements`: elements past the end of a package are kept | `src/interpreter.zig` | red | 1: bytes changed at random |
| `leave-out`: after a broken term nothing is loaded | `src/interpreter.zig` | red | 1: a broken term is left out and the rest stays |
