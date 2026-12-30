# How zig_usb is tested

| anchor | where | count |
|---|---|---|
| `lsusb` (usbutils 020) decoding 73 devices from linux-hardware.org and 36 recorded by libfprint | `zig build test` | 109 devices, every field |
| hid-tools decoding the devices of its kernel tests | `zig build test` | 18 descriptors |
| hid-tools decoding the recordings of bentiss/hid-devices | `zig build recordings` | 149 descriptors (136 recordings), 400,446 reports, 6,972,470 values; 26 keys named in remarks. 231 more reports are decoded but not compared: hid-tools misreads their descriptor |
| QEMU 11.1's devices and controllers, both architectures | `zig build qemu` | 86 checks in 16 scenarios: keyboards, mice, tablets, disks and a network card, which speaks ECM and RNDIS, behind hubs and not, plugged and pulled, with a sector that cannot be read, and Ethernet frames of every length around a full packet |
| hid-tools decoding report descriptors made up at random (`tools/hid_vectors.py … random`) | `zig build recordings` | 100,000 descriptors, 640,364 reports, 7,590,398 values in the audit's run |

`zig build test` runs 177 tests. Beside the anchors they cover enumeration, hubs five deep, hot
unplugging at every moment, disks that break the transport in twelve ways, and devices answering at
random, over a scripted controller; and the xHCI driver over two register models. The first was
written by the driver's author. The second (`testing/adversary.zig`) was written during the audit,
from the specification alone: it moves single packets, keeps data toggles on both sides, takes
each 32-bit register write by itself and refuses any access to memory the driver does not hold.
QEMU is the third reading. 239 mutations are recorded in `MUTATIONS.md`, and `AUDIT.md` says what
the audit did.

Zig's coverage-guided fuzzer ran the descriptor parsers 200,788 times and the report descriptor
parser with the input decoder 208,956 times without a failure:

```sh
zig build test-hid -Dllvm -Dtest-filter=fuzz: --fuzz=200K --cache-dir DIR    # and test-descriptor
```

Starting from nothing, it reached few distinct paths (788 and 2,016). The deeper check is in the
suite itself: 75,000 seeded random mutations of real descriptors, 100,000 random SCSI replies,
and 150 runs of three devices answering at random.
