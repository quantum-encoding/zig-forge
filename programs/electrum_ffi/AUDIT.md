# Audit of electrum_ffi

26 December 2026, by a session that did not write the code, from commit `92eb792d`. Zig 0.17.0 with the
forge's patches and Zig 0.16.0, x86_64 Linux.

## Read

All of `src/`, the header and `build.zig`, asking what a hostile or broken server can make a wallet believe.

## Found and mended

- **An error of the server, or a reply without a result, was an empty list** of coins or history. Both are errors.
- **Entries** without a hash were left out, and other fields that were missing or wrong became 0. One entry
  that is not whole fails the list.
- **More entries than the caller's buffer holds** were dropped without a word. The answer is
  `ELECTRUM_BUFFER_TOO_SMALL` with the buffer filled, and `NULL` and `0` give the count.
- **A reply of 760 KB** whose member names collide in a hash map took seconds. Members that nobody reads are
  skipped, not stored: 5 ms.
- `ELECTRUM_SERVER_ERROR` was never returned for the balance, and the message did not say that the server had
  answered with an error.
- `electrum_parse_balance_response` with a null pointer for the balance is refused in every build mode.

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache | 69 of 69, with Zig 0.17.0 and 0.16.0 |
| The core's tests as a 32-bit ARM program (QEMU) | 32 of 32 |
| Lists of coins and history, with fields changed, missing or of another type and bytes overwritten, against Python's `json` and the rules above; counts and small buffers too | 1,404,461 replies: no difference, but that Python rounds `5707e-557` to 0 and the library refuses it. Replies with a member twice, or fractions above 2^53, were not compared |
| 20 changes to the code, one at a time | a test fails for each |
| `zig-lens --strict` | clean |

`1000.0` is read as 1000: in JSON they are the same number.

## For callers

- The `id` of a reply is not compared with the request's. Whoever owns the socket has to do that.
- A server can leave out or invent transactions. Only a Merkle proof against a header the caller trusts shows
  that one is in a block.

## Not looked at, and left

- The transport and its TLS, which belong to the caller.
