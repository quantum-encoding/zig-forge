# Mutation tests

Each mutation breaks one rule in a copy of the source and runs the suite that guards it; at
least one test must turn red. Reproduce with

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig      # from programs/zig_usb
```

Recorded 25 Dec 2026 with the forge's patched Zig 0.17.0: 55 mutations, 55 red.

The first runs did better work than the last. Nine mutations survived, and what they showed is
now tested: a descriptor of unknown type running past the end, the extra-transaction bits of
wMaxPacketSize, a device swapped on a SuperSpeed port (enabled again before anyone looks), a
usage page written after its usages, a report cut short while a key is held, a capacity just over
2^64 bytes, and two about a transfer that ends short with another queued behind it. The ninth,
`xhci-slot-memory`, survived because the register model ran commands the moment the doorbell
rang; it now takes them up later, as hardware does. The rows named `xhci-…` and
`host-deadline` were recorded after that change, the others just before it.

| mutation | file | result | tests red |
|---|---|---|---|
| `desc-zero-length`: a descriptor of length 0 or 1 is walked | `src/descriptor.zig` | red | 2: hostile: mutated real configurations never crash the parsers; structure that does not hold together is refused |
| `desc-past-end`: a descriptor may run past its container | `src/descriptor.zig` | red | 1: a descriptor nobody parses may not run past the end either |
| `desc-total`: wTotalLength may be more than arrived | `src/descriptor.zig` | red | 1: structure that does not hold together is refused |
| `desc-interfaces`: bNumInterfaces is not checked | `src/descriptor.zig` | red | 1: structure that does not hold together is refused |
| `desc-endpoint-count`: fewer endpoints than declared are accepted | `src/descriptor.zig` | red | 2: hostile: mutated real configurations never crash the parsers; structure that does not hold together is refused |
| `desc-endpoint-twice`: one address may name two endpoints | `src/descriptor.zig` | red | 1: an endpoint address may not repeat within a setting |
| `desc-endpoint-zero`: endpoint number 0 is accepted | `src/descriptor.zig` | red | 1: structure that does not hold together is refused |
| `desc-max-packet`: wMaxPacketSize keeps its transaction bits | `src/descriptor.zig` | red | 1: wMaxPacketSize: size in bits 10..0, extra transactions in 12..11 (USB 2.0 table 9-13) |
| `desc-mps0`: any bMaxPacketSize0 passes at full speed | `src/descriptor.zig` | red | 1: bMaxPacketSize0 by speed |
| `plan-packet-size`: packet sizes the speed forbids are bound | `src/enumeration.zig` | red | 1: devices that describe themselves impossibly |
| `enum-one-at-a-time`: two devices may be at the default address | `src/host.zig` | red | 1: one dead device does not hold up the others |
| `enum-mps0-update`: endpoint 0 keeps the assumed packet size | `src/enumeration.zig` | red | 1: full speed: endpoint 0 takes the size the device gives |
| `enum-config-length`: a configuration longer than the buffer is asked for | `src/enumeration.zig` | red | 2: devices that describe themselves impossibly; hostile: devices answering at random never crash the host or leak |
| `port-debounce`: no debounce | `src/port.zig` | red | 2: a keyboard: requests in the order USB asks for; one dead device does not hold up the others |
| `port-replaced`: a device swapped between two looks goes unnoticed | `src/port.zig` | red | 1: swapped on a SuperSpeed port, which is enabled again before anyone looks |
| `port-tries`: a failing port is tried for ever | `src/port.zig` | red | 1: a port whose reset fails is tried again, then left alone |
| `hub-depth`: five hubs in a row are not the limit | `src/host.zig` | red | 1: a sixth hub in a row is attached but not driven |
| `hub-children`: what hangs below a pulled hub is forgotten | `src/host.zig` | red | 3: a hub that goes quiet is reset, and its devices come back; hubs five deep, and what hangs below each when one is pulled; unplugged at every moment of enumeration, nothing leaks and the bus is free again |
| `hub-tt`: the wrong translator is named below a second hub | `src/host.zig` | red | 1: a full-speed hub below a high-speed one shares its translator |
| `hub-route`: every hub tier writes the same route digit | `src/host.zig` | red | 2: a full-speed hub below a high-speed one shares its translator; hubs five deep, and what hangs below each when one is pulled |
| `hid-signed`: values are not sign extended | `src/hid_report.zig` | red | 2: boot mouse; every value where hid-tools finds it |
| `hid-max-unsigned`: 25 FF means -1 even when the minimum is 0 | `src/hid_report.zig` | red | 1: boot keyboard: modifiers, rollover, order (HID 1.11 appendix C) |
| `hid-page-late`: all short usages take the page at the main item | `src/hid_report.zig` | red | 1: every value where hid-tools finds it |
| `hid-page-early`: short usages keep the page at the usage | `src/hid_report.zig` | red | 1: a usage page written after its usages covers them, as Linux has it |
| `hid-depth`: collections nest without limit | `src/hid_report.zig` | red | 1: descriptors that would exhaust or confuse the parser |
| `hid-report-bits`: a report may be any size | `src/hid_report.zig` | red | 1: descriptors that would exhaust or confuse the parser |
| `hid-value-bounds`: a field past the end of a short report reads as zero | `src/hid_report.zig` | red | 1: boot keyboard: modifiers, rollover, order (HID 1.11 appendix C) |
| `key-rollover`: ErrorRollOver releases every key | `src/input.zig` | red | 1: boot keyboard: modifiers, rollover, order (HID 1.11 appendix C) |
| `key-array-order`: a key array overrides the modifier bits | `src/input.zig` | red | 1: boot keyboard: modifiers, rollover, order (HID 1.11 appendix C) |
| `key-release-on-unplug`: keys stay down when the keyboard goes | `src/hid.zig` | red | 1: unplug and plug again |
| `pointer-range`: a coordinate outside the logical range is believed | `src/input.zig` | red | 1: boot mouse |
| `csw-tag`: a status for another command is accepted | `src/scsi.zig` | red | 3: a transport beyond repair: the device is reset, and finally given up; a transport that goes wrong is brought back in step, and the data is right; status wrapper: only a meaningful one is believed |
| `csw-residue`: a residue larger than the transfer is accepted | `src/scsi.zig` | red | 3: a transport that goes wrong is brought back in step, and the data is right; hostile: status wrappers, sense, inquiry and capacity bytes; status wrapper: only a meaningful one is believed |
| `bot-short-passed`: a short read that says passed counts as complete | `src/storage.zig` | red | 1: a transport that goes wrong is brought back in step, and the data is right |
| `bot-give-up`: reset recovery is repeated for ever | `src/storage.zig` | red | 1: a transport beyond repair: the device is reset, and finally given up |
| `disk-bounds`: a request may run past the last block | `src/storage.zig` | red | 1: read, write, flush; bounds and splitting |
| `disk-protected`: writes to a protected disk are sent | `src/storage.zig` | red | 1: coming up: slow, stopped, empty, protected, optical, absurd |
| `disk-capacity`: a byte count over 2^64 is accepted | `src/scsi.zig` | red | 1: capacities |
| `disk-medium`: requests survive a change of medium | `src/storage.zig` | red | 1: the medium changes under a queue of requests |
| `xhci-link-toggle`: the cycle bit is not toggled at the end of a ring | `src/xhci.zig` | red | 1: disk data through rings that wrap many times |
| `xhci-boundary`: a TRB may cross a 64 KiB boundary | `src/xhci.zig` | red | 1: transfers are cut at 64 KiB boundaries with the packets left counted |
| `xhci-td-size`: TD Size is always 0 | `src/xhci.zig` | red | 1: transfers are cut at 64 KiB boundaries with the packets left counted |
| `xhci-stale-event`: an event for a finished transfer ends the next one | `src/xhci.zig` | red | 1: the second event of a short transfer does not touch the transfer behind it |
| `xhci-residue`: a short packet counts as a full one | `src/xhci.zig` | red | 1: the second event of a short transfer does not touch the transfer behind it |
| `xhci-reset-endpoint`: a halted endpoint is not reset | `src/xhci.zig` | red | 1: a stalled, broken or babbling input endpoint is recovered and keeps working |
| `xhci-timeout`: transfers never time out | `src/xhci.zig` | red | 2: a device that stops answering times out through Stop Endpoint; polling only when told to is enough, for silent devices too |
| `host-deadline`: poll does not say when a request in flight must be timed out | `src/host.zig` | red | 1: polling only when told to is enough, for silent devices too |
| `xhci-command-timeout`: a hung command is waited for | `src/xhci.zig` | red | 2: a hung command is aborted and the rest go on; an abort that hangs too brings a controller reset |
| `xhci-abort-timeout`: a hung abort is waited for | `src/xhci.zig` | red | 1: an abort that hangs too brings a controller reset |
| `xhci-dead`: internal errors are ignored | `src/xhci.zig` | red | 1: internal errors: everything handed back, controller reset, devices found again |
| `xhci-context-size`: 64-byte contexts are laid out as 32 | `src/xhci.zig` | red | 1: keyboard, mouse, hub and disk at once, in both context sizes |
| `xhci-port-disable`: acknowledging a change writes back the enabled bit | `src/xhci.zig` | red | 11: a device that stops answering times out through Stop Endpoint; a hung command is aborted and the rest go on; a refused command fails its device, not the controller; and 8 more |
| `xhci-scratchpads`: the high bits of the scratchpad count are lost | `src/xhci.zig` | red | 1: keyboard, mouse, hub and disk at once, in both context sizes |
| `xhci-slot-memory`: a slot's memory is freed while the controller has it | `src/xhci.zig` | red | 6: a device that stops answering times out through Stop Endpoint; a refused command fails its device, not the controller; an input endpoint that never recovers resets the device, then gives it up; and 3 more |
| `xhci-interval`: full-speed bInterval is taken as an exponent | `src/xhci.zig` | red | 1: intervals (xHCI table 6-12) |
