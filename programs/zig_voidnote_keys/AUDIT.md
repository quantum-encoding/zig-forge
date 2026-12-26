# Audit of zig_voidnote_keys

26 December 2026, by a session that did not write the code, from commit `92eb792d`. Zig 0.17.0 with the
forge's patches and Zig 0.16.0, x86_64 Linux.

## Read

All of `src/` and `build.zig`, asking whether a key can be guessed, and what is left of keys and secrets in
the instance's memory.

## Found and mended

- **Outside wasm** the random bytes were predictable. That build was meant for tests, but nothing kept it from
  being linked. They come from the operating system, and a target without a source does not compile.
- **A refused call, or a host whose random function throws,** left the key of the call before readable as the
  result.
- **The host had no place to write its input**, other than memory that may be the module's stack or data.
  `get_input_ptr`, `get_input_size` and `clear_input_buf` are for that.

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache | 18 of 18, with Zig 0.17.0 and 0.16.0 |
| The wasm module in Node: MACs and their verification, right and changed, against `node:crypto` | 20,000 cases: no difference |
| The same: 2,000 keys, a random function that throws, the input buffer after wiping | keys well-formed and all different, no result left, all zero |
| Building for wasm32-wasi, wasm64 and Windows | refused, as meant |
| 6 changes to the code, one at a time | a test fails for each |
| `zig-lens --strict` | clean |

## Not looked at, and left

- The Worker that hosts the module, and how it stores keys. Hosts that write input elsewhere than to
  `get_input_ptr` work as before, with the risk that this carries.
- Timing by measurement.
