# Vectors

Nothing in here was made by the code it tests.

| file | what | from | licence |
|---|---|---|---|
| `descriptors.txt` | raw descriptors of 109 real devices, each with `lsusb`'s decoding | see below | CC-BY-4.0 (linuxhw/LsUSB), LGPL-2.1-or-later (libfprint) |
| `hid.txt` | 18 report descriptors, reports, and hid-tools' decoding | see below | GPL-2.0-only (hid-tools) |
| `sources.sha256` | sha256 of every file the two were made from | | |

## descriptors.txt

Made by `tools/lsusb_vectors.py` from

- <https://github.com/linuxhw/LsUSB> at `3b1ee387e93df2a09ebc82df7a3cd0b2298a5265`, the `lsusb -v`
  reports people sent to linux-hardware.org: 73 devices. The reports are text, so the script
  rebuilds the bytes from the printed fields, and keeps a device only if a real `lsusb`, given
  the rebuilt bytes, prints the published values again. Two things the reports do not say are
  filled in: `wBytesPerInterval`, and `bNumConfigurations` where the report has it blanked.
- <https://gitlab.freedesktop.org/libfprint/libfprint> at
  `e7d5dff00aec813df43ed8d13dcd5b5e6ee1ca9b`, `tests/*/device`: 36 devices recorded with
  umockdev, raw bytes as Linux read them.

The decoder is `lsusb` built from <https://github.com/gregkh/usbutils> at
`06df383d9deb6a3ccc3fb9eb1f271770409b777b` (020), run by `tools/lsusb_ns.sh` in a namespace where
the machine's own USB devices do not exist. usbutils' own tests carry no recorded descriptors.

## hid.txt

The report descriptors of 18 devices written out in the kernel tests of
<https://gitlab.freedesktop.org/libevdev/hid-tools> at
`f4a32530ea548df2ae5efd2ebfd16d4c3e658875` (GPL-2.0), pseudo-random reports for each, and
hid-tools' decoding of them: where each field starts, how wide it is, its usage and its value.
Made by `tools/hid_vectors.py … descriptors`, which needs hid-tools and the `parse` module
(1.22.4, wheel sha256 `ae430a4477316eed4a9710f642b2db968ec89d5d82e6b0908b8169673b476847`).

## Recordings, not in the repository

<https://github.com/bentiss/hid-devices> at `547829228561cf4ee613b8ad5dee0244f6b61a8c` holds
hid-recorder traces of real devices. It states no licence, so nothing of it is copied here:

```sh
git clone https://github.com/bentiss/hid-devices       # check out the commit above
python3 -I tools/hid_vectors.py HID_TOOLS PARSE_WHEEL recordings hid-devices/events > rec.txt
zig build recordings -Drecordings=rec.txt
```

`493466437abb8a37edc1dd9397d9e612ec646e690a10965d1d23c491b40531a8` is the sha256 of
`find events -name '*.hid' | LC_ALL=C sort | xargs -d '\n' sha256sum` there. Where a remark in a
recording names the key that was pressed, the key event must name it too.

`tools/hid_vectors.py HID_TOOLS PARSE_WHEEL random COUNT SEED` makes descriptors up instead and
writes the same format. It leaves out one case the two decoders disagree on: hid-tools reads a
signed field of one bit as 0 or 1, where HID 1.11 §6.2.2.7 and Linux have 0 or -1.
