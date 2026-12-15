# AF_XDP driver on Google Cloud (gVNIC)

How to run zig_dpdk's AF_XDP driver against a real NIC on Compute Engine, what
the gVNIC driver needs before it accepts it, and what was measured on
2026-12-15.

## Machines

Two `c4d-standard-4` VMs (AMD Turin, 4 vCPU), Ubuntu 26.04 LTS, kernel
`7.0.0-1021-gcp`, each with two gVNIC interfaces:

| | nic0 (`ens3`) | nic1 (`ens4`) |
|---|---|---|
| network | the project's default network: ssh, package installs | a network of its own, used by nothing else: the data plane |
| under test | left to the kernel | handed to zig_dpdk |

A VM's interfaces are fixed when it is created, each needs its own subnet, and
a 4-vCPU machine may have up to four. The data network needs one firewall rule
allowing its own range (UDP, ICMP). C4, C4A and C4D offer gVNIC only.

```bash
gcloud compute instances create dut gen --machine-type=c4d-standard-4 \
  --image-family=ubuntu-2604-lts-amd64 --image-project=ubuntu-os-cloud \
  --boot-disk-type=hyperdisk-balanced \
  --network-interface=nic-type=GVNIC,subnet=default \
  --network-interface=nic-type=GVNIC,subnet=<data-subnet>,no-address
```

The subnet gateway sends ARP requests for the VM's address every few seconds.
The kernel no longer sees them once the queue belongs to zig_dpdk, so the echo
answers them itself. Whether delivery depends on those answers was not tested:
a 60 s run that left them unanswered lost nothing.

## What gVNIC needs for native XDP

The `gve` driver (queue format 3, DQO RDA) refuses the XDP program with its
default settings. `BPF_LINK_CREATE` returns only an errno; these are the three
conditions found, each by changing one setting:

| Setting | Default on these VMs | Needed | Refusal otherwise |
|---|---|---|---|
| RX buffer length | 4096 | `ethtool -G ens4 rx-buf-len 2048` | EOPNOTSUPP |
| Hardware GRO | on | `ethtool -K ens4 rx-gro-hw off` | EOPNOTSUPP |
| Queue counts | 2 RX, 2 TX (the maximum) | RX = TX, at most half the maximum: `ethtool -L ens4 rx 1 tx 1` | EINVAL |

With all three the program attaches to the driver's own hook and the socket
binds zero-copy. If the driver refuses, `af_xdp.zig` says so, prints the errno
and attaches to the kernel's generic hook with a copy-mode socket, which works
with any driver. An attach to the generic hook leaves hardware GRO switched
off afterwards.

The settings do not survive a reboot.

## Build and run

```bash
# on the build machine
zig build xdp-echo xdp-blast udp-probe -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe
# copy the three zig-out/bin/zig-dpdk-* binaries to both VMs

# both machines, on the data interface
sudo ethtool -L ens4 rx 1 tx 1
sudo ethtool -G ens4 rx-buf-len 2048
sudo ethtool -K ens4 rx-gro-hw off

# machine under test: echo UDP on ens4 queue 0 for 60 s
sudo ./zig-dpdk-xdp-echo ens4 60

# generator, through the driver: 10 s, unpaced (or append a rate in packets/s)
ip neigh show dev ens4                     # the gateway's MAC, before starting
sudo ./zig-dpdk-xdp-blast ens4 <gateway-mac> <address of the other VM's ens4> 9000 10

# generator, through an ordinary kernel socket: 5 s at 100,000/s
./zig-dpdk-udp-probe <address of the other VM's ens4> 9000 500000 100000 64
```

`zig-dpdk-xdp-echo` prints which hook the program is on and whether the socket
is zero-copy, then swaps the endpoints of every IPv4/UDP frame and sends the
same buffer back. `zig-dpdk-xdp-blast` transmits through the driver and
measures what returns, from handing a frame to the driver to taking its echo
from the driver. `zig-dpdk-udp-probe` does the same through a kernel socket
and also checks each datagram's content.

## Results, 2026-12-15

One queue on each machine, 64-byte UDP payload (106-byte frames), 10 s per
run. Both ends on the driver's hook with zero-copy sockets unless stated.

### At a set rate

| Offered (packets/s) | Returned | Round trip p50 | p99 | p99.9 |
|---|---|---|---|---|
| 10,000 | 99,999 of 99,999 | < 32 µs | < 38 µs | < 50 µs |
| 100,000 | 999,999 of 999,999 | < 43 µs | < 57 µs | < 59 µs |
| 1,000,000 | 9,999,999 of 9,999,999 | < 31 µs | < 38 µs | < 49 µs |
| 4,000,000 | 39,999,146 of 39,999,997 (99.998%) | < 30 µs | < 41 µs | < 60 µs |
| 8,000,000 | 79,997,035 of 79,999,923 (99.996%) | < 56 µs | < 99 µs | < 311 µs |

The fastest round trip in every run was 27 to 29 µs.

### Unpaced

The generator sends as fast as its TX ring empties.

| Run | Echo's mode | Sent/s | Echo received/s | Returned | Round trip p50 |
|---|---|---|---|---|---|
| 1 | zero-copy | 8.78 M | 8.77 M | 99.853% | < 319 µs |
| 2 | zero-copy | 9.92 M | 9.82 M | 98.966% | < 627 µs |
| 5 | zero-copy | 9.85 M | 9.73 M | 98.704% | < 593 µs |
| 6 | zero-copy | 9.90 M | 9.64 M | 97.362% | < 626 µs |
| 4 | copy mode, generic hook | 9.92 M | 1.81 M | 18.287% | < 2,105 µs |

At these rates the round trip is time spent queued in full rings. The echo in
zero-copy mode takes in 9.6 to 9.8 million packets a second on one core and
sends them back: in runs 5 and 6 every packet it received, so what did not
return never reached it. Runs 1 and 2, made before the TX wake-up fix below,
dropped 28,888 and 1,374 on a full TX ring. Under the generic hook, in copy
mode, the same echo manages 1.8 million.
Runs 1 and 2 are the same configuration: that is the spread between runs on
these VMs.

### Checked against Google's counters

The tools count their own packets, so the six unpaced runs (1 to 6, including
one that stalled, below) were compared with the hypervisor's per-VM packet
counts from Cloud Monitoring (`instance/network/sent_packets_count`,
`received_packets_count`), summed over the same eleven minutes:

| | Hypervisor | Tools | Difference |
|---|---|---|---|
| Generator VM sent | 494,739,686 | 494,736,025 | +0.001% |
| Echo VM sent | 400,435,498 | 400,430,891 | +0.001% |
| Generator VM received | 400,501,648 | 400,397,464 | +0.026% |
| Echo VM received | 494,803,017 | 400,558,517 | +23.5% |

The last row is the echo's receive loss: the network delivered to the echo's
VM everything the generator sent, and 94 million of those packets were
dropped there, 89 million of them in the two copy-mode runs.

The kernel's own interface counters (`/sys/class/net/ens4/statistics`) do not
count zero-copy AF_XDP traffic: they read single digits after 98 million
packets. In copy mode they do count, and agree with the tools to within 9
packets in 18 million.

### Through a kernel socket

Before the generator existed, `zig-dpdk-udp-probe` (one thread, `sendto`) was
the traffic source. Every datagram returned, intact, at each rate, 5 s each:

| Rate (datagrams/s) | Returned | Round trip p50 | p99 |
|---|---|---|---|
| 1,000 | 5,000 of 5,000 | 31.5 µs | 38.6 µs |
| 10,000 | 50,000 of 50,000 | 28.0 µs | 32.5 µs |
| 100,000 | 500,000 of 500,000 | 46.7 µs | 64.1 µs |
| 400,000 | 2,000,000 of 2,000,000 | 49.7 µs | 64.0 µs |

## Two driver bugs the load found

- **A full TX ring was never drained.** `txBurst` woke the kernel only after
  queueing a frame. Run 3 (unpaced, echo in copy mode): the generator's ring
  filled while the kernel was idle, nothing could be queued, so nothing woke
  it, and the generator sent 144,297 packets in the remaining eight seconds
  where it had sent 9.9 million in the first. It now wakes the kernel
  whenever frames are waiting; run 4 is the same test after the fix.
- **Zero-copy under the generic hook.** When gve refuses its own hook and the
  program goes on the generic one, gve still accepts a zero-copy bind, and
  then never drains the TX ring. The socket is bound in copy mode there.

Also changed: `rxBurst` wakes the kernel when it is waiting for fill-ring
buffers, and makes up later for frames it could not replace while the pool
was empty. Neither case was reproduced in these runs.

## What these numbers are not

- **One flow, one queue, one machine type, one zone.** Both VMs in
  `europe-west4-a`; placement relative to each other unknown.
- **Not a comparison with a native poll-mode driver.** There is no gVNIC
  driver in zig_dpdk yet; this is the baseline one would be measured against.
- **arm64 (C4A)** builds (`-Dtarget=aarch64-linux-musl`) and has not been run.
- **Multi-queue is untested.** Every run used one queue per machine.
