# zig_dpdk

A network stack in Zig that takes packets from the network card in the program itself, without the kernel's
network code. It has drivers for AF_XDP (Linux) and for Intel 82599 cards through VFIO, and reads and writes ARP,
IPv4, UDP and TCP headers.

```sh
zig build test
zig build run            # measures the packet buffers and queues; needs no card
```

On Linux, as root, with a network interface that nothing else uses:

```sh
zig build xdp-echo -Dtarget=x86_64-linux-musl
sudo zig-out/bin/zig-dpdk-xdp-echo ens4 60       # sends UDP packets back for 60 seconds
```

**The kernel no longer sees the packets of that interface.** Do not use the one that your SSH connection runs over.

| Step | Program |
|---|---|
| `xdp-echo` | Sends UDP packets back |
| `xdp-blast` | Makes traffic through the driver and measures what returns |
| `udp-probe` | Makes traffic through an ordinary socket |
| `hw-test` | Tries an 82599 card that is bound to `vfio-pci` (`scripts/setup_vfio.sh`) |

Runs on a real card, with what was measured: [docs/AF_XDP_ON_GCE.md](docs/AF_XDP_ON_GCE.md). Other programs import
the module from `src/lib.zig`.
