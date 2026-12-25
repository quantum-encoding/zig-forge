# Where the vectors are from

Nothing in the tables was made by zig_ebpf. The scripts that extracted it are in `tools/`.

| File | What | From | Script |
|---|---|---|---|
| `rfc9669.tsv` | All 168 rows of the instruction table | RFC 9669, Appendix A: https://www.rfc-editor.org/rfc/rfc9669.txt, sha256 `54f2d19798d73937befd63ebf7fa65f1a2f1d4a5be29404fb641ca73bb8a1469` | `rfc_table.py` |
| `conformance.tsv` | 313 programs, with memory and results | https://github.com/Alan-Jowett/bpf_conformance at `698e379525f44cf422bc1dbd43efe8495a76ab87`, assembled by its own `bpf_asm` | `conformance.py` |
| `llvm.tsv` | 856 instructions as text | `llvm-mc` and `llvm-objdump` 22.1.8 (Debian) | `llvm_text.py` |
| `attr.tsv` | Offsets and sizes in `union bpf_attr` | `include/uapi/linux/bpf.h` of Linux 6.12.95 (Debian), sha256 `3c1f4a8d8a8351099234e15d0db99d237f77e8e1cf8f9f5ce73725cfe0c570c0`, compiled | `abi.py` |
| `../src/helpers.tsv` | Numbers, names and argument counts of the helpers | the same header | `helpers.py` |
| `sections.tsv` | What sections mean | libbpf 1.1.2 (Debian), `libbpf_prog_type_by_name` | `sections.c` |
| `objects/*.libbpf.tsv` | The programs in `demo.bpf.o` and `core.bpf.o` as libbpf hands them to the kernel, the second relocated to the types in `target.o` | libbpf 1.1.2 (Debian) | `libbpf_dump.c` |

The objects are clang 22.1.8's work on the C files beside them, which were written for
zig_ebpf (`tools/objects.sh -22`):

```
f25e0096ad052f790189b1ffb3899d6527eea675a0190db7078c515680ec67eb  core.bpf.o
ca2ea9f217a83b1b7e481b6a6024b6a64e0a280e0f9cfa820559283cc567b081  demo.bpf.o
78b14329b45b8e4e66a1a8ddae29935dd36452fd3d9918aeb6e3fdc97db924ad  live.bpf.o
ca27959f274c325335a66b924dfae480bd737e9d72b2f94854a0fe380d1ee261  target.o
```

`llvm-objdump` leaves out the immediate of `r0 = *(u8 *)skb[r1 + 4]`, so those have 0 there.

The tests of bpf_conformance are under the MIT licence (Copyright (c) 2022 Alan Jowett;
Copyright (c) Microsoft Corporation) and the Apache License 2.0 (Copyright (c) Big Switch
Networks, Inc).
