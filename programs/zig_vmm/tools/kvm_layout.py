#!/usr/bin/env python3
"""Compare the numbers and layouts in src/kvm.zig with the C compiler and linux/kvm.h.

    python3 -I tools/kvm_layout.py        # from programs/zig_vmm, on x86_64 Linux with cc

Every constant of kvm.zig is compared by name, and every size and offset its comptime block
asserts, so an assertion there cannot be about the wrong number.
"""
import pathlib, re, subprocess, sys, tempfile

zig = pathlib.Path("src/kvm.zig").read_text()
STRUCT = dict(MemoryRegion="kvm_userspace_memory_region", IrqLevel="kvm_irq_level", Msi="kvm_msi",
              PitConfig="kvm_pit_config", IrqChip="kvm_irqchip", Regs="kvm_regs", Segment="kvm_segment",
              Table="kvm_dtable", Sregs="kvm_sregs", Fpu="kvm_fpu", CpuidEntry="kvm_cpuid_entry2",
              Cpuid="kvm_cpuid2", Msr="kvm_msr_entry", Run="kvm_run")
FIELD = {("Run", "exit"): "io"}
want = []  # (what, C expression, value)
for name, value in re.findall(r"^pub const ([A-Z][A-Z0-9_]+) = (0x[0-9a-f]+|\d+);", zig, re.M):
    want.append((name, "KVM_" + name, int(value, 0)))
exits = re.search(r"pub const Exit = enum\(u32\) \{(.*?)\}", zig, re.S).group(1)
for name, value in re.findall(r"(\w+) = (\d+),", exits):
    want.append((f"Exit.{name}", "KVM_EXIT_" + name.upper(), int(value)))
for t, value in re.findall(r"assert\(@sizeOf\((\w+)\) == (\d+)\)", zig):
    want.append((f"sizeOf {t}", f"sizeof(struct {STRUCT[t]})", int(value)))
for t, f, value in re.findall(r'assert\(@offsetOf\((\w+), "(\w+)"\) == (\d+)\)', zig):
    want.append((f"offsetOf {t}.{f}", f"offsetof(struct {STRUCT[t]}, {FIELD.get((t, f), f)})", int(value)))
elcr = int(re.search(r"pub const elcr = (\d+);", zig).group(1))
want.append(("elcr", "offsetof(struct kvm_pic_state, elcr)", elcr))
if len(want) < 50:
    sys.exit(f"only {len(want)} numbers found in kvm.zig: this script no longer reads it")
c = "#include <stdio.h>\n#include <stddef.h>\n#include <linux/kvm.h>\nint main(void){\n"
c += "".join(f'printf("%lu\\n", (unsigned long)({e}));\n' for _, e, _ in want) + "}\n"
with tempfile.TemporaryDirectory() as d:
    pathlib.Path(d, "k.c").write_text(c)
    subprocess.run(["cc", "-o", f"{d}/k", f"{d}/k.c"], check=True)
    got = subprocess.run([f"{d}/k"], check=True, capture_output=True, text=True).stdout.split()
bad = [(n, v, int(g)) for (n, _, v), g in zip(want, got, strict=True) if v != int(g)]
for n, v, g in bad:
    print(f"{n}: kvm.zig has {v:#x}, C has {g:#x}")
print(f"{len(want) - len(bad)} of {len(want)} agree with linux/kvm.h")
sys.exit(bool(bad))
