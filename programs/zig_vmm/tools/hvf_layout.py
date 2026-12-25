#!/usr/bin/env python3
"""Compare the numbers in src/hvf.zig with Hypervisor.framework's headers, on a Mac:

    python3 -I tools/hvf_layout.py
"""
import pathlib, re, subprocess, sys, tempfile

source = (pathlib.Path(__file__).resolve().parent.parent / "src/hvf.zig").read_text()
C = {"success": "HV_SUCCESS", "denied": "(uint32_t)HV_DENIED", "REG_X0": "HV_REG_X0", "REG_PC": "HV_REG_PC", "REG_CPSR": "HV_REG_CPSR"}
rows = []
for name, value in re.findall(r"pub const (\w+)(?:: Return)? = (0x[0-9a-f]+|\d+);", source):
    rows.append((name, int(value, 0), C.get(name, "HV_" + name)))
rows += [("sizeof(Exit)", 32, "sizeof(hv_vcpu_exit_t)"), ("sizeof(Vcpu)", 8, "sizeof(hv_vcpu_t)"), ("sizeof(Return)", 4, "sizeof(hv_return_t)")]
rows += [(f, at, f"offsetof(hv_vcpu_exit_t, {f})") for f, at in
         (("reason", 0), ("exception.syndrome", 8), ("exception.virtual_address", 16), ("exception.physical_address", 24))]
# A pointer of our signature must take the function without a cast.
kinds = {"u8": "uint8_t", "u16": "hv_sys_reg_t", "u32": "uint32_t", "u64": "uint64_t", "usize": "size_t", "bool": "bool",
         "Vcpu": "hv_vcpu_t", "*Vcpu": "hv_vcpu_t *", "*u64": "uint64_t *", "**Exit": "hv_vcpu_exit_t **", "*anyopaque": "void *"}
functions = []
for name, args, result in re.findall(r"^    (hv_\w+): \*const fn \((.*?)\) callconv\(\.c\) (\w+),", source, re.M):
    config = next(t for k, t in (("hv_gic", "hv_gic_config_t"), ("hv_vcpu", "hv_vcpu_config_t"), ("hv_vm", "hv_vm_config_t")) if name.startswith(k))
    c = [config if a.endswith("Object") else kinds[a.split(": ")[1]] for a in args.split(", ") if a]
    functions.append(f"{config if result == 'Object' else 'hv_return_t'} (*p_{name})({', '.join(c) or 'void'}) = {name};")
program = "#include <Hypervisor/Hypervisor.h>\n#include <stdio.h>\n#include <stddef.h>\n" + "\n".join(functions) + "\nint main(void) {\n" + \
    "".join(f'printf("%llu\\n", (unsigned long long)({c}));\n' for _, _, c in rows) + "}\n"
with tempfile.TemporaryDirectory() as d:
    (pathlib.Path(d) / "t.c").write_text(program)
    subprocess.run(["clang", "-o", f"{d}/t", f"{d}/t.c", "-framework", "Hypervisor"], check=True)
    said = [int(x) for x in subprocess.run([f"{d}/t"], capture_output=True, text=True, check=True).stdout.split()]
bad = [f"{n}: {ours}, the header has {theirs}" for (n, ours, _), theirs in zip(rows, said) if ours != theirs]
print("\n".join(bad + [f"{len(rows) - len(bad)} of {len(rows)} numbers and {len(functions)} functions agree with the headers"]))
sys.exit(bool(bad))
