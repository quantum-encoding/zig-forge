# File format of zlogd

Each of the two logs is a directory of segments named `<16 hex digits>.zlog`. All integers are little-endian. A segment
is divided into blocks of 65536 bytes, counted from its start; no frame crosses a block boundary,
and the space left before one is zero.

| header | |
|---|---|
| 0 | `ZLOGSEG\x01` |
| 8, 12 | version (1), header length (128), u32 |
| 16, 24 | segment number, sequence number of the first entry, u64 |
| 32 | created, ns since 1970, i64 |
| 40 | boot id, 16 bytes |
| 56 | chain value at the end of the segment before, 32 bytes (zero for the first) |
| 88 | zero |
| 124 | CRC-32C of bytes 0 to 123 |

| frame | |
|---|---|
| 0, 4 | `zRec`, payload length u32 (at most 49152) |
| 8 | sequence number u64: one more than the entry before, across segments |
| 16 | chain value, 32 bytes |
| 48 | zero, u32 |
| 52 | CRC-32C of bytes 0 to 51 and the payload |
| 56 | the payload, then zeros to a multiple of 8 |

| payload | |
|---|---|
| 0, 8 | time i64, ns since 1970; monotonic time u64, ns |
| 16 | boot id, 16 bytes |
| 32–35 | severity, facility, source, flags: a byte each |
| 36, 38 | number of fields u16, zero u16 |
| 40 | fields: id u8, name length u8, value length u32, name, value |

Field ids and flags are in `src/entry.zig`. `tools/check_log.py` reads the format without any of
zlogd's code.

After damage a reader goes on at the next block boundary and nowhere else. It could find more by
looking for the next `zRec`, but a sender can put a perfect frame inside a message, and once the
bytes before it were damaged it would be read as an entry. The start of a block is never inside a
message. So one damaged byte can cost up to 64 KiB of entries, and `zlog` says how much.
