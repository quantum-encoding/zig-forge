# zig_ebpf

Writes, reads, checks and runs eBPF programs in Zig, without LLVM or libbpf, and loads them
into Linux through bpf(2): a library, and the command line tool `zbpf`.

```zig
const ebpf = @import("zig_ebpf");

var b: ebpf.Builder = .init(gpa);
defer b.deinit();
const out = b.label();
b.load(.w, .r2, .r1, 0); // r1 is a struct xdp_md: data
b.load(.w, .r3, .r1, 4); // data_end
b.mov(.r4, .r2);
b.alu(.add, .r4, 14);
b.jump(.r4, .gt, .r3, out);
b.load(.h, .r5, .r2, 12);
b.jump(.r5, .ne, 0xDD86, out);
b.ret(1); // XDP_DROP what is IPv6
b.place(out);
b.ret(2); // XDP_PASS
const code = try b.finish();
```

The same as text, in the syntax of LLVM: `ebpf.assemble(gpa, source, &report)`.

```
        r2 = *(u32 *)(r1 + 0)
        r3 = *(u32 *)(r1 + 4)
        r4 = r2
        r4 += 14
        if r4 > r3 goto out
        r5 = *(u16 *)(r2 + 12)
        if r5 != 0xdd86 goto out
        r0 = 1
        exit
out:    r0 = 2
        exit
```

- `insn`: the instructions of RFC 9669, and the load-acquire and store-release that came later.
  Decoding is strict: a field that an instruction does not use has to be zero.
- `assemble`, `disasm`: text both ways. The disassembler writes what `llvm-objdump` 22 writes;
  by default it also names helpers and says what a 64-bit immediate stands for.
- `Builder`: programs written in Zig, with labels.
- `check`: says in a sentence what the kernel would refuse, before the kernel does. See below.
- `Vm`: runs a program in user space, for tests. Memory is reached through a list of regions,
  steps are counted, and the caller supplies helpers and maps.
- `Object`: object files as clang writes them (`-target bpf -g`): programs with the functions
  they call, maps, global variables, BTF, and CO-RE relocations against any kernel's types.
- `section`: what the name of a section says about its program, with the names of libbpf.

Only on Linux:

- `linux`: maps, loading with the verifier's log, and test runs in the kernel.
- `attach`: links for XDP, tcx, tracepoints, raw tracepoints, kprobes and cgroups; filters of
  traffic control through netlink; the reader of a ring buffer.
- `loader`: all of an object file into the kernel, and its programs to their places.

The rest works without an operating system: the caller's allocator, no I/O.

```zig
var report: ebpf.object.Report = .{};
var object = try ebpf.Object.open(gpa, bytes, &report); // report.problem.text() says why not
defer object.close(gpa);
var loaded = try ebpf.loader.Loaded.load(gpa, &object, .{ .log = &log });
defer loaded.close(gpa);
const link = try loaded.attachProgram("count", .{ .interface = 2 });
defer link.close(); // detaches; so does the end of the process
```

## The tool

```
zbpf asm FILE [-o OUT]                        assemble
zbpf dis FILE [--llvm]                        print as text
zbpf check FILE [--xdp|--skb]                 look for what the kernel would refuse
zbpf run FILE [--memory FILE | --xdp PACKET]  run in user space, print r0
```

```
$ zbpf check drop.s --xdp
drop.s:4: 2: r2: the access is beyond what was compared with data_end
    w5 = *(u16 *)(r2 + 0xc)
```

## What the checker is, and is not

The kernel's verifier decides. The checker knows a few dozen mistakes: bad instructions and
jumps, dead code, registers that were never set or were lost in a call, accesses outside the
stack or beyond what was compared with `data_end`, lookups that are not compared with null,
arithmetic on pointers. **When it finds nothing, that says nothing.** It does not know which
helpers a program type may call, or what their arguments have to be, and it does not follow
variable offsets.

What it calls certain, the kernel refuses, unless values make sure that the instruction never
runs. `tools/verify` holds it to that: it changes random programs, asks both, and looks in the
verifier's own trace when they disagree.

## Object files

The file is not trusted: every offset, length and number is checked, names have a longest
length, sections may not overlap, and work and copies have limits: 64 maps, 1024 programs of a
million instructions, and 8 million instructions and 4 million lines and relocations in all
programs together, where a function that several programs call counts for each.
A file cannot name a map by a file descriptor of the process that loads it. What the kernel
makes of the program is still the kernel's verifier's to say, and loading one is an act of root.

A field that the kernel does not have makes the instruction a call to a function that does not
exist, as with libbpf; test with `bpf_core_field_exists` first.

## XDP from firewall rules

`zig build example` builds `zfw_xdp`, which makes an XDP program from a rule file of
`programs/zfirewall`:

```
zfw_xdp print RULES INTERFACE [all]
zfw_xdp attach RULES INTERFACE [all]
zfw_xdp compare SECONDS SEED [kernel]
```

The program remembers nothing, so it judges only what visibly starts something (a TCP SYN, a
ping, neighbour discovery) and passes on everything else, UDP included, to the stateful filter
behind it. `all` judges UDP and other protocols as well, for hosts that never send first.
`compare` makes random rules and packets and asks zfirewall, the interpreter and the kernel. The
program may not drop what zfirewall accepts, also as an answer to a packet that this host sent
before, and where zfirewall comes to its rules, the verdicts have to be the same.

## Not supported

- In object files: `bpf_core_type_matches`, kernel symbols and kfuncs, Kconfig values, maps in
  maps, the `maps` section from before libbpf 1.0, relocations with addends. Each is an error
  that says so. Pinning is reported in `Map.pinned` and left to the caller.
- Attaching: uprobes, fentry, LSM, iterators, struct_ops, sockmaps, multi-kprobes, netfilter.
- Kernels before 5.7, for links of cgroups; 5.9 for XDP, 5.15 for tracepoints and kprobes, 6.6
  for tcx.
- Big-endian machines and programs: not tested, and `linux` does not compile there.
- `may_goto` and `addr_space_cast`, which Linux 6.9 added; calls through a register.
- The interpreter has no helpers or maps of its own, and none of the socket buffer loads
  (`*(u8 *)skb[...]`). It fills the stack with zeros where the kernel leaves what was there.

## Tests

`zig build test` runs the unit and anchor tests and compiles the core for three freestanding
targets. `vectors/README.md` says where the anchors are from, `MUTATIONS.md` what was broken to
see the tests fail.

`zig build kernel-tools` builds three programs for Linux and root:

- `verify SECONDS SEED`: random programs run in the kernel and in the interpreter have to leave
  the same registers, stack and packet (Linux 6.6 or later).
- `ask`, through `tools/cases.py`: whether the kernel refuses every program in the unit tests
  that the checker calls certainly wrong.
- `live vectors/objects/live.bpf.o`: attaches one program of each kind, sees whether it does its
  work, and whether it stops when it is detached. The network part runs in a network namespace
  of its own.

`live`, `cases.py` and `zfw_xdp compare` were run on Linux 6.12.95 and 6.1.0-59 (Debian, x86-64),
`verify` on the first. On 6.1 everything but tcx attaches.
