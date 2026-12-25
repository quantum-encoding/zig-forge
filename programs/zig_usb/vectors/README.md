# Vectors

Nothing in here was made by the code it tests.

| file | what | from | licence |
|---|---|---|---|
| `descriptors.txt` | raw descriptors of 109 real devices, each with `lsusb`'s decoding | see below | CC-BY-4.0 (linuxhw/LsUSB), LGPL-2.1-or-later (libfprint) |
| `sources.sha256` | sha256 of every file `descriptors.txt` was made from | | |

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
