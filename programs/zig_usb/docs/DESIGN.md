# How zig_usb is built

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

## Hostile devices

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

## When things go wrong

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
