# Putting zig_luks under Zigix's filesystems

A plan, written against `zigix_dev/kernel` as it is in this repository. Nothing in the kernel has
been changed, and none of this has run in Zigix.

## What is there today

- Filesystems call `block_io.readSectors(sector: u64, count: u32, buf: [*]u8) bool` and
  `writeSectors(...)`: 512-byte sectors, function pointers set by `block_io.init`, with one global
  partition offset added by `setPartitionOffset` (`fs/ext3/block_io.zig`).
- `main.zig` probes virtio-blk, then NVMe, finds the root partition with GPT, sets the offset and
  mounts ext2/3/4.
- `drivers/virtio_blk.zig` and `drivers/nvme.zig` have no flush command.
- `mm/swap.zig` can evict pages. `arch/x86_64/cpurng.zig` has `fill(dest) bool`.

## What zig_luks offers it

`BlockDevice` is a pointer, a table of three functions (`read`, `write`, `flush`), a sector size
and a sector count. A driver is one, `CryptDevice` is one and stacks on another, and
`DeviceStorage` lets the header code run over one. Errors are distinct, ranges are checked before
a driver sees them, and there is no global state, so two disks can differ.

## Steps

1. **Flush in the drivers.** virtio-blk: negotiate `VIRTIO_BLK_F_FLUSH` and send
   `VIRTIO_BLK_T_FLUSH`; NVMe: the Flush command (opcode 0). Everything said about power cuts in
   the README depends on it, and the ext3 journal needs it as much. Until then an unlocked volume
   can be read and written, but key slots should be changed elsewhere.
2. **A `BlockDevice` for each driver.** The adapter is small:

   ```zig
   fn read(_: *anyopaque, first: u64, buf: []u8) BlockDevice.Error!void {
       // The drivers take a u32 count and a buffer they can map for DMA: split and bounce here.
       if (!virtio_blk.readSectors(first, @intCast(buf.len / 512), buf.ptr)) return error.InputOutput;
   }
   ```

3. **A partition as a `BlockDevice`** with its own start and count, replacing the global offset.
   It also gives an end: today a sector past the partition reaches its neighbour.
4. **Unlock before mounting.** After GPT, read the first sector of the root partition. If it starts
   with `LUKS\xba\xbe`, open the header through `DeviceStorage`, ask for the passphrase on the
   console, `unlock`, build a `CryptDevice` and hand that to the filesystem. Three wrong tries,
   then stop; do not fall back to the ramfs as if the disk were empty.
5. **`block_io` over a `BlockDevice`.** Keep its two function pointers for the filesystems and
   point them at the mounted device, so that ext2/3/4 need no change. With 4096-byte crypt sectors
   (cryptsetup's default) a 512- or 1024-byte request needs read-modify-write; `DeviceStorage`
   over the `CryptDevice` does it. It is simplest to require volumes made with
   `--sector-size 512` at first.

## What the kernel has to decide

- **Argon2 memory.** The default slot needs 1 GiB for a moment. The allocator given to `Context`
  must reach that much, or the volume needs a cheaper slot
  (`zluks add-key --memory 65536 --time 4`). `kdf.Limits` should be set below what is free, so
  that a header asking for more is refused and does not exhaust memory.
- **Swap.** The volume key, the `CryptDevice` and the Argon2 memory must be on pages `mm/swap.zig`
  never evicts, and swap must not be on an unencrypted partition of the same machine.
- **Vector registers.** std.crypto uses AES-NI or the ARM crypto extensions if the kernel's target
  has them. Kernel code must then save that state around calls, or be built without the features;
  std falls back to a table-based AES with some, not complete, protection against cache timing.
- **Concurrency.** `CryptDevice` reads may overlap; writes share a scratch buffer and need a lock
  or one `CryptDevice` per processor.
- **Randomness.** Only `format`, key slot changes and `repair` need it. `cpurng.fill` fits
  `Entropy` as it is, on machines that have it.
