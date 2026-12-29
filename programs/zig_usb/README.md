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

## How it is built

| file | |
|---|---|
| `descriptor.zig` | descriptors, every length checked |
| `port.zig` | one port from connection to enumeration, as a pure state machine; root and hub ports share it |
| `enumeration.zig` | one device from address to drivers; one at a time, as USB requires |
| `host.zig` | device table, topology, teardown, controller restarts |
| `hub.zig`, `hid.zig`, `storage.zig`, `net.zig` | class drivers |
| `hid_report.zig`, `input.zig` | report descriptors; reports to keys and motion |
| `scsi.zig` | SCSI commands and Bulk-Only frames |
| `net_frames.zig` | Ethernet over USB: the formats of CDC-ECM and RNDIS |
| `hcd.zig` | what the core asks of a controller |
| `xhci.zig` | the controller |

### Hostile devices

Every byte from a device is untrusted. Descriptors are read through bounds checks and refused
whole when they do not hold together. Devices, hubs, inputs and disks come from fixed tables; a
report descriptor may make at most 512 fields, 2048 usage ranges, 32 nested collections and
64 Kibit reports. Every request has a deadline and every retry a limit: a port gets three tries, a disk
three reset recoveries, an input endpoint six errors, and a whole enumeration ten seconds. Names are
made printable, without characters that hide or turn the text round.

Enumeration is one at a time, so devices can delay each other. The bus goes round the root ports
in turns, then round the hubs behind one, so a hub with something new on every port takes one
turn and not fifteen. A turn lasts about 3 s for a device that never answers and at most about
11 s for one that answers just in time, plus 5 s when the controller's own Address Device command
hangs on it. A port whose device failed is switched off before the bus moves on.

An input report costs up to about 0.1 ms to decode (1024 bytes of single bits), and a high-speed
device may send 8000 a second: poll on a timer if one device must not fill a CPU.

What the stack cannot help: USB 2 has no authentication. A device can claim to be a keyboard and
type, and one behind a hub hears what the host sends to its neighbours. Ask the user before
trusting a new keyboard if that matters.

### When things go wrong

| | |
|---|---|
| stall, bus error, babble | the transfer comes back; Reset Endpoint and Set TR Dequeue Pointer; the driver clears the device's side |
| a transfer past its deadline | Stop Endpoint, then the same |
| a command that hangs | Command Abort; if that hangs too, controller reset |
| Stop Endpoint or Disable Slot that had to be aborted | controller reset, since it may still be using the memory |
| host system error, internal error, registers reading all ones | everything handed back, controller reset, devices found again; `controller_failed` when that fails |
| a disk out of step | Bulk-Only reset recovery with the data toggles started over on both sides, then a port reset |
| a network card out of step | a frame is lost. A halted pipe, and any sending one, is cleared when nothing waits on it, with the data toggles started over on both sides; six errors in a row end in a port reset |
| a SuperSpeed link that failed (Inactive) or never came up (Compliance), at which the port says that nothing is connected | warm reset. Compliance sends no event, so such ports are looked at once a second, unless the controller enters it only when asked (CTC). Behind a hub, Compliance is noticed only when the hub reports the port |
| a device that does not answer at first | 10 ms after its address was set, 50 ms before a request is sent again, and from try to try longer before the next reset |
| a port switched off by an over-current | powered again once the over-current is over |

## What is checked, and against what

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

## Adoption plan for Zigix

Written against `zigix_dev/kernel` in this repository; nothing there has been changed. Names are
that tree's.

1. **Glue, x86_64** (`drivers/usb.zig`, new). Find the controller with
   `pci.findByClass(0x0c, 0x03, 0x30)` and `pci.enableBusMastering`. Map BAR 0 with
   `vmm.mapMmio`, at least the length the BAR decodes (64 KiB is usual), and hand it to
   `Mmio.direct`. `dmaAlloc` is `pmm.allocPages` plus the HHDM address, zeroed; allocate the next
   power of two pages, naturally aligned, so no block crosses 64 KiB. `nowNs` comes from
   `tsc.ticks` and `tsc.mhz`. The allocator can be a fixed buffer; the test
   image gives it 512 KiB.
2. **Drive it by timer first.** Set `.interrupts = false` and call `poll` from the timer tick's
   bottom half when the time it returned has come (a null still needs a slow tick, say 10 ms,
   without interrupts). This needs no IRQ work and is enough for typing.
3. **Keyboard.** On `key`, translate usages to what `tty.receiveFromKeyboard` takes, the way
   `ps2_keyboard.irqHandler` does from scancodes, with shift, control and caps lock kept there;
   set the LED with `host.setLeds`. Add key repeat there, so PS/2 can share it. Laptops and
   desktops without PS/2 have a console from this step on.
4. **Pointer.** Feed `pointer` events to whatever carries input to zcomp. Scale `absolute` by the
   range that comes with it.
5. **Disk.** `block_io.init` takes synchronous `readSectors(sector, count, buf)` functions. Queue a
   `DiskRequest` with `done` waking the caller, and sleep (or, before the scheduler runs, loop on
   `poll`). The buffer must be physically contiguous: use a bounce buffer, as `nvme.zig` does.
   Sectors are 512 bytes there; multiply by `block_size / 512` for 4 KiB disks. A disk can
   go away: `gone` must reach the file system as an error and `disk_removed` must unmount.
6. **Interrupts.** Program MSI-X entry 0 (`image/main.zig`, `routeInterrupt`, is a working
   example for both architectures), have the handler schedule `poll`, and drop the timer to the
   time `poll` asks for.
7. **aarch64.** The same with `arch/aarch64/pci.zig`; check that DMA is coherent on the machine, or
   map the blocks uncached. On boards whose xHCI is not on PCI (Raspberry Pi 5, many SoCs) the
   window comes from the device tree and nothing else changes.
8. **Locking.** One spinlock taken with interrupts off around `poll`, `submitDisk` and `setLeds`.
   The callback runs under it: queue and wake there, do not sleep.

Step 1 to 3 can be tried under QEMU with `-device qemu-xhci -device usb-kbd` before any real
machine; the first real one should have a serial console, since its keyboard is what is on trial.
