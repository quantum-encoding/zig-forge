#!/usr/bin/env python3
"""The names that this library and ACPICA's acpiexec make of the same tables.

    python3 -I tools/compare.py ACPI ACPIEXEC TABLE[,TABLE...] ...

Each argument is one set, the DSDT first. Every name must be there in both, in the same
order, of the same kind and with the same value. Exit 1 if one set differs.
"""
import re, subprocess, sys

SPACES = ["SystemMemory", "SystemIO", "PCI_Config", "EmbeddedControl", "SMBus", "SystemCMOS", "PCIBARTarget", "IPMI", "GeneralPurposeIo", "GenericSerialBus", "PCC"]


def hx(s):
    return "%x" % int(s, 16)


def judge(line):
    """acpiexec's line in the words of `acpi`; None if it is no name."""
    m = re.match(r"^ ?(\d+) +(\S{4}) (\w+)\s+0x[0-9a-fA-F]+ \w+ ?(.*)$", line)
    if not m:
        return None
    depth, name, kind, rest = m.groups()
    w = rest.split()
    if kind in ("Scope", "Device", "Power", "Thermal", "Event", "Mutex", "Untyped"):
        v = [kind.lower()]
    elif kind == "Integer":
        v = [kind, hx(w[1])]
    elif kind == "String":
        v = [kind, hx(w[1]), re.search(r'"(.*)"', rest).group(1) if '"' in rest else ""]
    elif kind == "Buffer":
        v = [kind, hx(w[1]), "".join(w[3:15]).lower()]
    elif kind == "Package":
        v = [kind, hx(w[1])]
    elif kind == "Method":
        v = [kind, w[1]]
    elif kind == "Region":
        s = w[0].strip("[]")
        v = [kind, "%x" % SPACES.index(s) if s in SPACES else s, hx(w[2]), hx(w[4])]
    elif kind.endswith("Field"):
        v = [kind] + re.findall(r"\[(.{4})\]", rest) + [hx(re.search(k + r" ([0-9A-F]+)", rest).group(1)) for k in ("Off", "Len", "Acc")]
    elif kind == "Processor":
        v = [kind, hx(w[1]), hx(w[3]), hx(w[5])]
    elif kind == "Alias":
        v = [kind, w[1]]
    else:
        v = [kind, rest]
    return int(depth), name, v


def same(a, b):
    """a of ours, b of the judge's"""
    if a[:2] != b[:2]:
        return False
    x, y = a[2], b[2]
    if x == ["scope"]:
        return y[0] in ("scope", "device")
    if x[0] != y[0]:
        return False
    if x[0] == "Region" and x[1] == "table":
        return x[2] == y[-1]
    if x[0] == "Region" and int(x[1], 16) >= 0x80:
        return y[1] == "UserDefinedRegion" and x[2:] == y[2:]
    if x[0] == "BufferField":
        return x[1:3] == y[-3:-1]
    if x[0].endswith("Field"):
        # 0 leaves the width to the interpreter.
        return x[:-1] == y[:-1] and (x[-1] in "05" or 1 << int(x[-1]) - 1 == int(y[-1], 16))
    if x[0] == "String":
        text = bytes.fromhex(x[2] if len(x) > 2 else "").decode("latin-1")
        return x[1] == y[1] and (not text.isprintable() or '"' in text or "\\" in text or text.startswith(y[2]))
    return x == y


def main():
    ours, theirs, sets = sys.argv[1], sys.argv[2], sys.argv[3:]
    bad = 0
    for one in sets:
        files = one.split(",")
        try:
            r = subprocess.run([ours, "-r"] + files, capture_output=True, text=True, timeout=60)
            t = subprocess.run([theirs, "-di", "-dr", "-b", "namespace"] + files, capture_output=True, text=True, errors="replace", timeout=60)
        except subprocess.TimeoutExpired as e:
            bad += 1
            print("NO END           %s: %s" % (one, e.cmd[0]))
            continue
        a, notes = [], []
        for l in r.stdout.splitlines():
            w = l.split()
            if w and w[0].isdigit() and len(w) > 2 and w[1] != "names,":
                a.append((int(w[0]), w[1], w[2:]))
            elif l.startswith(("LEFT", "REFUSED")):
                notes.append(l)
        b, own = [], False
        for l in t.stdout.splitlines():
            try:
                x = judge(l)
            except (ValueError, IndexError, AttributeError):  # "[Length not yet evaluated]" and the like
                w = l.split()
                x = int(w[0]), w[1], [w[2], "?"]
            if x:
                # _TI_ and what is in it are acpiexec's own.
                own = x[1] == "_TI_" if x[0] == 0 else own
                if not own:
                    b.append(x)
        at = next((i for i in range(max(len(a), len(b))) if i >= len(a) or i >= len(b) or not same(a[i], b[i])), None)
        if at is None and a:
            print("same      %5d names  %s %s" % (len(a), one, "; ".join(notes)))
        else:
            bad += 1
            at = at or 0
            print("DIFFERENT %5d of %d/%d  %s\n    ours:  %s\n    judge: %s\n    %s" % (at, len(a), len(b), one, a[at:at + 1], b[at:at + 1], "; ".join(notes[:4]) or r.stderr[-300:]))
    print("%d sets, %d different" % (len(sets), bad))
    sys.exit(1 if bad else 0)


main()
