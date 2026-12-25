# Audit of zig_usb

25 Dec 2026, starting from commit `27b3283e`. The auditor did not write the program.

**Verdict: promote in part.** Ready to be relied on: the descriptor parsers (`descriptor.zig`),
the HID report descriptor parser and input decoder (`hid_report.zig`, `input.zig`), the SCSI and
Bulk-Only frames (`scsi.zig`), and the core with its hub, HID and storage drivers over any
`hcd.Controller`. **Not yet: `xhci.zig`.** It does all that three models of a controller ask of
it, but it has not driven a physical one, and hardware is where such drivers fail. A run on a
real machine with a serial console is what is missing.

## Checked

- The first sentence of the README against the source, and every number in it by running it.
- The anchors. All 68 originals fetched again: the 30 files of linux-hardware.org, the 38 of
  libfprint and hid-tools, and the digest of the recordings match `vectors/`. `descriptors.txt`
  and `hid.txt` made again with an own build of `lsusb` are the same byte for byte. Nothing in
  the suite is a round trip.
- All of `src/` read; `xhci.zig` with the text of xHCI 1.2 beside it. The rules of USB 2.0, USB
  3.2, HID 1.11, Bulk-Only Transport and SCSI were applied from knowledge, without going through
  those documents clause by clause.
- A second model of an xHCI controller with devices of its own (`src/testing/adversary*.zig`),
  written from the specification. It works packet by packet, keeps data toggles on both sides,
  takes each 32-bit register write by itself, runs commands late, gives every DMA block an address
  above 4 GiB that is never used twice, and stops at any access to memory the driver does not hold.
  One life has a keyboard and a disk that behave among eight devices that do not: hubs, disks,
  keyboards and composites that stall, fall silent, lie about lengths and garble, plugged and
  pulled at random. In every eighth life memory runs out and controller commands hang.
  Checked throughout: no panic, no leak, every request back exactly once, no buffer touched after
  it is back, no read called good with bytes missing, the honest disk's data right, no key left
  down, the controller never restarted by a device alone, the keyboard found when plugged anew.
- That simulator for three hours of CPU time, ReleaseSafe: 63,999 lives, 896 million polls, 21
  million controller commands, 15 million disk requests that ended well and 65,335 that ended in
  an error. No check failed. The keyboard was found within 5.8 s of simulated time at worst.
- 100,000 report descriptors made up at random, with 640,364 reports: 7,590,398 values, all where
  hid-tools finds them. One class was left out because hid-tools differs from the text there.
- 110 mutations, 55 of them the auditor's, all red. 23 of the auditor's first 47 survived; 22
  showed a missing test and one a check that the host makes again.
- 107 tests in Debug, ReleaseSafe and ReleaseFast on Linux x86_64; the three freestanding builds;
  46 of 46 checks on QEMU, both architectures; the 136 recordings.
- The time one input report can take: about 0.1 ms at worst on a shared cloud CPU (up to 0.5 ms
  before), for a 1024-byte report of single bits.
- Zig's coverage-guided fuzzer: 208,956 runs of the HID parser and decoder, 200,788 of the
  descriptor parsers, no failure.
- `zig-lens --strict`: no gating finding.

## Changed

- A disk command that reports a recovered error is good only for the data that arrived.
- After reset recovery the controller's data toggles start over with the device's.
- Command Abort writes the ring's own address, so either half of the register may land first.
- A Stop Endpoint that had to be aborted ends in a controller reset before buffers go back.
- An endpoint is recognised as halted from its context too, and a transfer stopped on its
  neighbour's account goes on where it was.
- Running out of DMA memory while a device is opened frees what was given and nothing else.
- The bus goes round the root ports and hubs in turns; one enumeration has ten seconds; a port
  whose device failed is switched off first; a full device table gives the bus back.
- Ports are powered again after an over-current, on hubs and on the controller.
- Interrupt endpoints get no more bandwidth than they can use, whatever they ask for.
- Nothing below a full-speed hub is taken for a high-speed device.
- Names lose invisible and direction-changing characters.
- Key ranges are cleared as ranges.

## Not checked

- Physical controllers and devices, x86_64 or arm64; real DMA ordering; suspend and resume.
- High-speed and SuperSpeed hubs outside simulation.
- `image/` beyond running it, and the adoption plan in the README.
- Big-endian CPUs, page sizes other than 4 KiB.
- USB/IP or other wires that would let recorded hostile devices be replayed.

## Limits that stay

They are in the README: USB 2 does not authenticate devices, CLEAR_TT_BUFFER is not sent, very
large tables can outgrow the command ring, and a controller that cannot be reset must lose its bus
mastering before its memory is used again.
