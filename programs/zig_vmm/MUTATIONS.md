# Mutation tests

Each mutation breaks one rule in a copy of the source and runs `zig build unit` (Debug). It must
compile, and a test must fail; one that hangs does not count. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig      # from programs/zig_vmm, on x86_64 Linux
```

Recorded 25 Dec 2026 with Zig 0.17.0 (patched forge toolchain): 109 mutations, 109 red.

What survived at first, and what it showed:

- `elf-filesz`: the case also ran past the file's end, which another check refused first.
- `blk-short-header`: a cut-off header was refused by luck, by what was in the memory it was not read into.
- `rng-limit`: no test asked for more random bytes than one request gets.
- `linux-extent`: the case had an initrd, which found no room either.
- `arm-initrd`: no test had an initrd larger than the address of the space for it.
- `elf-machine`: the arm64 case had a wrong entry too, which another check refused first.
- A guard in virtio-mmio against moving a queue in use: it did nothing, as addresses are read once, when a queue is
  enabled. It is gone.
- `lock-exclusion` hung in one run: the test waited without end for a thread that had already passed.

One rule has no mutation: the bound on the buffers tried for one piece of console input
(`console.zig`, `left > 0`). A queue holds fewer buffers than the bound, so only a second processor
that keeps adding empty ones gets there, and no test does that.

`machine.zig`, `machine_hvf.zig` and the command line are not mutated: real guests test them
(`tools/check_linux.py`, `check_zigix.py`, `check_macos.py`). The `confined` check on macOS was seen to fail
before the machine closed the descriptors that it was started with.

| Mutation | Result | Tests that failed |
|---|---|---|
| `mem-end` | red | a range must be wholly inside one region; queue: what breaks the rules stops the device until a reset (2.1.2) |
| `mem-overlap` | red | regions may not overlap, wrap or be empty |
| `queue-size-power` | red | queue: areas must be aligned, in RAM, and of an allowed size (2.7) |
| `queue-align-desc` | red | queue: areas must be aligned, in RAM, and of an allowed size (2.7) |
| `queue-align-avail` | red | queue: areas must be aligned, in RAM, and of an allowed size (2.7) |
| `queue-align-used` | red | queue: areas must be aligned, in RAM, and of an allowed size (2.7) |
| `queue-desc-extent` | red | console: a huge chain prints a bounded part, and others get their turn after it; queue: areas must be aligned, in RAM, and of an allowed size (2.7); random driv |
| `queue-avail-extent` | red | interrupts: with EVENT_IDX only past the index the driver named (2.7.7); queue: areas must be aligned, in RAM, and of an allowed size (2.7); random drivers do n |
| `queue-used-extent` | red | interrupts: with EVENT_IDX only past the index the driver named (2.7.7); queue: areas must be aligned, in RAM, and of an allowed size (2.7); random drivers do n |
| `avail-index` | red | queue: what breaks the rules stops the device until a reset (2.1.2) |
| `desc-index` | red | queue: what breaks the rules stops the device until a reset (2.1.2); random drivers do no harm |
| `chain-length` | red | error: 'hostile_tests.test.queue: an indirect chain of the queue's size works, one longer does not' failed: |
| `indirect-negotiated` | red | queue: what breaks the rules stops the device until a reset (2.1.2) |
| `indirect-nested` | red | queue: what breaks the rules stops the device until a reset (2.1.2) |
| `indirect-next` | red | queue: what breaks the rules stops the device until a reset (2.1.2) |
| `indirect-ragged` | red | queue: what breaks the rules stops the device until a reset (2.1.2) |
| `indirect-empty` | red | queue: what breaks the rules stops the device until a reset (2.1.2) |
| `readable-first` | red | queue: what breaks the rules stops the device until a reset (2.1.2) |
| `no-interrupt-flag` | red | interrupts: INTA# until ISR is read, MSI-X by vector, masked ones kept |
| `event-idx` | red | interrupts: with EVENT_IDX only past the index the driver named (2.7.7) |
| `avail-event` | red | interrupts: with EVENT_IDX only past the index the driver named (2.7.7) |
| `unpop` | red | net: frames out and in, with the header of each interface |
| `features-offered` | red | features: only offered ones, only with VERSION_1, and only before FEATURES_OK |
| `features-version-1` | red | features: only offered ones, only with VERSION_1, and only before FEATURES_OK |
| `features-late` | red | features: only offered ones, only with VERSION_1, and only before FEATURES_OK |
| `features-legacy-mask` | red | the interface from before 1.0: queues by page number, ten byte network header |
| `driver-ok-alone` | red | another processor rewrites a request while it is served; blk: a header that is cut off is an error, not a guess; blk: a read-only disk is not written; blk: buff |
| `stop-after-trouble` | red | queue: what breaks the rules stops the device until a reset (2.1.2) |
| `tell-of-trouble` | red | queue: what breaks the rules stops the device until a reset (2.1.2) |
| `reset-features` | red | features: only offered ones, only with VERSION_1, and only before FEATURES_OK |
| `reset-queues` | red | queue: areas must be aligned, in RAM, and of an allowed size (2.7); queue: what breaks the rules stops the device until a reset (2.1.2) |
| `moving-queue` | red | queue: areas must be aligned, in RAM, and of an allowed size (2.7) |
| `config-end` | red | mmio: random accesses do no harm; random drivers do no harm |
| `blk-past-end` | red | blk: reads and writes land where they should, and nowhere past the end |
| `blk-first` | red | blk: reads and writes land where they should, and nowhere past the end |
| `blk-ragged` | red | blk: reads and writes land where they should, and nowhere past the end |
| `blk-read-only` | red | blk: a read-only disk is not written |
| `blk-sync` | red | blk: reads and writes land where they should, and nowhere past the end; blk: without the flush feature a finished write has been synced |
| `blk-status-place` | red | blk: a header that is cut off is an error, not a guess; blk: buffers may be divided anywhere (2.7.4.1); blk: reads and writes land where they should, and nowher |
| `blk-short-header` | red | blk: a header that is cut off is an error, not a guess |
| `net-long` | red | net: frames out and in, with the header of each interface |
| `net-short` | red | net: frames out and in, with the header of each interface; random drivers do no harm |
| `net-legacy-header` | red | the interface from before 1.0: queues by page number, ten byte network header |
| `net-small-buffer` | red | net: frames out and in, with the header of each interface |
| `blk-max` | red | a request is bounded, however large the disk |
| `console-max` | red | console: a huge chain prints a bounded part, and others get their turn after it |
| `batch-bytes` | red | console: a huge chain prints a bounded part, and others get their turn after it |
| `lock-exclusion` | red | one at a time, and nobody is passed over |
| `sandbox-live` | red | the kernel holds the process to it |
| `rng-limit` | red | rng: a large request gets the most there is for one |
| `msix-vector` | red | interrupts: INTA# until ISR is read, MSI-X by vector, masked ones kept |
| `msix-mask` | red | interrupts: INTA# until ISR is read, MSI-X by vector, masked ones kept |
| `msix-table-end` | red | random drivers do no harm |
| `isr-clears` | red | interrupts: INTA# until ISR is read, MSI-X by vector, masked ones kept |
| `window-bar` | red | BARs can be reached through configuration space (4.1.4) |
| `window-extent` | red | BARs can be reached through configuration space (4.1.4) |
| `window-length` | red | BARs can be reached through configuration space (4.1.4); random drivers do no harm |
| `bar-io-switch` | red | a BAR tells its size when all ones are written, and can be moved |
| `bar-extent` | red | a BAR at the top of the address space does not wrap; a BAR tells its size when all ones are written, and can be moved |
| `bar-read-only` | red | a BAR tells its size when all ones are written, and can be moved |
| `pci-one-bus` | red | only bus 0 and function 0 exist |
| `pci-one-function` | red | only bus 0 and function 0 exist |
| `uart-room` | red | input past the buffer is not taken |
| `uart-priority` | red | received data outranks an empty transmitter, and each is reset its own way |
| `uart-identify` | red | received data outranks an empty transmitter, and each is reset its own way |
| `s5-type` | red | only S5 with SLP_EN switches off |
| `s5-enable` | red | only S5 with SLP_EN switches off |
| `acpi-checksum` | red | every table adds up to zero |
| `linux-extent` | red | linux: refused |
| `linux-64-bit` | red | linux: refused |
| `linux-cmdline` | red | linux: refused |
| `linux-setup-end` | red | linux: refused |
| `initrd-floor` | red | linux: refused |
| `elf-file-extent` | red | arm64: damaged kernels do no harm; damaged kernels do no harm; elf: refused |
| `elf-filesz` | red | elf: refused |
| `elf-low` | red | elf: refused |
| `elf-top` | red | arm64: damaged kernels do no harm; elf: refused |
| `note-end` | red | damaged kernels do no harm; elf: refused |
| `cmdline-nul` | red | linux: refused |
| `zigix-size` | red | zigix: a kernel larger than its page directory is refused |
| `zigix-far` | red | error: 'boot_tests.test.zigix: loaded at 2 MiB, mapped at its own and at the direct map's addresses' failed: |
| `sandbox-arch` | red | only the listed calls with the listed arguments pass |
| `sandbox-argument` | red | only the listed calls with the listed arguments pass; the kernel holds the process to it |
| `sandbox-default` | red | only the listed calls with the listed arguments pass; the kernel holds the process to it |
| `elf-machine` | red | arm64: an ELF file enters at a physical address inside itself |
| `arm-ram` | red | arm64: an Image goes to the start of RAM, the tree and the initrd to its end; arm64: damaged kernels do no harm |
| `arm-initrd` | red | arm64: an Image goes to the start of RAM, the tree and the initrd to its end |
| `arm-endian` | red | arm64: an Image goes to the start of RAM, the tree and the initrd to its end |
| `arm-old-image` | red | arm64: an Image goes to the start of RAM, the tree and the initrd to its end |
| `arm-offset` | red | arm64: an Image goes to the start of RAM, the tree and the initrd to its end |
| `arm-offset-far` | red | arm64: an Image goes to the start of RAM, the tree and the initrd to its end |
| `arm-entry` | red | arm64: an ELF file enters at a physical address inside itself; arm64: damaged kernels do no harm |
| `arm-cmdline` | red | arm64: an Image goes to the start of RAM, the tree and the initrd to its end |
| `mmio-width` | red | mmio: random accesses do no harm |
| `mmio-disable` | red | mmio version 2: from reset to an answer (3.1.1, 4.2.3); mmio: random accesses do no harm |
| `mmio-size` | red | mmio version 2: from reset to an answer (3.1.1, 4.2.3) |
| `mmio-ack` | red | mmio version 2: from reset to an answer (3.1.1, 4.2.3) |
| `mmio-page-size` | red | mmio version 1: a queue by page number (4.2.4); mmio: random accesses do no harm |
| `mmio-power` | red | mmio version 1: a queue by page number (4.2.4); mmio: random accesses do no harm |
| `mmio-reset` | red | mmio version 1: a queue by page number (4.2.4) |
| `mmio-old-features` | red | mmio version 1: a queue by page number (4.2.4) |
| `psci-target` | red | error: 'psci.test.psci: a processor's life (DEN0022, section 5)' failed: |
| `psci-address` | red | error: 'psci.test.psci: a processor's life (DEN0022, section 5)' failed: |
| `psci-twice` | red | error: 'psci.test.psci: a processor's life (DEN0022, section 5)' failed: |
| `psci-narrow` | red | error: 'psci.test.psci: a processor's life (DEN0022, section 5)' failed: |
| `abort-valid` | red | a load fills the register as the instruction would |
| `abort-sign` | red | a load fills the register as the instruction would |
| `input-pending` | red | input: escapes, also divided over two reads |
| `fdt-room` | red | fdt: a tree that does not fit is an error at every size |
