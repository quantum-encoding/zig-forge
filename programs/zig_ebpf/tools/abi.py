#!/usr/bin/env python3
"""abi.py SRC/LINUX.ZIG BPF_H: where the kernel's header has the fields of union bpf_attr that
src/linux.zig uses, as tab separated struct, field, offset and size, by asking a C compiler."""
import os, re, subprocess, sys, tempfile

# How the header calls the parts of the union; the first three have no name.
PART = {"MapCreate": "", "MapElem": "", "ProgLoad": "", "TestRun": "test.", "LinkCreate": "link_create.",
        "LinkUpdate": "link_update.", "ProgAttach": "", "RawTracepoint": "raw_tracepoint.", "BtfLoad": ""}
RENAMED = {("LinkCreate", "extra"): "link_create.perf_event.bpf_cookie", ("LinkCreate", "extra2"): None}

text = open(sys.argv[1]).read()
text = text[text.index("pub const attr = struct"):]
lines = []
for name, body in re.findall(r"    pub const (\w+) = extern struct \{(.*?)\n    \};", text, re.S):
    for field in re.findall(r"^        ([a-z]\w*): ", body, re.M):
        c = RENAMED.get((name, field), PART[name] + field)
        if c:
            lines.append(f'printf("{name}\\t{field}\\t%zu\\t%zu\\n", offsetof(union bpf_attr, {c}), sizeof(((union bpf_attr *)0)->{c}));')
with tempfile.TemporaryDirectory() as tmp:
    src, exe = os.path.join(tmp, "a.c"), os.path.join(tmp, "a")
    with open(src, "w") as f:
        f.write(f'#include <stddef.h>\n#include <stdio.h>\n#include "{os.path.abspath(sys.argv[2])}"\nint main(void) {{\n' + "\n".join(lines) + "\nreturn 0; }\n")
    subprocess.run(["cc", src, "-o", exe], check=True)
    sys.stdout.write(subprocess.run([exe], check=True, capture_output=True, text=True).stdout)
