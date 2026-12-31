# Mutations

Each row breaks one check in the source; `red` means that `zig build test` then fails. Made by `tools/mutate.py` from `tools/mutations.json`, whose entries have the exact edits.

| File | Broken | Result |
|---|---|---|
| `src/core/binary.zig` | any section number | red |
| `src/core/binary.zig` | sections in any order | red |
| `src/core/binary.zig` | data count after the code | red |
| `src/core/binary.zig` | bytes after a section's last item | red |
| `src/core/binary.zig` | a custom section without a name | red |
| `src/core/binary.zig` | names not in UTF-8 | red |
| `src/core/binary.zig` | functions without code | red |
| `src/core/binary.zig` | a data count that is wrong | red |
| `src/core/binary.zig` | no limit on locals | red |
| `src/core/binary.zig` | a count with nothing behind it | red |
| `src/core/binary.zig` | any mutability | red |
| `src/core/binary.zig` | a memory past 4 GiB | red |
| `src/core/binary.zig` | not validated | red |
| `src/core/validate.zig` | values of any type | red |
| `src/core/validate.zig` | values from under the block | red |
| `src/core/validate.zig` | values left in a block | red |
| `src/core/validate.zig` | if without else changes types | red |
| `src/core/validate.zig` | else without if | red |
| `src/core/validate.zig` | code after the end | red |
| `src/core/validate.zig` | alignment | red |
| `src/core/validate.zig` | no memory | red |
| `src/core/validate.zig` | two memories | red |
| `src/core/validate.zig` | constant globals written | red |
| `src/core/validate.zig` | undeclared references | red |
| `src/core/validate.zig` | offsets of any type | red |
| `src/core/validate.zig` | own globals in constants | red |
| `src/core/validate.zig` | start with parameters | red |
| `src/core/validate.zig` | segments of another type | red |
| `src/core/validate.zig` | two exports of a name | red |
| `src/core/validate.zig` | br_table's labels differ | red |
| `src/core/validate.zig` | no bound on the work | red |
| `src/core/validate.zig` | loops branch to their end | red |
| `src/core/validate.zig` | cursor not set where a jump lands | red |
| `src/core/interpreter.zig` | addresses come round | red |
| `src/core/interpreter.zig` | no bound on memory | red |
| `src/core/interpreter.zig` | no bound on tables | red |
| `src/core/interpreter.zig` | any function through a table | red |
| `src/core/interpreter.zig` | the least integer rem -1 | red |
| `src/core/interpreter.zig` | the least integer div -1 | red |
| `src/core/interpreter.zig` | memory past the host's limit | red |
| `src/core/interpreter.zig` | growth past the host's limit | red |
| `src/core/interpreter.zig` | tables past the host's limit | red |
| `src/core/interpreter.zig` | tables grow past the host's limit | red |
| `src/core/interpreter.zig` | no fuel for bytes | red |
| `src/core/interpreter.zig` | no depth | red (does not end) |
| `src/core/interpreter.zig` | no bound on the stack | red (does not end) |
| `src/core/interpreter.zig` | locals keep what was there | red |
| `src/core/interpreter.zig` | a trap leaves its values | red |
| `src/core/interpreter.zig` | a trap leaves its frames | red |
| `src/core/interpreter.zig` | missing globals are zero | red |
| `src/core/interpreter.zig` | arguments of any type | red |
| `src/core/interpreter.zig` | the host's results unchecked | red |
| `src/core/interpreter.zig` | the host's void unchecked | red |
| `src/core/interpreter.zig` | start does not run | red |
| `src/core/interpreter.zig` | start may fail | red |
| `src/core/interpreter.zig` | segments stay after drop | red |
| `src/wasi/wasi.zig` | exit goes on | red |
| `src/wasi/wasi.zig` | too many buffers | red |
| `src/wasi/wasi.zig` | sum past an i32 | red |
| `src/wasi/wasi.zig` | the count's place unchecked | red |
| `src/wasi/wasi.zig` | writing to standard input | red |
| `src/wasi/wasi.zig` | buffers cost nothing | red |
| `src/wasi/wasi.zig` | the end of input is an error | red |
| `src/core/interpreter.zig` | no fuel for instructions | red (does not end) |
| `src/wasi/wasi.zig` | a read into the first buffer only | red |
