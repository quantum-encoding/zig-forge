# zig_usb

`zig_usb` is a USB host stack in pure Zig for xHCI controllers: it enumerates devices, runs hubs,
reads HID keyboards, mice and absolute pointers through their report descriptors, and reads and
writes Bulk-Only mass-storage disks, for a kernel that supplies DMA memory, a clock and the
controller's registers.

There is no OS call, no libc and no C in it. The core compiles for x86_64, aarch64 and riscv64
freestanding. **It has run on emulated controllers only** (QEMU's `qemu-xhci` and `nec-usb-xhci`);
no physical controller or device has been tried.

```sh
zig build test             # vectors, simulated devices and controllers, hostile input, freestanding check
zig build test-xhci        # one suite: descriptor, core, hid, storage, xhci, xhci_disk, adversary
zig build adversary -- 60  # hostile devices for that many seconds, a new seed for each life
zig build image            # bare-metal images for x86_64 and aarch64
zig build qemu             # the images against QEMU's devices, driven through QMP
zig build recordings -Drecordings=FILE    # 136 real HID recordings (vectors/README.md)
python3 -I tools/mutate.py ZIG            # mutation tests (MUTATIONS.md)
```

## Using it

```zig
var controller = try usb.xhci.Controller.init(gpa, platform, usb.Mmio.direct(bar0, bar0_len), .{});
var host = try usb.Host.init(gpa, platform, controller.controller(), .{ .ctx = me, .call = onEvent }, .{});
while (true) {
    const again = host.poll();      // does everything that can be done now
    sleepUntilInterruptOr(again);   // null: only an interrupt can bring news
}
```

`controller` and `host` must not move once made. Tear down with `controller.deinit()` first (it
stops the hardware), then `host.deinit()`.

What the embedder supplies (`src/platform.zig`):

| | |
|---|---|
| `dmaAlloc`, `dmaFree` | zeroed, physically contiguous, coherent memory with its bus address; blocks up to 64 KiB must not cross a 64 KiB boundary |
| `nowNs` | a monotonic clock |
| `relax` | a pause in the bounded waits of `xhci.Controller.init` and `deinit` |
| `cutOff` | optional: keeps a controller that neither halts nor resets off the bus (PCI: Bus Master Enable) before its memory is given back |
| `Mmio` | 32-bit reads and writes of BAR 0 (`Mmio.direct` for a mapped window) |
| an interrupt | call `poll` after it; or leave interrupts off (`.interrupts = false`) and poll on a timer |

`poll` never blocks: a dead controller is halted, reset and started again in steps, one a call.
One lock around `poll`, `submitDisk`, `sendFrame` and `setLeds` makes the stack usable from several
CPUs; it has none of its own.

What comes back, through one callback (`usb.Event`): devices attached, detached and refused;
`input_added`, then keys as HID usages with down and up, and pointer motion, buttons and wheel;
disks added and removed; network cards, which exist only with `max_networks` above 0, added,
their frames and links, and removed; the controller restarted or lost. Disk requests are queued with
`host.submitDisk` and end in the request's own `done`. `host.sendFrame` copies a frame and never
waits: after `Busy`, `network_ready` tells when there is room again.

The bytes of `network_frame` lie in the memory the controller writes received frames to, and are
the callback's only while it runs: the buffer goes back to the card right after. Copy the frame
first and check the copy, never the bytes in place, and keep no slice of them.

## Tests and details

`zig build test` runs the tests.

- [How it is built](docs/DESIGN.md)
- [How it is tested, and against what](docs/TESTING.md)
- [What the audit covered](AUDIT.md)

## Not supported

- Controllers other than xHCI (EHCI, OHCI, UHCI). xHCI drives low-, full- and high-speed devices itself.
- Network cards that speak neither CDC-ECM nor RNDIS (NCM, and makers' own protocols). Both have run against
  simulated cards and QEMU's, and no real card or phone. Of a device with both, ECM is taken. A receive buffer is not cleared after a plain bus error, and the frame that follows may be cut; the
  checksums of what is in it tell. An RNDIS device that ends a full transfer without an empty packet, as QEMU's
  does, has its last frame wait for the next one.
- Isochronous transfers, streams, UAS. A UAS disk is used through its Bulk-Only setting when
  that is setting 0, and otherwise not at all.
- Interface settings other than 0, but for a network card's data; multiple transaction translators (a hub that has them runs with one).
- CLEAR_TT_BUFFER after an error on a low- or full-speed device behind a high-speed hub: bulk and
  control endpoints there may need the port reset that follows repeated errors.
- Suspend, remote wakeup, link power management, USB role switching, xHCI debug capability.
- Touchscreens, pens, gamepads; HID devices that need a feature report first. Key repeat and
  key maps are the consumer's.
- Custom speed ids in the Supported Protocol capability; the default ones are assumed.
- High-speed and SuperSpeed *hubs* have only been run in simulation: QEMU's hub is a USB 1.1 one.
- Controllers whose page size is not 4 KiB, big-endian CPUs, DMA that is not cache coherent.
- More than 254 housekeeping commands at once: with tables much larger than the default ones (32
  devices, 8 hubs, 16 inputs, 8 disks), many endpoints failing together reset the controller.
- A controller that cannot even be reset (`controller_failed`): requests are handed back, but it
  may still write to their memory. Take away its bus mastering before using that again.
- Disks with blocks other than 512, 1024, 2048 or 4096 bytes.
- A disk that gives a wrong residue with every command, and also drops part of a write: nothing on
  the bus shows it.
- A disk that was reset, if the one status that would lead to its unit attention is lost on the
  wire as well: a flush may then pass over writes that are gone.
