# Audit of zig_zstd

26 December 2026, by a session that did not write the code, from commit `ed7f6cc7`. Zig 0.17.0 with
the forge's patches, x86_64 Linux.

## Read

All of `src/` but `cli/options.zig` and most of the tests, asking what somebody can do who writes the
frame, the .xz file or the dictionary: against RFC 8878, RFC 9659 and "The .xz File Format" 1.2.1.

## Found and mended

- **.xz, time.** Each block names the size of its dictionary, and the decoder took new memory whenever
  it was not the last block's. Builds with safety checks fill new memory, so that a file of 20,800 bytes
  whose blocks ask for 64 and 48 MiB in turn took 7.0 s in ReleaseSafe, and takes 0.02 s with memory that
  is kept and grows by doubling, within `memory_max`. ReleaseFast was not affected (0.007 s).

Nothing was found that reads or writes outside of memory, or that goes past `window_max` or `memory_max`.

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache | 46 of 46 |
| `tools/partners.zig`, ReleaseSafe, against libzstd 1.5.7 and liblzma 5.4.1 | ten minutes on 16 cores, 39.4 million streams: 4,746,171 taken by both, 34,126,907 by neither, the others are explained below; no byte differs |
| Mutations, `tools/mutate.py`, 2 of them new | 130 of 131 red; the one left is explained in `MUTATIONS.md` |
| 61,650 bytes of empty frames with each window from 1 KiB to 128 MiB in turn | 0.4 s in ReleaseSafe |
| `zig-lens --strict` | clean |

`tools/partners.zig` damages 1,295 files: 400 of zstd's `decodecorpus`, its golden files, 300 .xz files
with random filters, and those in `vectors/`. After damage to .xz the CRCs of the headers and the index
are made right again, so that it gets past them. What is taken here the partner has to take, with the same
bytes, and before an error the bytes have to agree as well.

What only the partner takes, sorted by the place that refuses it here:

- libzstd: bits left over in a Huffman stream (nearly nine in ten), an offset beyond the window, content
  of another size than the header has, and once a table of weights that names a weight there cannot be.
- libzstd: a window that is too large, when frame and output are in one piece. zstd does not look at its
  limit then; no memory for the window is needed.
- libzstd: frames of zstd 0.7, from before the standard, which begin with another number.
- liblzma: a check of an unknown kind. It passes over it, and here that is `Unsupported` unless checksums
  are ignored.

What liblzma 5.4 refuses and is taken here: the filter for RISC-V, which it has since 5.6, and a dictionary
over its memory limit in a block that says that it holds little; the memory taken here is for that little.

## Not looked at

`cli/options.zig`; 32-bit and big-endian targets; whether the encoder's work can be made much worse than
zstd's by chosen data; dictionaries as input of `partners` (`tools/fuzz.zig` has them).
