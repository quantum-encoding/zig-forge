#!/usr/bin/env python3
"""Make vectors/descriptors.txt: raw USB descriptors with lsusb's decoding of them.

    python3 -I tools/lsusb_vectors.py LSUSB DUMPS_DIR LIBFPRINT_TESTS_DIR > vectors/descriptors.txt

DUMPS_DIR holds `lsusb -v` reports from https://github.com/linuxhw/LsUSB (file name = probe id).
Those are text, so the bytes are rebuilt from the published fields; the rebuilt bytes are then
given to a real lsusb (in a namespace that hides this machine's devices, tools/lsusb_ns.sh), and
a device is kept only when lsusb prints the published values again. LIBFPRINT_TESTS_DIR holds
umockdev recordings with the raw bytes as Linux read them; lsusb decodes those directly.

Nothing here shares code with src/descriptor.zig: the expected values are lsusb's.
"""
import glob, os, re, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
KEEP = re.compile(r"^\s+(bm?[A-Z]\w*|w[A-Z]\w*|i[A-Z]\w*|MaxPower|bcd\w+|id[VP]\w+|n[A-Z]\w+)\s+(\S+)")
SECTIONS = {"Device Descriptor": "dev", "Configuration Descriptor": "cfg", "Interface Descriptor": "if",
            "Endpoint Descriptor": "ep", "HID Device Descriptor": "hid", "HID Descriptor": "hid", "Interface Association": "iad"}


def number(s):
    s = s.rstrip(",")
    if s.startswith("0x"):
        return int(s, 16)
    if s.endswith("mA"):
        return int(s[:-2])
    if re.fullmatch(r"[0-9a-f]+\.[0-9a-f]{2}", s):
        a, b = s.split(".")
        return int(a, 16) << 8 | int(b, 16)
    return int(s)


def sections(text):
    """[(kind, {field: value, ...})] of one device; None when it has a descriptor we cannot rebuild."""
    out, cur = [], None
    for line in text.splitlines():
        s = line.strip()
        if s.startswith("** UNRECOGNIZED"):
            out.append(("raw", bytes.fromhex(s.split(":", 1)[1])))
            cur = None
            continue
        head = s[:-1] if s.endswith(":") else None
        if head in SECTIONS:
            cur = {}
            out.append((SECTIONS[head], cur))
            continue
        # What follows the configuration comes from other requests.
        if re.match(r"(Hub Descriptor|Binary Object Store|Device Status|Device Qualifier| ?Hub Port Status|.*Debug Descriptor)", line) :
            break
        if head and (head.endswith("Descriptor") or head.endswith("Capability")):
            return None
        m = KEEP.match(line)
        if m and cur is not None and m.group(1) not in cur:
            try:
                cur[m.group(1)] = number(m.group(2))
            except ValueError:
                return None
        elif m and cur is not None and m.group(1) == "bDescriptorType" and "34" == m.group(2):
            cur["reportType"] = 34
    # Some reports have this line blanked with the serial number; the listed configurations count.
    if out and out[0][0] == "dev":
        out[0][1].setdefault("bNumConfigurations", sum(k == "cfg" for k, _ in out))
    return out


def build(secs):
    le = lambda v: bytes([v & 255, v >> 8])
    out = b""
    ss = secs[0][1]["bcdUSB"] >= 0x300
    for kind, f in secs:
        if kind == "raw":
            out += f
        elif kind == "dev":
            out += bytes([18, 1]) + le(f["bcdUSB"]) + bytes([f["bDeviceClass"], f["bDeviceSubClass"], f["bDeviceProtocol"], f["bMaxPacketSize0"]]) + \
                le(f["idVendor"]) + le(f["idProduct"]) + le(f["bcdDevice"]) + bytes([f["iManufacturer"], f["iProduct"], f["iSerial"], f["bNumConfigurations"]])
        elif kind == "cfg":
            out += bytes([9, 2]) + le(f["wTotalLength"]) + bytes([f["bNumInterfaces"], f["bConfigurationValue"], f["iConfiguration"], f["bmAttributes"], f["MaxPower"] // (8 if ss else 2)])
        elif kind == "if":
            out += bytes([9, 4, f["bInterfaceNumber"], f["bAlternateSetting"], f["bNumEndpoints"], f["bInterfaceClass"], f["bInterfaceSubClass"], f["bInterfaceProtocol"], f["iInterface"]])
        elif kind == "ep":
            out += bytes([f["bLength"], 5, f["bEndpointAddress"], f["bmAttributes"]]) + le(f["wMaxPacketSize"]) + bytes([f["bInterval"]]) + bytes(f["bLength"] - 7)
            if "bMaxBurst" in f:
                # wBytesPerInterval is not printed; an interrupt endpoint's packet size stands in.
                out += bytes([6, 0x30, f["bMaxBurst"], 0]) + le(f["wMaxPacketSize"] if f["bmAttributes"] & 3 == 3 else 0)
        elif kind == "hid":
            if f["bNumDescriptors"] != 1:
                return None
            out += bytes([9, 33]) + le(f["bcdHID"]) + bytes([f["bCountryCode"], 1, 34]) + le(f["wDescriptorLength"])
        elif kind == "iad":
            out += bytes([8, 11, f["bFirstInterface"], f["bInterfaceCount"], f["bFunctionClass"], f["bFunctionSubClass"], f["bFunctionProtocol"], f["iFunction"]])
    # A section this script does not know (CDC, audio) leaves a hole: the lengths tell.
    at = 18
    while at < len(out):
        at += out[at + 2] | out[at + 3] << 8
    return out if at == len(out) else None


def facts(secs):
    """The numbers the Zig test compares, in descriptor order."""
    names = {"dev": ["bcdUSB", "bDeviceClass", "bDeviceSubClass", "bDeviceProtocol", "bMaxPacketSize0", "idVendor", "idProduct", "bcdDevice", "iManufacturer", "iProduct", "iSerial", "bNumConfigurations"],
             "cfg": ["wTotalLength", "bNumInterfaces", "bConfigurationValue", "iConfiguration", "bmAttributes", "MaxPower"],
             "if": ["bInterfaceNumber", "bAlternateSetting", "bNumEndpoints", "bInterfaceClass", "bInterfaceSubClass", "bInterfaceProtocol", "iInterface"],
             "hid": ["bcdHID", "bCountryCode", "wDescriptorLength"],
             "ep": ["bEndpointAddress", "bmAttributes", "wMaxPacketSize", "bInterval", "bMaxBurst"]}
    return [kind + "".join(" %d" % f.get(n, 0) for n in names[kind]) for kind, f in secs if kind in names]


def lsusb(binary, blobs):
    """{n: text} for n-th blob."""
    out = {}
    for base in range(0, len(blobs), 100):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR", "/tmp")) as d:
            for i, b in enumerate(blobs[base:base + 100], 2):
                os.mkdir("%s/%d" % (d, i))
                open("%s/%d/descriptors" % (d, i), "wb").write(b)
                open("%s/%d/speed" % (d, i), "w").write("480\n")
            text = subprocess.run(["sh", HERE + "/lsusb_ns.sh", d, binary], capture_output=True, text=True, check=True).stdout
        for part in re.split(r"(?m)^(?=Bus \d+ Device )", text):
            m = re.match(r"Bus \d+ Device (\d+)", part)
            if m:
                out[base + int(m.group(1)) - 2] = part
    return out


def main():
    binary, dumps, fprint = sys.argv[1:4]
    items = []  # (source, bytes, published facts or None)
    seen = set()
    seen_classes = {}
    skipped = 0
    for path in sorted(glob.glob(dumps + "/*")):
        for part in re.split(r"(?m)^(?=Bus \d+ Device )", open(path, errors="replace").read()):
            m = re.match(r"Bus \d+ Device \d+: ID (\S+)", part)
            if not m or m.group(1) in seen:
                continue
            try:
                secs = sections(part)
                blob = build(secs) if secs else None
            except (KeyError, ValueError, IndexError):
                blob = None
            if blob is None:
                skipped += 1
                continue
            classes = tuple(sorted({f["bInterfaceClass"] for k, f in secs if k == "if"}))
            # A handful of each shape says as much as hundreds.
            if seen_classes.get(classes, 0) >= 14:
                continue
            seen_classes[classes] = seen_classes.get(classes, 0) + 1
            seen.add(m.group(1))
            items.append(("linuxhw/LsUSB probe %s, %s" % (os.path.basename(path), m.group(1)), blob, facts(secs)))
    raw = set()
    for path in sorted(glob.glob(fprint + "/*/device")):
        for line in open(path, errors="replace"):
            if line.startswith("H: descriptors="):
                b = bytes.fromhex(line.split("=")[1])
                if b[8:12] not in raw:
                    raw.add(b[8:12])
                    items.append(("libfprint tests/%s/device, %04x:%04x" % (path.split("/")[-2], b[8] | b[9] << 8, b[10] | b[11] << 8), b, None))
    decoded = lsusb(binary, [b for _, b, _ in items])
    print("# Made by tools/lsusb_vectors.py; do not edit. H = raw bytes, the rest is lsusb's decoding.")
    kept = 0
    for i, (source, blob, published) in enumerate(items):
        got = facts(sections(decoded[i])) if i in decoded and sections(decoded[i]) else None
        if got is None or (published is not None and got != published):
            sys.stderr.write("dropped: %s\n" % source)
            continue
        kept += 1
        print("D " + source)
        print("H " + blob.hex())
        for f in got:
            print(f)
    sys.stderr.write("%d kept, %d could not be rebuilt from text\n" % (kept, skipped))


main()
