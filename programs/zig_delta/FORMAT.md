# The zdelta patch format, version 1

A patch turns one file, the source, into another, the result. All numbers of a fixed size
are unsigned and little-endian. An applier has to refuse a patch that breaks any rule here.

## Header, 92 bytes

| Offset | Bytes | What |
|---:|---:|---|
| 0 | 8 | `7a 64 65 6c 74 61 00 01`: "zdelta", 0, and the version |
| 8 | 8 | Size of the source, at most 2^62 |
| 16 | 32 | SHA-256 of the source |
| 48 | 8 | Size of the result, at most 2^62 |
| 56 | 32 | SHA-256 of the result |
| 88 | 4 | The first four bytes of the SHA-256 of bytes 0 to 87, which find accidents only |

An applier compares the size and hash of the source before it uses any of it, and those of
the result before anybody else uses that. The hashes in the header are the patch's own
claims. Where the result has to be a certain file, its hash comes from somewhere trusted, and
the applier refuses the patch if the header has another.

## Body

One Zstandard frame (RFC 8878) without a dictionary, whose window is at most 8 MiB. The patch
ends where the frame ends. The frame holds segments, one after the other, until the result
has its size. If the result is empty, there are none.

### Segment

| Bytes | What |
|---:|---|
| 4 | Number of pieces P, 1 to 65536 |
| 4 | Length of the controls C |
| 4 | Length of the extra bytes E |
| 4 | Length of the coded differences D; C + E + D is at most 1048576 |
| C | Controls: P copy lengths, then P extra lengths, then P seeks |
| E | The extra bytes of all pieces |
| D | The coded differences of all pieces |

A control is a number of seven bits per byte, the lowest first. The highest bit is set in all
bytes but the last. It has at most 10 bytes and 64 bits, and its last byte is not 0 unless it
is the only one. A seek is signed, and written as 2n for n >= 0 and as -2n - 1 for n < 0.

The extra lengths add up to E, the controls are exactly C bytes long, and at least one of the
two lengths of a piece is not 0. If all copy lengths are 0, so is D.

### Piece

There is a position in the source, which is 0 at the start of the patch and goes on from
segment to segment. For each piece:

1. Add the seek to the position. It has to stay within 0 and the size of the source.
2. For each byte of the copy length, the next byte of the result is the sum modulo 256 of the
   byte at the position and the next difference. The position goes up by one. It must not
   leave the source.
3. The next bytes of the result are as many of the extra bytes as the extra length says.

The result must not become larger than the header says.

## Differences

The differences are coded bit by bit with an arithmetic coder. The odds of each bit come from
a model, which the applier keeps for the whole patch. All numbers here are whole; `>>` rounds
down, also for negative ones. Where nothing else is said they have 32 bits and wrap.

### Coder

For every segment with D > 0 it starts again: `low` = 0, `high` = 2^32 - 1, and `value` is the
first four bytes of the differences, the highest first. To decode a bit whose odds of being 1
are p / 4096, with p from 1 to 4095:

    mid = low + ((high - low) * p >> 12)          the product has 64 bits
    bit = 1 and high = mid if value <= mid, else bit = 0 and low = mid + 1
    while the highest bytes of low and high are the same:
        shift both, and value, left by 8; high |= 255; value |= the next byte

After the last bit of a segment exactly D bytes were read. An encoder ends with the four bytes
of `low`.

### Tables

    squash(x)  = 4096 / (1 + e^(-x/256)), rounded, within 1 and 4095       x from -2048 to 2047
    stretch(p) = 256 * ln(p / (4096 - p)), rounded, within -2047 and 2047  p from 1 to 4095
    share(n)   = 65536 / (n + 1.6), rounded                                n from 0 to 6

stretch(0) is -2047. The values of squash and then of stretch in order, each as 16 bits with
the lowest byte first, have the SHA-256
`067d27debb001f61de21ea166cf941964d50703c25adf4eb6ec0b9f7de52476d`.

    mix(a, b): x = (a xor b * 0x9E3779B1) * 0x85EBCA6B; the result is x xor (x >> 15)

### A bit seen in seven ways

A *set* has seven tables of 2^18 entries (odds, count), which start as (2048, 0), and 256 rows
of seven weights, which start as 20000. A bit is coded with seven numbers v[i] and a row w:

1. The entry of table i is number v[i] >> 14. x[i] = stretch(its odds).
2. s is the sum of x[i] * w[i], with 64 bits, >> 16, and then put within -2047 and 2047.
3. Code the bit with the odds p = squash(s).
4. e = (bit * 4096 - p) * 6. Each w[i] += (x[i] * e + 8192) >> 14, and is put within -2^20
   and 2^20.
5. In each entry, odds += ((4095 * bit - odds) * share(count) + 32768) >> 16, and count goes
   up by one, to 6 at most.

There are two sets, `zero` and `value`.

### A piece

The model also keeps `calm`, 256 numbers that start as 32768, and `calms` and `nonzero`, which
start as 0. At the start of every piece that copies, `history`, `last` and `into` are 0, and
`shift` is the position in the source minus that in the result, both where the piece starts.

While there are differences left in the piece:

- If `history` is 0 and there are 32 or more left, code one bit with the odds
  max(1, calm[calms] >> 4): it is 1 if the next 32 are all 0. If the bit is 1, calm[calms] +=
  (65535 - calm[calms]) >> 5, else calm[calms] -= calm[calms] >> 5. Then calms = (calms * 2 +
  bit) mod 256. If the bit is 1, `last` = 0, and the 32 differences are done.
- Otherwise, or after a 0, code the next 32 differences, or as many as are left, as follows.

For one difference, let q be its position in the source, B(i) the byte of the source at i, 0
outside of it, and W(i) the number in the four bytes from i on, the lowest first.

1. If the lowest four bits of `history` are 0, a field begins: `number` = W(q), `target` =
   number + q, `into` = 0, `field` = 0.
2. lane = q mod 4, a = q - lane, w = W(a). `aim` is
   - a + (w mod 2^26) * 4, if w and 0x7c000000 is 0x14000000 (a jump or call on ARM64);
   - (a >> 12) + ((w >> 29) and 3) + ((w >> 3) and 0x1ffffc) + 0x40000000, with a mod 2^32, if
     w and 0x9f000000 is 0x90000000 (the page of an address);
   - w otherwise.
3. The seven numbers are
   1. mix(history mod 2^16, 0)
   2. mix(mix(B(q), B(q-1)), mix(history mod 8, B(q-2) >> 4))
   3. mix(last, lane)
   4. mix(mix(target, into), mix(field, shift))
   5. mix(mix(target >> 10, into or B(q-1) * 256), mix(field, shift))
   6. mix(mix(aim >> 8, last mod 2^(8 * lane)), mix(lane, shift))
   7. mix(mix(number >> 8, into), field)
4. Code a bit with these, the set `zero` and the row `history` mod 256. It is 1 if the
   difference is not 0.
5. If it is 1, code the eight bits of the difference, the highest first, with the set `value`
   and the row min(into, 3) * 4 + lane. `node` starts as 1, and becomes 2 * node + bit after
   each. The seven numbers are mix(u, node * 0x2545F491) for each of these u:
   last mod 2^16; nonzero or 2^29; mix(B(q), (last mod 256) or (history mod 16) * 256); and
   numbers 4 to 7 of step 3. Then `nonzero` is the difference.
6. history = history * 2 + the bit of step 4. last = (last * 256 + the difference) mod 2^24.
   field = field * 256 + the difference. into goes up by one, to 7 at most.

## Memory

An applier needs the window, C + E + D bytes, about 7.4 MB for the model, and room to read the
source in parts. It reads the patch from start to end, and the source at any place.
