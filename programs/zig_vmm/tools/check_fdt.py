#!/usr/bin/env python3
"""Compare the arm64 machine's device tree with the one QEMU makes for its `virt` machine.

    zig build print-fdt > tree.dtb && python3 -I tools/check_fdt.py tree.dtb

Needs dtc and qemu-system-aarch64. dtc must read the tree without a remark, and every
property that both have in a node of the same name must be equal, but for those in EXPECTED.
"""
import re, subprocess, sys, tempfile

# Interrupts of virtio-mmio are level (4) here: that is how the devices drive them.
EXPECTED = {
    ("/", "model"), ("/", "interrupt-parent"), ("/chosen", "rng-seed"), ("/chosen", "kaslr-seed"),
    ("/psci", "compatible"),         # QEMU also names the version before 0.2
    ("/cpus/cpu@0", "compatible"), ("/cpus/cpu@1", "compatible"),
    ("/timer", "compatible"),        # QEMU's first name is a processor of 2011's
    ("/timer", "interrupts"),        # the same numbers; QEMU adds GICv2's processor mask
}


def parse(source):
    """{path: {property: text}} of dtc's output."""
    nodes, path = {}, []
    for line in source.splitlines():
        line = line.strip()
        if m := re.fullmatch(r"([^\s=]+) \{", line):
            path.append("" if m[1] == "/" else m[1])
            nodes["/".join(path) or "/"] = {}
        elif line == "};":
            path.pop()
        elif path and (m := re.fullmatch(r"([^\s=]+)(?: = (.*))?;", line)):
            nodes["/".join(path) or "/"][m[1]] = m[2] or ""
    return nodes


def dts(file):
    r = subprocess.run(["dtc", "-I", "dtb", "-O", "dts", file], capture_output=True, text=True, check=True)
    return parse(r.stdout), r.stderr


mine, said = dts(sys.argv[1])
assert not said, said
with tempfile.NamedTemporaryFile() as f:
    subprocess.run(["qemu-system-aarch64", "-net", "none", "-M", f"virt,gic-version=3,its=off,dumpdtb={f.name}", "-m", "1G", "-smp", "2", "-display", "none"],
                   check=True, capture_output=True)
    theirs, _ = dts(f.name)

phandles = {props["phandle"]: path for nodes in (mine, theirs) for path, props in nodes.items() if "phandle" in props}
same, wrong = 0, []
for path, props in mine.items():
    if path not in theirs:
        wrong.append(f"{path}: QEMU has no such node")
        continue
    for name, value in props.items():
        other = theirs[path].get(name)
        if other is None or name == "phandle" or (path, name) in EXPECTED:
            continue
        if name == "clocks":  # numbers of nodes, chosen freely
            value, other = value.count("0x"), other.count("0x")
        if name == "interrupts" and "virtio_mmio" in path:
            value, other = value.rsplit(" ", 1)[0], other.rsplit(" ", 1)[0]
        if path == "/intc@8000000" and name == "reg":  # QEMU leaves room for 123 processors
            value, other = value.split()[:7], other.split()[:7]
        if value == other:
            same += 1
        else:
            wrong.append(f"{path} {name}: {value}, QEMU has {other}")
assert mine["/chosen"]["bootargs"] == '"a=\\"b c\\""' and mine["/chosen"]["linux,initrd-end"] == "<0x00 0x50001234>", mine["/chosen"]
assert len([p for p in mine if "virtio_mmio" in p]) == 32 and list(mine)[-3:] == ["/cpus", "/cpus/cpu@0", "/cpus/cpu@1"]
print("\n".join(wrong))
print(f"{same} properties in {len(mine)} nodes agree with QEMU, {len(wrong)} do not")
sys.exit(bool(wrong))
