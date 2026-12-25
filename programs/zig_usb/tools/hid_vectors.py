#!/usr/bin/env python3
"""Decode HID reports with hid-tools and write down what it says.

    python3 -I tools/hid_vectors.py HID_TOOLS PARSE_WHEEL descriptors > vectors/hid.txt
    python3 -I tools/hid_vectors.py HID_TOOLS PARSE_WHEEL recordings HID_DEVICES/events > recordings.txt

`descriptors` takes the report descriptors of real and awkward devices written out in hid-tools'
kernel tests and feeds each pseudo-random reports. `recordings` takes the hid-recorder files of
https://github.com/bentiss/hid-devices: descriptors and the reports the devices really sent.

    D name
    R report descriptor
    # text       a remark in the recording, which there names the key just pressed
    E report     raw bytes
    V start size usage value       one element of a variable field; start counts the id byte
    A start size count value...    one array field
"""
import ast, contextlib, glob, io, multiprocessing, os, random, sys

tools, wheel, mode = sys.argv[1:4]
sys.path[:0] = [tools, wheel]
from hidtools.hid import ReportDescriptor  # noqa: E402


def emit(rdesc, data):
    print("E " + bytes(data).hex())
    numbered = any(i.item == "Report ID" for i in rdesc.rdesc_items)
    rid = data[0] if numbered else -1
    report = rdesc.input_reports.get(rid)
    if report is None:
        return
    for f in report:
        if f.is_const:
            continue
        if f.start + f.size * f.count > len(data) * 8 or f.size > 32:
            continue
        if f.is_array:
            if f.usages:
                print("A %d %d %d %s" % (f.start, f.size, f.count, " ".join(str(v) for v in f.get_values(data))))
        elif f.usage & 0xFFFF or f.usage >> 16 == 7:
            print("V %d %d %x %d" % (f.start, f.size, f.usage, f.get_values(data)[0]))


def descriptors():
    rng = random.Random(1)
    for path in sorted(glob.glob(tools + "/tests_kernel/test_*.py")):
        for node in ast.parse(open(path).read()).body:
            if not isinstance(node, ast.ClassDef):
                continue
            for a in node.body:
                if not (isinstance(a, ast.Assign) and a.targets[0].id == "report_descriptor" and isinstance(a.value, ast.List)):
                    continue
                raw = ast.literal_eval(a.value)
                rdesc = ReportDescriptor.from_bytes(raw)
                print("D hid-tools tests_kernel/%s %s" % (os.path.basename(path), node.name))
                print("R " + bytes(raw).hex())
                for rid, report in sorted(rdesc.input_reports.items()):
                    for _ in range(6):
                        data = [rng.randrange(256) for _ in range(report.size)]
                        if report.numbered:
                            data[0] = rid
                        emit(rdesc, data)


def recording(args):
    root, path = args
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        rdesc = None
        for line in open(path, errors="replace"):
            f = line.split()
            if line.startswith("R:"):
                raw = [int(x, 16) for x in f[2:]]
                try:
                    rdesc = ReportDescriptor.from_bytes(raw)
                except Exception as e:  # hid-tools itself gives up on a few
                    sys.stderr.write("%s: %r\n" % (path, e))
                    rdesc = None
                    continue
                print("D " + os.path.relpath(path, root))
                print("R " + bytes(raw).hex())
            elif line.startswith("E:") and rdesc:
                emit(rdesc, [int(x, 16) for x in f[3:]])
            elif line.startswith("# ") and rdesc:
                print(line.strip())
    return out.getvalue()


def recordings(root):
    paths = [(root, p) for p in sorted(glob.glob(root + "/**/*.hid", recursive=True))]
    with multiprocessing.Pool(4) as pool:
        for text in pool.imap(recording, paths):
            sys.stdout.write(text)


print("# Made by tools/hid_vectors.py; do not edit. V and A lines are hid-tools' decoding.")
recordings(sys.argv[4]) if mode == "recordings" else descriptors()
