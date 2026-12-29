# Mutation tests

Each mutation breaks one rule in a copy of the source and runs the suite that guards it; at
least one test must turn red. Reproduce with

```sh
python3 -I tools/mutate.py -j 4 ~/.local/zig-0.17.0-p2/zig      # from programs/zig_usb
```

Recorded 25 Dec 2026 with the forge's patched Zig 0.17.0: 110 mutations, 110 red. The rows named
`a-…` are the auditor's (`AUDIT.md`), chosen without regard to the others.

The rows named `cache-…`, `residue-…` and `reach-…` were added and run on 28 Dec 2026: 14 mutations, 14 red.

The rows named `net-…`, `ecm-…`, `rndis-…` and `card-…`, `plan-packet-zero` and `plan-packet-out` were added and run
on 29 Dec 2026: 51 mutations, 51 red. `card-data-number` and `card-data-kept` survived at first and led to a test each. Two were
replaced first: they let `8 + offset` wrap in 32 bits, which changes nothing, since what comes out is refused as
too small. The sum of offset and length is what may not wrap.

The rows named `phone-…` were added and run on 29 Dec 2026, and seven rows of the network cards again, since their
text had moved: 30 mutations, 30 red. `phone-union-self`, `phone-any-other`, `phone-stale`, `phone-timed`,
`phone-news-again` and `phone-stop-look` survived at first or did not compile, and led to a stricter test each.

The first runs did better work than the last. Nine mutations survived, and what they showed is
now tested: a descriptor of unknown type running past the end, the extra-transaction bits of
wMaxPacketSize, a device swapped on a SuperSpeed port (enabled again before anyone looks), a
usage page written after its usages, a report cut short while a key is held, a capacity just over
2^64 bytes, and two about a transfer that ends short with another queued behind it. The ninth,
`xhci-slot-memory`, survived because the register model ran commands the moment the doorbell
rang; it now takes them up later, as hardware does.

Of the auditor's first 47, 23 survived. 22 led to a new test. The other let a port event name any
port number, which the host checks again, so it is not in the list.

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
| `plan-packet-size`: packet sizes the speed forbids are bound | `src/enumeration.zig` | red | 2: a disk whose pipe has no packet size, in either direction, is not bound; devices that describe themselves impossibly |
| `plan-packet-zero`: an interrupt pipe without a packet size is bound | `src/enumeration.zig` | red | 1: packet sizes: none is no pipe, and each speed has its own |
| `plan-packet-out`: the packet size of the pipe out is not looked at | `src/enumeration.zig` | red | 1: a disk whose pipe has no packet size, in either direction, is not bound |
| `enum-one-at-a-time`: two devices may be at the default address | `src/host.zig` | red | 5: a hub or keyboard whose reports only fail is reset, not asked for ever; a hub that does not take its turn on the bus loses it; a hub that keeps reporting new devices does not keep another hub's waiting; and 2 more |
| `enum-mps0-update`: endpoint 0 keeps the assumed packet size | `src/enumeration.zig` | red | 1: full speed: endpoint 0 takes the size the device gives |
| `enum-config-length`: a configuration longer than the buffer is asked for | `src/enumeration.zig` | red | 2: devices that describe themselves impossibly; hostile: devices answering at random never crash the host or leak |
| `port-debounce`: no debounce | `src/port.zig` | red | 1: a keyboard: requests in the order USB asks for |
| `port-replaced`: a device swapped between two looks goes unnoticed | `src/port.zig` | red | 1: swapped on a SuperSpeed port, which is enabled again before anyone looks |
| `port-tries`: a failing port is tried for ever | `src/port.zig` | red | 3: a hub or keyboard whose reports only fail is reset, not asked for ever; a port is switched off before the bus is given to the next; a port whose reset fails is tried again, then left alone |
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
| `bot-short-passed`: a short read that says passed counts as complete | `src/storage.zig` | red | 3: a transport that goes wrong is brought back in step, and the data is right; blocks the status takes back were not read; recovered, says the sense data, but the blocks never came: asked for again |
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
| `xhci-reset-endpoint`: a halted endpoint is not reset | `src/xhci.zig` | red | 2: a stalled, broken or babbling input endpoint is recovered and keeps working; an input endpoint that never recovers resets the device, then gives it up |
| `xhci-timeout`: transfers never time out | `src/xhci.zig` | red | 2: a device that stops answering times out through Stop Endpoint; polling only when told to is enough, for silent devices too |
| `host-deadline`: poll does not say when a request in flight must be timed out | `src/host.zig` | red | 1: polling only when told to is enough, for silent devices too |
| `xhci-command-timeout`: a hung command is waited for | `src/xhci.zig` | red | 2: a hung command is aborted and the rest go on; an abort that hangs too brings a controller reset |
| `xhci-abort-timeout`: a hung abort is waited for | `src/xhci.zig` | red | 1: an abort that hangs too brings a controller reset |
| `xhci-dead`: internal errors are ignored | `src/xhci.zig` | red | 1: internal errors: everything handed back, controller reset, devices found again |
| `xhci-context-size`: 64-byte contexts are laid out as 32 | `src/xhci.zig` | red | 1: keyboard, mouse, hub and disk at once, in both context sizes |
| `xhci-port-disable`: acknowledging a change writes back the enabled bit | `src/xhci.zig` | red | 12: a device cannot have more bandwidth set aside than its endpoint can use; a device that stops answering times out through Stop Endpoint; a hung command is aborted and the rest go on; and 9 more |
| `xhci-scratchpads`: the high bits of the scratchpad count are lost | `src/xhci.zig` | red | 1: keyboard, mouse, hub and disk at once, in both context sizes |
| `xhci-slot-memory`: a slot's memory is freed while the controller has it | `src/xhci.zig` | red | 6: a device that stops answering times out through Stop Endpoint; a refused command fails its device, not the controller; an input endpoint that never recovers resets the device, then gives it up; and 3 more |
| `xhci-interval`: full-speed bInterval is taken as an exponent | `src/xhci.zig` | red | 1: intervals (xHCI table 6-12) |
| `a-sense-whole`: recovered means done, data or no data | `src/storage.zig` | red | 1: recovered, says the sense data, but the blocks never came: asked for again |
| `a-sense-never-whole`: recovered never means done | `src/storage.zig` | red | 1: recovered with all its blocks is done, and not asked for twice |
| `a-csw-min`: the residue is not subtracted from what arrived | `src/storage.zig` | red | 2: an INQUIRY that is taken back does not make the disk's other answers better; blocks the status takes back were not read |
| `a-csw-signature`: a status without its signature is accepted | `src/scsi.zig` | red | 2: a transport that goes wrong is brought back in step, and the data is right; status wrapper: only a meaningful one is believed |
| `a-csw-phase`: a phase error is only a failed command | `src/scsi.zig` | red | 3: a transport that goes wrong is brought back in step, and the data is right; status wrapper: only a meaningful one is believed; the pipes are started over after reset recovery, when the controller has time |
| `a-csw-length`: a status of any length is read | `src/scsi.zig` | red | 3: a transport that goes wrong is brought back in step, and the data is right; hostile: status wrappers, sense, inquiry and capacity bytes; status wrapper: only a meaningful one is believed |
| `a-toggles`: the controller keeps its toggles after reset recovery | `src/storage.zig` | red | 1: reset recovery puts both sides' data toggles back in step |
| `a-toggles-busy`: a refused restart of the pipes is not tried again | `src/storage.zig` | red | 1: the pipes are started over after reset recovery, when the controller has time |
| `a-reset-out`: only one halt is cleared in reset recovery | `src/storage.zig` | red | 1: a transport that goes wrong is brought back in step, and the data is right |
| `a-csw-retry`: a stalled status is asked for again without end | `src/storage.zig` | red | 1: a transport that goes wrong is brought back in step, and the data is right |
| `a-luns`: the unit count is not capped | `src/storage.zig` | red | 1: an absurd number of units is taken for one |
| `a-zero-blocks`: a request for no blocks is taken | `src/storage.zig` | red | 1: read, write, flush; bounds and splitting |
| `a-spin-deadline`: a unit that is never ready is asked for ever | `src/storage.zig` | red | 1: a disk that is never ready is left alone after a while |
| `a-retries`: a failing request is retried for ever | `src/storage.zig` | red | 1: conditions a disk reports |
| `a-bus-leak`: a device too many keeps the bus | `src/host.zig` | red | 1: a device too many does not keep the bus |
| `a-disable`: a failed device stays on at the default address | `src/port.zig` | red | 1: a port is switched off before the bus is given to the next |
| `a-enum-deadline`: one enumeration may take as long as its retries last | `src/enumeration.zig` | red | 1: a device that answers only just in time does not hold the bus for long |
| `a-disable-deadline`: a port that cannot be switched off keeps the bus | `src/port.zig` | red | 1: a port is switched off before the bus is given to the next |
| `a-disable-held`: the bus is given back before the port is off | `src/host.zig` | red | 1: a port is switched off before the bus is given to the next |
| `a-turns`: the bus goes to whichever port answers first | `src/host.zig` | red | 1: a hub that keeps reporting new devices does not keep another hub's waiting |
| `a-turn-lapses`: a port that does not take its turn keeps it | `src/host.zig` | red | 1: a hub that does not take its turn on the bus loses it |
| `a-turn-one`: after one turn is missed it is every port for itself | `src/host.zig` | red | 1: a hub that does not take its turn on the bus loses it |
| `a-late-news`: a leaving device is still enumerated | `src/enumeration.zig` | red | 1: a request that fails as its device goes is not a refusal |
| `a-full-speed-hub`: a full-speed hub may have high-speed children | `src/host.zig` | red | 1: below a full-speed hub nothing is faster than full speed |
| `a-hub-power`: a hub port stays off after an over-current | `src/hub.zig` | red | 1: a hub port switched off by an over-current is powered again once that is over |
| `a-hub-power-early`: a hub port is powered while the over-current lasts | `src/hub.zig` | red | 1: a hub port switched off by an over-current is powered again once that is over |
| `a-hub-mask`: a hub may report ports it does not have | `src/hub.zig` | red | 1: a hub that reports ports it does not have, or half a status |
| `a-hub-errors`: a hub that fails is asked for ever | `src/hub.zig` | red | 1: a hub that goes quiet is reset, and its devices come back |
| `a-hub-status-errors`: a status pipe that fails is asked for ever | `src/hub.zig` | red | 1: a hub or keyboard whose reports only fail is reset, not asked for ever |
| `a-hub-short-status`: a short port status is read | `src/hub.zig` | red | 1: a hub that reports ports it does not have, or half a status |
| `a-port-recovery`: no recovery time after a reset | `src/port.zig` | red | 1: ten milliseconds between a reset and the first request (USB 2.0 7.1.7.5) |
| `a-port-reset-timeout`: a reset that never ends is waited for | `src/port.zig` | red | 1: a reset that never ends does not keep the bus, and a port switched off is noticed |
| `a-port-disabled`: a port switched off under a device goes unnoticed | `src/port.zig` | red | 1: a reset that never ends does not keep the bus, and a port switched off is noticed |
| `a-hid-errors`: a failing input pipe is asked for ever | `src/hid.zig` | red | 1: a hub or keyboard whose reports only fail is reset, not asked for ever |
| `a-hid-longest`: a report longer than the buffer is asked for | `src/hid.zig` | red | 1: a device whose reports are longer than there is room for is not listened to |
| `a-key-array-size`: an array of any size is walked | `src/input.zig` | red | 1: key arrays: too long ones are left out, and ranges may cross into the next page |
| `a-key-array-short`: an array cut short is believed | `src/input.zig` | red | 2: boot keyboard: modifiers, rollover, order (HID 1.11 appendix C); hostile: mutated real descriptors, random reports |
| `a-usage-before`: a range starts one element late | `src/hid_report.zig` | red | 2: every value where hid-tools finds it; the usage of any element, looked up and walked to |
| `a-usage-end`: an element past the last usage gets one | `src/hid_report.zig` | red | 2: every value where hid-tools finds it; the usage of any element, looked up and walked to |
| `a-name`: invisible and turning characters stay in names | `src/descriptor.zig` | red | 1: a name cannot steer the terminal or the reader |
| `a-abort-pointer`: an abort clears the high half of the ring's address | `src/xhci.zig` | red | 2: a command behind a hung one is not given up with it; after a command is aborted the next one is fetched from the ring, above 4 GiB too |
| `a-abort-renew`: commands behind an aborted one are blamed for it | `src/xhci.zig` | red | 1: a command behind a hung one is not given up with it |
| `a-stop-aborted`: a buffer comes back although Stop Endpoint was aborted | `src/xhci.zig` | red | 1: a buffer comes back only when the controller is done with it |
| `a-disable-aborted`: memory is freed although Disable Slot was aborted | `src/xhci.zig` | red | 1: a slot that would not be given up: the controller is reset before its memory is reused |
| `a-open-ring`: endpoint 0 is marked before it has a ring | `src/xhci.zig` | red | 1: DMA memory runs out at every allocation in turn: nothing is freed that was not given |
| `a-configure-ring`: an endpoint is marked before it has a ring | `src/xhci.zig` | red | 1: DMA memory runs out at every allocation in turn: nothing is freed that was not given |
| `a-stopped-halted`: an endpoint that halted while being stopped is not reset | `src/xhci.zig` | red | 1: an endpoint found halted when it is to be stopped is reset |
| `a-stopped-rewind`: a transfer caught half done starts over | `src/xhci.zig` | red | 1: a transfer caught half done by its neighbour's timeout goes on where it was |
| `a-restart-busy`: toggles are restarted under a running transfer | `src/xhci.zig` | red | 1: toggles are not started over under a transfer |
| `a-restart-dequeue`: a restarted endpoint begins at the wrong place | `src/xhci.zig` | red | 2: an endpoint found halted when it is to be stopped is reset; reset recovery puts both sides' data toggles back in step |
| `a-super-esit`: a device's bytes per interval are believed | `src/xhci.zig` | red | 1: a device cannot have more bandwidth set aside than its endpoint can use |
| `a-interrupt-burst`: an interrupt endpoint may burst sixteen packets | `src/enumeration.zig` | red | 1: a device cannot have more bandwidth set aside than its endpoint can use |
| `a-root-power`: a root port stays off after an over-current | `src/xhci.zig` | red | 1: a root port switched off by an over-current is powered again once that is over |
| `a-slot-taken`: a slot number already in use is accepted | `src/xhci.zig` | red | 1: a controller that hands out a slot twice, or loses events |
| `a-event-lost`: lost events are ignored | `src/xhci.zig` | red | 1: a controller that hands out a slot twice, or loses events |
| `cache-reset`: a reset of the disk loses nothing | `src/scsi.zig` | red | 3: a disk that was reset with writes in its cache: the flush after them does not pass; a write of several commands is not whole when the disk was reset between them; every flush that was waiting when the cache was lost is told |
| `cache-deferred`: an error of an earlier write is taken for this command's | `src/scsi.zig` | red | 1: an error that belongs to a write long confirmed: the flush does not pass |
| `cache-deferred-lost`: an error of an earlier write is nobody's | `src/scsi.zig` | red | 1: an error that belongs to a write long confirmed: the flush does not pass |
| `cache-sense-lost`: sense data that went astray said nothing of the cache | `src/storage.zig` | red | 1: why a command failed is not to be had: the worst is assumed of the cache |
| `cache-writes`: writes go on over what was lost | `src/storage.zig` | red | 3: a disk that was reset with writes in its cache: the flush after them does not pass; a write of several commands is not whole when the disk was reset between them; every flush that was waiting when the cache was lost is told |
| `cache-one-flush`: only the first of the flushes that wait is told | `src/storage.zig` | red | 1: every flush that was waiting when the cache was lost is told |
| `cache-for-ever`: a flush that has told of the loss does not end it | `src/storage.zig` | red | 1: a disk that was reset with writes in its cache: the flush after them does not pass |
| `cache-flushed`: a flush that is done does not count | `src/storage.zig` | red | 1: a disk that was reset with nothing in its cache: nobody is troubled |
| `residue-size`: a disk that takes back its own size is believed | `src/storage.zig` | red | 1: a disk that takes back everything it sends, its own size too, is not believed |
| `residue-name`: a disk that takes back its name is dropped | `src/storage.zig` | red | 2: a disk that takes back everything it sends, its own size too, is not believed; an INQUIRY that is taken back does not make the disk's other answers better |
| `residue-any`: a name that is taken back makes all it says unbelievable | `src/storage.zig` | red | 1: an INQUIRY that is taken back does not make the disk's other answers better |
| `reach-transfer`: a transfer may go where the controller cannot | `src/xhci.zig` | red | 1: a controller is not given memory that it cannot reach |
| `reach-own`: memory of the controller's own may lie where it cannot | `src/xhci.zig` | red | 1: a controller that says it reaches everything, and is known not to |
| `reach-32`: a controller with 32 address bits gets more | `src/xhci.zig` | red | 1: a controller is not given memory that it cannot reach |
| `net-group`: a group's address is a card's | `src/net_frames.zig` | red | 1: address: of one card, from text and from bytes |
| `net-nothing`: an address of zeros is a card's | `src/net_frames.zig` | red | 1: address: of one card, from text and from bytes |
| `net-text`: text of any length is an address | `src/net_frames.zig` | red | 1: address: of one card, from text and from bytes |
| `net-empty`: no empty packet after a full one | `src/net_frames.zig` | red | 1: a transfer that fills its last packet needs an empty one |
| `net-packet-zero`: a packet size of 0 is divided by | `src/net_frames.zig` | red | 1: a transfer that fills its last packet needs an empty one |
| `ecm-long`: a frame may be any size | `src/net_frames.zig` | red | 2: ecm: a transfer is a frame; what is no frame is left out whole, and the next one is right |
| `ecm-short`: a frame may be shorter than its header | `src/net_frames.zig` | red | 2: ecm: a transfer is a frame; what is no frame is left out whole, and the next one is right |
| `ecm-other-union`: another interface's union is taken | `src/net_frames.zig` | red | 1: ecm: the class descriptors |
| `ecm-same`: one interface may be control and data | `src/net_frames.zig` | red | 1: ecm: the class descriptors |
| `ecm-union-twice`: of two unions the last counts | `src/net_frames.zig` | red | 1: ecm: the class descriptors |
| `ecm-ether-twice`: of two Ethernet descriptors the last counts | `src/net_frames.zig` | red | 1: ecm: the class descriptors |
| `ecm-union-short`: a union without a data interface is read | `src/net_frames.zig` | red | 1: ecm: the class descriptors |
| `ecm-ether-short`: a short Ethernet descriptor is read | `src/net_frames.zig` | red | 1: ecm: the class descriptors |
| `ecm-segment`: a card for smaller frames is taken | `src/net_frames.zig` | red | 1: ecm: the class descriptors |
| `ecm-no-address`: a card without an address is taken | `src/net_frames.zig` | red | 1: ecm: the class descriptors |
| `ecm-news-interface`: another interface's news are taken | `src/net_frames.zig` | red | 1: ecm: link and speed |
| `ecm-news-type`: anything that comes is news | `src/net_frames.zig` | red | 1: ecm: link and speed |
| `ecm-speed-length`: a speed with another length is read | `src/net_frames.zig` | red | 1: ecm: link and speed |
| `rndis-answer-length`: an answer may be longer than what came | `src/net_frames.zig` | red | 2: hostile: whatever comes, a frame and a value lie in what came, and it ends; rndis: answers that do not hold together |
| `rndis-answer-short`: an answer without a status is read | `src/net_frames.zig` | red | 2: hostile: whatever comes, a frame and a value lie in what came, and it ends; rndis: answers that do not hold together |
| `rndis-status`: a refusal counts as an answer | `src/net_frames.zig` | red | 1: rndis: the answers |
| `rndis-init-short`: a short answer to initialize is read | `src/net_frames.zig` | red | 2: hostile: whatever comes, a frame and a value lie in what came, and it ends; rndis: answers that do not hold together |
| `rndis-version`: any version is spoken | `src/net_frames.zig` | red | 1: rndis: answers that do not hold together |
| `rndis-medium`: any medium is Ethernet | `src/net_frames.zig` | red | 1: rndis: answers that do not hold together |
| `rndis-max`: a device that takes no full frame is used | `src/net_frames.zig` | red | 1: rndis: answers that do not hold together |
| `rndis-value-before`: a value may lie in the answer's fixed part | `src/net_frames.zig` | red | 2: hostile: whatever comes, a frame and a value lie in what came, and it ends; rndis: answers that do not hold together |
| `rndis-value-past`: a value may run past its message | `src/net_frames.zig` | red | 2: hostile: whatever comes, a frame and a value lie in what came, and it ends; rndis: answers that do not hold together |
| `rndis-value-wraps`: where a value ends is reckoned in 32 bits | `src/net_frames.zig` | red | 2: hostile: whatever comes, a frame and a value lie in what came, and it ends; rndis: answers that do not hold together |
| `rndis-frame-before`: a frame may lie in the header | `src/net_frames.zig` | red | 2: hostile: whatever comes, a frame and a value lie in what came, and it ends; rndis: a bad frame is left out, a bad message ends the transfer |
| `rndis-frame-past`: a frame may run into the next message | `src/net_frames.zig` | red | 2: hostile: whatever comes, a frame and a value lie in what came, and it ends; rndis: a bad frame is left out, a bad message ends the transfer |
| `rndis-frame-wraps`: where a frame ends is reckoned in 32 bits | `src/net_frames.zig` | red | 2: hostile: whatever comes, a frame and a value lie in what came, and it ends; rndis: a bad frame is left out, a bad message ends the transfer |
| `rndis-frame-long`: a frame in a message may be any size | `src/net_frames.zig` | red | 1: rndis: a bad frame is left out, a bad message ends the transfer |
| `rndis-frame-short`: a frame in a message may be shorter than its header | `src/net_frames.zig` | red | 2: hostile: whatever comes, a frame and a value lie in what came, and it ends; rndis: a bad frame is left out, a bad message ends the transfer |
| `rndis-message-short`: a message may be shorter than its header | `src/net_frames.zig` | red | 2: hostile: whatever comes, a frame and a value lie in what came, and it ends; rndis: a bad frame is left out, a bad message ends the transfer |
| `rndis-message-past`: a message may run past the transfer | `src/net_frames.zig` | red | 2: hostile: whatever comes, a frame and a value lie in what came, and it ends; rndis: a bad frame is left out, a bad message ends the transfer |
| `rndis-message-type`: any message holds a frame | `src/net_frames.zig` | red | 1: rndis: a bad frame is left out, a bad message ends the transfer |
| `rndis-refused`: one bad frame ends the transfer | `src/net_frames.zig` | red | 1: rndis: a bad frame is left out, a bad message ends the transfer |
| `rndis-set-offset`: the value of a set is said to lie elsewhere | `src/net_frames.zig` | red | 1: rndis: the questions, word for word |
| `card-unasked`: network cards are bound though nobody asked | `src/enumeration.zig` | red | 2: a card nobody wants is left unconfigured; plan: a network card, its two interfaces and the setting that has the endpoints |
| `card-modem`: any communications device is a network card | `src/enumeration.zig` | red | 1: plan: a card without a way to tell of its link is one, a card without endpoints is none |
| `card-data-class`: an interface of another class is a card's data | `src/enumeration.zig` | red | 1: plan: a card without a way to tell of its link is one, a card without endpoints is none |
| `card-data-number`: any data interface is this card's | `src/enumeration.zig` | red | 2: plan: of two data interfaces a card has the one that it names; rndis plan: its three numbers, and the interface with the frames |
| `card-notify-size`: an endpoint for the link is taken with any packet size | `src/enumeration.zig` | red | 1: plan: a card without a way to tell of its link is one, a card without endpoints is none |
| `card-notify-shared`: the endpoint for the link may be the one for frames | `src/enumeration.zig` | red | 1: plan: a card without a way to tell of its link is one, a card without endpoints is none |
| `card-data-taken`: a card may take another driver's interface | `src/enumeration.zig` | red | 1: plan: one data interface has one card, and one card no interface of another driver |
| `card-data-kept`: a card's data interface stays free for another | `src/enumeration.zig` | red | 1: plan: one data interface has one card, and one card no interface of another driver |
| `card-setting`: the setting is not chosen | `src/enumeration.zig` | red | 2: a card in its second configuration is configured, and then its setting chosen; a setting that is refused is asked for again, and a device that never takes it is given up |
| `card-setting-value`: the card is asked for setting 0 | `src/enumeration.zig` | red | 2: a card in its second configuration is configured, and then its setting chosen; a setting that is refused is asked for again, and a device that never takes it is given up |
| `card-notify-endpoint`: the controller is not told of the endpoint for the link | `src/enumeration.zig` | red | 1: a card in its second configuration is configured, and then its setting chosen |
| `cache-flush-again`: a flush that the disk gave up is tried again | `src/scsi.zig` | red | 1: a flush that the disk gives up is not tried again: the next would pass over what is gone |
| `cache-flush-late`: a flush that had not begun fails | `src/scsi.zig` | red | 1: a flush that had not begun is tried again |
| `cache-flush-any`: what a write is told of ends the flush | `src/storage.zig` | red | 1: a flush that the disk gives up is not tried again: the next would pass over what is gone |
| `cache-bus`: a command lost on the bus takes the disk's word with it | `src/storage.zig` | red | 2: a command lost on the bus: nothing is taken for lost but what the disk says; why a command failed is not to be had: the worst is assumed of the cache |
| `cache-bus-refused`: a flush lost on the bus is taken for one that the disk gave up | `src/storage.zig` | red | 1: a command lost on the bus: nothing is taken for lost but what the disk says |
| `ecm-filter-lost`: a card that refuses the filter gets no driver | `src/net.zig` | red | 1: frames come in whole, in order, of every length |
| `ecm-filter-bits`: broadcasts are not asked for | `src/net.zig` | red | 1: a card in its second configuration is configured, and then its setting chosen |
| `ecm-address-retry`: the address is asked for once | `src/net.zig` | red | 1: a card without an address of its own is not used |
| `ecm-skip-full`: the end of too long a frame is a frame | `src/net.zig` | red | 1: what is no frame is left out whole, and the next one is right |
| `ecm-skip-ever`: after too long a frame nothing is one | `src/net.zig` | red | 1: what is no frame is left out whole, and the next one is right |
| `ecm-refused-empty`: an empty packet counts as a bad frame | `src/net.zig` | red | 1: what is no frame is left out whole, and the next one is right |
| `ecm-rx-again`: a receive buffer is used once | `src/net.zig` | red | 2: frames come in whole, in order, of every length; what is no frame is left out whole, and the next one is right |
| `ecm-in-errors`: errors of the receiving pipe are never forgotten | `src/net.zig` | red | 2: a stalled pipe is cleared, and the frames go on; an error on the wire costs a frame, and only a sending pipe is cleared |
| `ecm-out-errors`: errors of the sending pipe are never forgotten | `src/net.zig` | red | 2: a stalled pipe is cleared, and the frames go on; an error on the wire costs a frame, and only a sending pipe is cleared |
| `ecm-errors-once`: each transfer of a broken pipe counts as an error | `src/net.zig` | red | 4: a card that takes nothing for long: the frames are given up, and it goes on; a pipe that never works again takes the card down, and its port starts over; an error on the wire costs a frame, and only a sending pipe is cleared; and 1 more |
| `ecm-empty-packet`: no empty packet ends a full frame | `src/net.zig` | red | 3: a buffer is taken again only when its empty packet is through as well; a card that takes nothing: sending never waits, and room is told of once; frames go out whole, in order, and an empty packet ends the full ones |
| `ecm-end-busy`: a buffer is free while its empty packet is on its way | `src/net.zig` | red | 1: a buffer is taken again only when its empty packet is through as well |
| `ecm-send-short`: a frame shorter than its header is sent | `src/net.zig` | red | 1: frames go out whole, in order, and an empty packet ends the full ones |
| `ecm-send-long`: a frame of any length is sent | `src/net.zig` | red | 1: frames go out whole, in order, and an empty packet ends the full ones |
| `ecm-send-timeout`: a frame that is not taken waits for ever | `src/net.zig` | red | 1: a card that takes nothing for long: the frames are given up, and it goes on |
| `ecm-room-each`: room is told of again and again | `src/net.zig` | red | 1: a card that takes nothing: sending never waits, and room is told of once |
| `ecm-room-cleared`: nobody hears of room after a pipe was mended | `src/net.zig` | red | 2: a card that takes nothing for long: the frames are given up, and it goes on; a pipe that never works again takes the card down, and its port starts over |
| `ecm-refill`: nothing is received after a pipe was mended | `src/net.zig` | red | 5: a pipe is started over although the controller has no time at first; a pipe that never works again takes the card down, and its port starts over; a stalled pipe is cleared, and the frames go on; and 2 more |
| `ecm-clear-endpoint`: the wrong pipe is cleared | `src/net.zig` | red | 3: a pipe is started over although the controller has no time at first; a pipe that never works again takes the card down, and its port starts over; a stalled pipe is cleared, and the frames go on |
| `ecm-clear-soon`: a pipe is mended without a pause | `src/net.zig` | red | 1: the pause before a pipe is cleared grows each time |
| `ecm-clear-early`: a pipe is cleared with transfers on their way | `src/net.zig` | red | 1: a sending pipe is cleared only when the frames behind the lost one are through |
| `ecm-clear-always`: a receiving pipe is cleared after any error | `src/net.zig` | red | 1: an error on the wire costs a frame, and only a sending pipe is cleared |
| `ecm-clear-never`: a stalled receiving pipe is not cleared | `src/net.zig` | red | 4: a pipe is started over although the controller has no time at first; a pipe that never works again takes the card down, and its port starts over; a stalled pipe is cleared, and the frames go on; and 1 more |
| `ecm-clear-out`: a sending pipe is not cleared after an error | `src/net.zig` | red | 3: a card that takes nothing for long: the frames are given up, and it goes on; a sending pipe is cleared only when the frames behind the lost one are through; an error on the wire costs a frame, and only a sending pipe is cleared |
| `ecm-restart`: only the device counts its packets from the start | `src/net.zig` | red | 1: a network card goes on after a fault, with both sides' data toggles in step |
| `ecm-restart-busy`: a controller without time is asked once | `src/net.zig` | red | 1: a pipe is started over although the controller has no time at first |
| `ecm-link-same`: a link that stays as it is is told of | `src/net.zig` | red | 1: the link: up until the card says otherwise, and told only when it changes |
| `ecm-link-first`: only the first of two in one transfer is heard | `src/net.zig` | red | 1: the link: up until the card says otherwise, and told only when it changes |
| `ecm-link-errors`: an endpoint for the link that never works is asked for ever | `src/net.zig` | red | 1: a card that cannot tell of its link still carries frames |
| `ecm-removed`: nobody hears that a card is gone | `src/net.zig` | red | 4: a card that is going takes no frames, though its memory is still there; a pipe that never works again takes the card down, and its port starts over; pulled out at every moment, with frames on their way: all memory comes back, and it works again; and 1 more |
| `ecm-removed-unknown`: a card that was never there goes | `src/net.zig` | red | 2: a card that is going takes no frames, though its memory is still there; pulled out at every moment, with frames on their way: all memory comes back, and it works again |
| `ecm-stopped-send`: frames are taken for a card that is gone | `src/net.zig` | red | 1: a card that is going takes no frames, though its memory is still there |
| `ecm-release`: a card's memory is not given back | `src/net.zig` | red | 20: a buffer is taken again only when its empty packet is through as well; a card in its second configuration is configured, and then its setting chosen; a card that cannot tell of its link still carries frames; and 17 more |
| `ecm-card-range`: any number is a card | `src/host.zig` | red | 1: frames go out whole, in order, and an empty packet ends the full ones |
| `ecm-place`: a card with a place taken takes it again | `src/host.zig` | red | 1: no memory for a card, or no place: it is there without a driver |
| `ecm-release-host`: a card is not released when its device closes | `src/host.zig` | red | 2: a pipe that never works again takes the card down, and its port starts over; pulled out at every moment, with frames on their way: all memory comes back, and it works again |
| `phone-pad`: a message may fill its last packet | `src/net_frames.zig` | red | 1: rndis: frames go out with a header, and none fills its last packet |
| `phone-pad-length`: the byte more is not part of the message | `src/net_frames.zig` | red | 1: rndis: frames go out with a header, and none fills its last packet |
| `phone-numbers`: any wireless controller is a phone | `src/net_frames.zig` | red | 1: rndis plan: its three numbers, and the interface with the frames |
| `phone-modem`: any modem is a phone | `src/net_frames.zig` | red | 2: plan: a card without a way to tell of its link is one, a card without endpoints is none; rndis plan: its three numbers, and the interface with the frames |
| `phone-union`: the interface with the frames is always the next | `src/net_frames.zig` | red | 1: rndis plan: its three numbers, and the interface with the frames |
| `phone-first`: a configuration with RNDIS is taken before one with ECM | `src/enumeration.zig` | red | 1: rndis: of two configurations the one with ECM, else back to the first |
| `phone-back`: without ECM a phone gets no driver | `src/enumeration.zig` | red | 6: rndis: a phone is asked three things and is a card, however late its answers are; rndis: a phone that refuses, says nothing, or has no address is not used, and costs no more questions; rndis: frames go out with a header, and none fills its last packet; and 3 more |
| `phone-takes`: a phone gets more than it takes | `src/net.zig` | red | 1: rndis: frames go out with a header, and none fills its last packet |
| `phone-refused`: who refuses is asked again | `src/net.zig` | red | 1: rndis: a phone that refuses, says nothing, or has no address is not used, and costs no more questions |
| `phone-tries`: a phone that says nothing is asked for ever | `src/net.zig` | red | 1: rndis: a phone that refuses, says nothing, or has no address is not used, and costs no more questions |
| `phone-wait`: an answer that is late is not waited for | `src/net.zig` | red | 1: rndis: a phone is asked three things and is a card, however late its answers are |
| `phone-address`: any address is a phone's | `src/net.zig` | red | 1: rndis: a phone that refuses, says nothing, or has no address is not used, and costs no more questions |
| `phone-alive`: a phone that asks whether anybody is there hears nothing | `src/net.zig` | red | 2: rndis: a phone is asked three things and is a card, however late its answers are; rndis: the phone tells of its link when it is asked what is new, and is told that somebody is there |
| `phone-news`: what a phone has to tell is not fetched | `src/net.zig` | red | 1: rndis: the phone tells of its link when it is asked what is new, and is told that somebody is there |
| `phone-link`: a phone's link is always up | `src/net.zig` | red | 1: rndis: the phone tells of its link when it is asked what is new, and is told that somebody is there |
| `phone-frames`: only the first frame of a transfer is taken | `src/net.zig` | red | 1: rndis: several frames in one transfer, and what is none between them |
| `phone-frames-refused`: bad frames in a transfer are not counted | `src/net.zig` | red | 1: rndis: several frames in one transfer, and what is none between them |
| `phone-union-self`: an interface may name itself for the frames | `src/net_frames.zig` | red | 1: rndis plan: its three numbers, and the interface with the frames |
| `phone-any-other`: on the way to ECM any configuration is taken | `src/enumeration.zig` | red | 1: rndis: of two configurations the one with ECM, else back to the first |
| `phone-timed`: nobody wakes the driver to look again | `src/net.zig` | red | 1: rndis: while an answer is late, the driver asks to be called again |
| `phone-news-again`: news are fetched again and again | `src/net.zig` | red | 1: rndis: the phone tells of its link when it is asked what is new, and is told that somebody is there |
| `phone-stale`: an answer to another question counts | `src/net.zig` | red | 1: rndis: a phone is asked three things and is a card, however late its answers are |
| `phone-stop-look`: a phone that is gone is still looked at | `src/net.zig` | red | 1: rndis: while an answer is late, the driver asks to be called again |
