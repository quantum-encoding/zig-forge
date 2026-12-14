# GUI Roadmap — booting both arches to a graphical console and beyond

Scope for "boot with a GUI", staged from what exists today. Inventory audited
2026-07-18 (file references below are the authoritative starting points).

## Where we are

| Piece | x86_64 | aarch64 |
|---|---|---|
| Framebuffer from bootloader | **Works via Limine** (`kernel/limine.zig`, 1024x768x32 request in `limine.conf`) — but the repo's own UEFI `BOOTX64.efi` passes fb=0 (`bootloader_x86/main.zig:195`, TODO GOP) | **None** — `BOOTAA64.efi` passes fb=0 (`bootloader/main.zig:184`, TODO GOP) |
| Graphical text console | **Works** (`kernel/drivers/console.zig`: 8x16 VGA font, VT100/ANSI, scroll, serial mirror; visible via `run.sh --gui`) — hardcodes 32bpp BGRA, imports x86 serial directly | **None** (UART only) |
| Keyboard | **PS/2 works** (`kernel/drivers/ps2_keyboard.zig`, IRQ1 → serial input ring) | Serial RX only |
| Mouse / pointer | None | None |
| GPU/display driver (virtio-gpu, ramfb, VGA…) | None (PCI enumerates display class but binds nothing) | None |
| `/dev/fb` + userspace fb access | None (devfs: null/zero/urandom/serial0 only) | None |
| Device-memory mmap to userspace | None (mmap: anon, file-backed, hugetlb only; MAP_SHARED parsed but unimplemented) | Same |
| GUI-adjacent primitives | futex, epoll/poll, pipes, TCP sockets — present. Unix-domain sockets, shm/memfd — absent | Same |

Key fact: **the only working framebuffer today comes from Limine on the x86
BIOS/ISO path.** Both of our own UEFI bootloaders — which are what boot GCE
and the aarch64 targets — hand the kernel a zeroed framebuffer.

Display targets, honestly stated: local QEMU is the practical GUI target
(x86: OVMF/Limine; aarch64: EDK2 + `virtio-gpu-pci`, whose firmware exposes
GOP). GCE VMs have no display device by default; a GCE "virtual display"
device exists but is unverified for our stack — treat cloud as serial-only
until proven otherwise. Real boards (Orange Pi 6 Plus is already in
`uart.zig`) come after QEMU.

## Stage A — graphical console on both arches (the "boot with a GUI" MVP)

1. **GOP in both UEFI bootloaders.** `LocateProtocol(GraphicsOutputProtocol)`,
   pick a mode (prefer 1024x768 or native), stash base/size/pitch/format in
   BootInfo (fields already exist on both sides: `bootloader*/boot_info.zig`,
   `kernel/boot_info.zig`, `kernel/arch/aarch64/boot_info.zig` — currently
   always 0). Smallest possible change with the biggest unlock.
2. **Make `console.zig` portable.** Split the x86 serial import behind a thin
   arch hook (serial mirror on x86, UART mirror on aarch64); honor the pixel
   format mask fields it already parses instead of assuming BGRA; accept a
   framebuffer from BootInfo as well as Limine.
3. **aarch64 console bring-up in QEMU:** `-device virtio-gpu-pci` + EDK2 GOP
   gives a linear framebuffer without writing a GPU driver. Map it
   write-combining (we now have `vmm.mapMmio`-style precedent on x86; the
   aarch64 MMU needs the equivalent normal-NC attribute).
4. Exit criterion: `run_uefi_x86.sh --gui` and a new `run_uefi_aarch64.sh
   --gui` both show the boot log + login prompt on a graphical console, kernel
   self-tests passing as today.

Dependencies: none beyond current tree. This stage is bootloader + console
work only — no new drivers, no userspace changes.

## Stage B — input for the console

- **aarch64:** virtio-input (keyboard first; same virtqueue plumbing style as
  virtio-blk/net in `kernel/arch/aarch64/virtio_mmio.zig` / virtio-pci). Feed
  the existing UART RX ring so zlogin/zsh need zero changes.
- **x86:** PS/2 already feeds the input ring; nothing needed for the MVP.
- Mouse (virtio-tablet / PS/2 aux) is NOT needed for the console MVP — defer
  to Stage D.

## Stage C — userspace framebuffer access

What a userspace GUI needs from the kernel, all currently absent:

1. `/dev/fb0` in devfs with `read/write/ioctl` (FBIOGET_VSCREENINFO-style
   geometry query) and an inode `.mmap` op.
2. **Device-memory mmap**: extend `kernel/mm/mmap.zig` to map a physical
   (framebuffer) range into a process VMA — the mechanism is the missing
   piece; W^X policy: RW, never X.
3. **MAP_SHARED for anonymous memory** (compositor⇄client buffers). memfd or
   plain shared-anon both work; futex already exists for synchronization.
4. Demo exit criterion: a `zfbdraw` userspace program mmaps `/dev/fb0` and
   renders (gradient + text), launched from zsh on the graphical console.

## Stage D — windowing (scope only; not the current ask)

- Simple compositor process owning `/dev/fb0`; clients connect over a local
  socket (needs unix-domain sockets, or reuse TCP on loopback — **note:
  loopback TCP is currently broken**, see PRODUCTION_ROADMAP), share buffers
  via Stage-C shared memory, damage-rect protocol.
- virtio-gpu driver becomes worthwhile here (resolution switching, multiple
  scanouts); mouse input (virtio-tablet) required.
- A terminal emulator client replaces the kernel text console as the primary
  interface.

## Suggested order & effort shape

Stage A is one focused sprint (two bootloader GOP implementations + console
portability) and delivers the headline "both OSes boot with a GUI". Stage B
adds one virtio-input driver. Stage C is kernel-mm work with a small demo
payoff. Stage D is a project of its own — scope it after A–C ship.
