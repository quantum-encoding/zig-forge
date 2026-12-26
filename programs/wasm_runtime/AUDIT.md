# Audit, 26 December 2026

By a Claude session that did not write the library, against `49ec5694`, on Debian 12 (x86_64), with Zig 0.17.0 and the forge's patches. No person has reviewed it.

## Read

All of `src/`. The decoder, the interpreter and WASI are written anew, and the validator is new.

## Found and mended

| Where | What |
|---|---|
| `binary.zig` | Modules were run without validation: 1,050 modules of the specification's suite that are invalid were accepted. `validate.zig` is the specification's algorithm and runs in `parse`. |
| `interpreter.zig` | A guest could end the host's process: `i32.rem_s` of the least number by -1, an `i32.const` in an element of functions, 40 buffers for `fd_write`. |
| `interpreter.zig` | An address and its offset were added in 32 bits, so that a sum past 4 GiB came out at the start of the memory. |
| `interpreter.zig` | Control flow: a branch back to a loop never ended, an `if` without `else` in a loop went wrong, `return` left values behind, a trap left operands for the next call. |
| `interpreter.zig` | `min` and `max` of NaN and of zeros, and `nearest`, gave other values than the specification's. |
| `interpreter.zig` | `memory.copy` and `memory.fill` did not read their immediates. The narrow loads and stores of i64 and the table instructions were missing. |
| `interpreter.zig` | The start function never ran. Imported globals that the host did not give were 0. |
| `interpreter.zig` | No limits: 43 bytes of module took 4 GiB, 159 bytes 1.5 GB in tables, 42 bytes 1.6 GB in locals of nested calls, and a loop ran for ever. `Limits` has a bound for each, and fuel. |
| `binary.zig` | The data count section was refused, and with it what clang and rustc make for bulk memory. A broken name of a custom section shifted what was read after it. |
| `wasi.zig` | The guest ran on after `proc_exit`. `fd_write` believed what the guest said of its buffers' sizes together. |
| `main.zig` | Exit code 256 became 0. `info` printed names with their control characters to the terminal. |

Each is shown by a test in `src/`, by the suite, or by both.

## Run

| What | How much | Result |
|---|---|---|
| The specification's suite, tag `wg-2.0`, without SIMD | 27,193 checks | all pass; also on macOS (arm64), and in Debug and ReleaseFast |
| | 223 checks | skipped: they share a memory, a table or a global between modules, which this library doesn't do |
| The same on `49ec5694` | | 22,533 pass, 3,539 fail, 4 files never end, 3 end the process |
| `tools/compare.py`: modules from wasm-tools' `smith`, and broken ones made from them, here and in wasmtime: valid or not, results, traps, memory, globals | 688,682 modules, 41,320,920 broken, 998,929 run with 3,564,621 calls | 4 differences, none a fault here, see below |
| `tools/bombs.py`: small and large modules meant to cost the decoder much | up to 60 MB | at worst 3.3 s and 1.13 GB |
| `tools/slow.py`: what a unit of fuel can cost | 20 kinds of loop | at most 12 ns |
| `tools/mutate.py` | 64 mutations | all red, `MUTATIONS.md` |

The four differences: two modules use the long form of a reference type (`0x63`), which came after 2.0 and which wasmtime reads although it is told not to; one had more memory in wasmtime than the comparison gives here; one imported a name twice with two types, which the comparison could not provide. The comparison knows the last two now. `zig-lens --strict` has no gating finding.

## Who uses it

Nobody in this repository. `scripts/smoke/wasm_runtime.sh` runs the program.

## Not there

SIMD, threads, modules that share anything with one another, and files in WASI: every call for a path or a directory answers ENOSYS.

## Not looked at

- Speed, but for the bound above.
- Big-endian and 32-bit systems.
- `fd_read` waits as long as the host's input does, whatever the fuel.
- The host's own functions: what a guest asks of them is theirs to refuse.
