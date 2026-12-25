#!/usr/bin/env python3
"""Decode HID reports with hid-tools and write down what it says.

    python3 -I tools/hid_vectors.py HID_TOOLS PARSE_WHEEL descriptors > vectors/hid.txt
    python3 -I tools/hid_vectors.py HID_TOOLS PARSE_WHEEL recordings HID_DEVICES/events > recordings.txt
    python3 -I tools/hid_vectors.py HID_TOOLS PARSE_WHEEL random COUNT SEED > random.txt

`descriptors` takes the report descriptors of real and awkward devices written out in hid-tools'
kernel tests and feeds each pseudo-random reports. `recordings` takes the hid-recorder files of
https://github.com/bentiss/hid-devices: descriptors and the reports the devices really sent.
`random` makes descriptors up; `zig build recordings -Drecordings=random.txt` compares them.

    D name
    R report descriptor
    # text       a remark in the recording, which there names the key just pressed
    E report     raw bytes
    e report     the same, from a device whose descriptor hid-tools misreads: not compared
    V start size usage value       one element of a variable field; start counts the id byte
    A start size count value...    one array field
"""
import ast, contextlib, glob, io, multiprocessing, os, random, sys

tools, wheel, mode = sys.argv[1:4]
sys.path[:0] = [tools, wheel]
from hidtools.hid import ReportDescriptor  # noqa: E402


def understood(rdesc):
    """False when a main item has several usage ranges, or ranges and single usages. Linux adds
    them all up in order; hid-tools remembers only the last range, so it is no judge."""
    ranges = singles = 0
    for i in rdesc.rdesc_items:
        if i.item == "Usage Maximum":
            ranges += 1
        elif i.item == "Usage":
            singles += 1
        elif i.item in ("Input", "Output", "Feature", "Collection", "End Collection"):
            if i.item == "Input" and (ranges > 1 or (ranges and singles)):
                return False
            ranges = singles = 0
    return True


def emit(rdesc, data):
    if not rdesc.judge:
        print("e " + bytes(data).hex())
        return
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
                rdesc.judge = understood(rdesc)
                print("D hid-tools tests_kernel/%s %s" % (os.path.basename(path), node.name))
                print("R " + bytes(raw).hex())
                for rid, report in sorted(rdesc.input_reports.items()):
                    for _ in range(6):
                        data = [rng.randrange(256) for _ in range(report.size)]
                        if report.numbered:
                            data[0] = rid
                        emit(rdesc, data)


def item(tag, v, signed=False, wide=None):
    """A short item of the smallest size that holds the value, or a needlessly large one."""
    for size in (1, 2, 4):
        lo, hi = (-(1 << (8 * size - 1)), (1 << (8 * size - 1)) - 1) if signed else (0, (1 << (8 * size)) - 1)
        if lo <= v <= hi and size >= (wide or 1):
            return [tag | (size if size < 4 else 3)] + list((v & ((1 << (8 * size)) - 1)).to_bytes(size, "little"))
    raise ValueError(v)


def made_up(rng):
    """One application collection with random fields, and the odd nesting, Push, Pop and page."""
    pages = [1, 7, 9, 12, 13, 0xFF00]
    out = item(0x04, 1) + item(0x08, rng.choice([2, 6])) + [0xA1, 1]
    ids = rng.sample(range(1, 256), rng.randrange(1, 4)) if rng.random() < 0.6 else [None]
    pushed = depth = 0
    for rid in ids:
        if rid is not None:
            out += item(0x84, rid)
        bits = 0
        for _ in range(rng.randrange(1, 9)):
            if rng.random() < 0.15 and depth < 5:
                out += item(0x08, rng.randrange(1, 60)) + [0xA1, rng.choice([0, 2])]
                depth += 1
            if rng.random() < 0.1 and pushed < 3:
                out += [0xA4]
                pushed += 1
            size = rng.choice([1, 1, 2, 3, 4, 7, 8, 8, 10, 12, 15, 16, 16, 24, 31, 32])
            count = rng.randrange(1, 9)
            out += item(0x04, rng.choice(pages), wide=rng.choice([1, 1, 2, 4]))
            # A minimum the size can hold, so both sides mean the same by it.
            # hid-tools reads a signed field of one bit as 0 or 1, Linux and the text as 0 or -1.
            signed = size > 1 and rng.random() < 0.5
            top = (1 << (size - 1)) - 1 if signed else (1 << min(size, 31)) - 1
            low = -(1 << (size - 1)) if signed else 0
            fields = [item(0x14, low, True), item(0x24, max(top, 0), True), item(0x74, size), item(0x94, count)]
            rng.shuffle(fields)
            out += sum(fields, [])
            kind = rng.random()
            if kind < 0.15:
                out += [0x81, rng.choice([1, 3])]
            else:
                array = rng.random() < 0.3
                first = rng.randrange(1, 200)
                if array or rng.random() < 0.5:
                    span = rng.randrange(1, 100) if array else rng.randrange(0, count + 3)
                    if rng.random() < 0.2:
                        page = rng.choice(pages) << 16
                        out += item(0x18, page | first, wide=4) + item(0x28, page | first + span, wide=4)
                    else:
                        out += item(0x18, first) + item(0x28, first + span)
                else:
                    for _ in range(rng.randrange(1, count + 2)):
                        wide = rng.random() < 0.2
                        out += item(0x08, (rng.choice(pages) << 16 if wide else 0) | rng.randrange(1, 300), wide=4 if wide else 1)
                out += item(0x80, 0 if array else rng.choice([2, 6]))
            bits += size * count
            if rng.random() < 0.15:  # an output or feature report between, which moves nothing
                out += item(0x08, 1) + item(rng.choice([0x90, 0xB0]), 2)
            if pushed and rng.random() < 0.3:
                out += [0xB4]
                pushed -= 1
                if rid is not None:
                    out += item(0x84, rid)
            if depth and rng.random() < 0.3:
                out += [0xC0]
                depth -= 1
        if bits % 8:
            out += item(0x74, 8 - bits % 8) + item(0x94, 1) + [0x81, 1]
    return out + [0xC0] * (depth + 1)


def made_up_batch(args):
    seed, count = args
    rng, out, refused = random.Random(seed), io.StringIO(), 0
    with contextlib.redirect_stdout(out):
        for n in range(count):
            raw = made_up(rng)
            try:
                rdesc = ReportDescriptor.from_bytes(raw)
            except Exception:
                refused += 1
                continue
            rdesc.judge = understood(rdesc)
            print("D random %d/%d" % (seed, n))
            print("R " + bytes(raw).hex())
            for rid, report in sorted(rdesc.input_reports.items()):
                for _ in range(4):
                    data = [rng.randrange(256) for _ in range(report.size)]
                    if report.numbered:
                        data[0] = rid
                    if rng.random() < 0.2:
                        data = data[: rng.randrange(1, len(data) + 1)]
                    emit(rdesc, data)
    if refused:
        sys.stderr.write("seed %d: hid-tools refused %d\n" % (seed, refused))
    return out.getvalue()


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
                rdesc.judge = understood(rdesc)
                print("D " + os.path.relpath(path, root))
                print("R " + bytes(raw).hex())
            elif line.startswith("E:") and rdesc:
                emit(rdesc, [int(x, 16) for x in f[3:]])
            elif line.startswith("# ") and rdesc:
                print(line.strip())
    return out.getvalue()


def recordings(root):
    paths = [(root, p) for p in sorted(glob.glob(root + "/**/*.hid", recursive=True))]
    with multiprocessing.Pool(2) as pool:
        for text in pool.imap(recording, paths):
            sys.stdout.write(text)


def made_up_all(count, seed):
    with multiprocessing.Pool(2) as pool:
        for text in pool.imap(made_up_batch, [(seed + i, 500) for i in range((count + 499) // 500)]):
            sys.stdout.write(text)


if __name__ == "__main__":
    print("# Made by tools/hid_vectors.py; do not edit. V and A lines are hid-tools' decoding.")
    if mode == "random":
        made_up_all(int(sys.argv[4]), int(sys.argv[5]))
    elif mode == "recordings":
        recordings(sys.argv[4])
    else:
        descriptors()
