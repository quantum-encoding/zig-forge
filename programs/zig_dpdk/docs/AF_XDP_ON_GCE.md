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
zig build xdp-echo udp-probe -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe
# copy zig-out/bin/zig-dpdk-xdp-echo and zig-dpdk-udp-probe to both VMs

# machine under test
sudo ethtool -L ens4 rx 1 tx 1
sudo ethtool -G ens4 rx-buf-len 2048
sudo ethtool -K ens4 rx-gro-hw off
sudo ./zig-dpdk-xdp-echo ens4 60          # echo UDP on ens4 queue 0 for 60 s

# generator: 5 s at 100,000 datagrams/s, 64-byte payload
./zig-dpdk-udp-probe <address of the other VM's ens4> 9000 500000 100000 64
```

`zig-dpdk-xdp-echo` prints which hook the program is on and whether the socket
is zero-copy, then swaps the endpoints of every IPv4/UDP frame and sends the
same buffer back. `zig-dpdk-udp-probe` sends through an ordinary kernel socket
and matches what returns by sequence number and content.

## Results, 2026-12-15

Driver's hook, zero-copy socket, one queue, 5 s per rate, 64-byte payload:

| Rate (datagrams/s) | Returned | Round trip p50 | p99 | p99.9 | max |
|---|---|---|---|---|---|
| 1,000 | 5,000 of 5,000 | 31.5 µs | 38.6 µs | 53.3 µs | 104.3 µs |
| 10,000 | 50,000 of 50,000 | 28.0 µs | 32.5 µs | 52.7 µs | 331.3 µs |
| 50,000 | 250,000 of 250,000 | 49.4 µs | 59.7 µs | 63.8 µs | 384.6 µs |
| 100,000 | 500,000 of 500,000 | 46.7 µs | 64.1 µs | 71.1 µs | 369.4 µs |
| 200,000 | 1,000,000 of 1,000,000 | 48.6 µs | 62.0 µs | 70.2 µs | 525.1 µs |
| 400,000 | 2,000,000 of 2,000,000 | 49.7 µs | 64.0 µs | 72.7 µs | 569.7 µs |

No duplicate or damaged datagram in any run.

Generic hook, copy-mode socket (RX buffer length left at 4096):

| Rate | Returned | Round trip p50 | p99 |
|---|---|---|---|
| 100,000 | 500,000 of 500,000 | 49.6 µs | 63.4 µs |
| 400,000 | 2,000,000 of 2,000,000 | 49.5 µs | 65.3 µs |

## What these numbers are not

- **Not the echo's ceiling.** The generator, one thread on a kernel socket,
  was not pushed past 400,000/s, and the echo lost nothing there in either
  mode. How many packets per second the driver can move is still unmeasured.
- **Not the echo's latency.** The round trip includes the generator's kernel
  UDP stack twice and the network twice. The two modes are indistinguishable
  here for the same reason.
- **One flow, one queue, one machine type.** arm64 (C4A) builds
  (`-Dtarget=aarch64-linux-musl`) and has not been run.

A generator that itself transmits through the driver is the next step: it is
what can find the ceiling and separate the two modes.
