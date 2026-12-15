# Build & Test Runbook — Zigix on Google Cloud

How to build a Zigix disk image and boot-test it on real hardware, using a
separate GCE build machine and a small test VM. This is the loop proven out on
Google Axion (Neoverse V2) — the aarch64 path is the primary, validated one.

**Why a separate machine:** GCE ARM (c4a/Axion) has **no nested virtualization**
(`/dev/kvm` is absent), so you can't run QEMU-KVM on the VM. The real test is
booting Zigix *as a GCE guest* from a custom disk image (KVM at the hypervisor,
not nested). (Local QEMU now boots both arches since the LAPIC MMIO fix — use it
for fast iteration; the GCE loop is the real-hardware validation.)

## Topology

```
  your workstation (this repo, gcloud authed as project owner)
        │  1. sync source (tar over ssh, no artifacts)
        ▼
  build machine  zigix-axion  (c4a-standard-4, Zig 0.16.0)
        │  2. build kernel + 2 GB UEFI disk image
        │  3. tar disk.raw  ->  ~3.5 MB (mostly zeros)
        ▼  4. scp tarball back to workstation
  your workstation
        │  5. upload to GCS + create GCE image   (owner creds — the VM's
        │                                          default SA is read-only)
        ▼
  test VM  zigix-test  (c4a-standard-1, boots Zigix directly)
        │  6. read serial console
        ▼
```

## Multi-agent convention

The build machine `zigix-axion` is **shared** between concurrent agents; test
VMs are **per-agent**. Rules:

- Each agent syncs/builds in its own directory on the build VM:
  `REMOTE_DIR=zigix-<agent>` (the sync step `rm -rf`'s that dir — never use
  another agent's dir).
- Each agent boots its own test VM: `TEST_VM=zigix-test-<agent>` (the boot
  step deletes and recreates that VM name).
- Test-VM boot disks are **100 GB** (default in `tools/gce-image-test.sh`).
- Image names are timestamped so parallel image creates don't collide.
- Don't stop/delete `zigix-axion` while another agent may be building.

Example (aarch64 agent):
```bash
REMOTE_DIR=zigix-arm TEST_VM=zigix-test-arm MACHINE_TYPE=c4a-standard-4 \
  tools/gce-image-test.sh
```

## Configuration (defaults used below)

| Var | Value |
|---|---|
| `PROJECT` | `YOUR_PROJECT_ID` |
| `ZONE` | `europe-west4-a` |
| `BUILD_VM` | `zigix-axion` (c4a-standard-4, Ubuntu 24.04 arm64) |
| `TEST_VM` | `zigix-test` (c4a-standard-1) |
| `BUCKET` | `YOUR_BUCKET` (GCS, europe-west4) |
| `ARCH` | `aarch64` (validated) and `x86_64` (validated 2026-07-18, see below) |

## Prerequisites

- `gcloud` authenticated as a project owner (image create + GCS write):
  `gcloud auth login --project YOUR_PROJECT_ID`
- The build machine exists and has Zig 0.16.0. If it was torn down, recreate it
  (see **One-time: build machine** below).

## Quick path — the helper script

```bash
# From this repo root, on your workstation:
tools/gce-image-test.sh --local         # build here → create image → boot → tail serial
ARCH=x86_64 TEST_VM=zigix-test-x86 MACHINE_TYPE=c4d-standard-4 \
  tools/gce-image-test.sh --local       # same for x86_64 (AMD Turin)
tools/gce-image-test.sh                 # build on the build machine instead (steps 1-4 below)
```

`--local` needs only Zig and Python 3 on the workstation: Zig cross-compiles
both arches and the image builders are plain Python, so the build machine is
optional. Both arches write `./disk.raw`; run them one after the other.

Without `--local` the script does every numbered step above. Either way it
streams the test VM's serial console at the end. Read the rest of this doc to
run the steps by hand or to understand what it does.

## Acceptance test

`tools/gce-acceptance-test.sh` reads the boot self-tests from the serial log and
runs an HTTP battery against port 80 of a running test VM. The test VMs carry
the network tag `zigix-test`; one firewall rule opens port 80 for that tag to
the workstation only:

```bash
gcloud compute firewall-rules create zigix-test-http --network=default \
  --direction=INGRESS --action=ALLOW --rules=tcp:80 \
  --target-tags=zigix-test --source-ranges=<workstation-public-ip>/32

tools/gce-acceptance-test.sh zigix-test-arm arm64  test-results/gce
tools/gce-acceptance-test.sh zigix-test-x86 x86_64 test-results/gce
```

Update the rule's source range when the workstation's address changes
(`gcloud compute firewall-rules update zigix-test-http --source-ranges=…`).

## Local pre-flight: the aarch64 image under QEMU

`tools/qemu-uefi-arm64.sh disk.raw boot.log 300` boots the disk image the
deploy script wrote under QEMU with the cloud VM's device layout: UEFI
firmware, NVMe root disk, GICv3 with an ITS, ACPI tables, and a virtio
network card in place of gVNIC. zinit's boot self-tests run as they do on the
VM, including the HTTP and HTTPS fetches when the image carries the client
binaries and a CA bundle (QEMU's user-mode network gives the guest a route
out). It needs a Linux host or VM with `qemu-system-aarch64` and the AAVMF
firmware; emulated, a boot through the self-tests to `login:` takes a few
minutes.

```bash
deploy_gce_image.sh build
tools/qemu-uefi-arm64.sh disk.raw /tmp/boot.log 300
grep -E 'test\] (Results|RESULTS)|login:|KERNEL' /tmp/boot.log
```

What it does not cover: the gVNIC driver, the real machine's memory size and
CPU features, and the HTTP load battery. A change to the aarch64 kernel goes
through this first and then through the cloud run. Give the VM a network
card: without one, loopback TCP does not deliver on aarch64 and `[poll-test]`
fails (see the roadmap).

`SNAP=off` keeps what the guest writes, to run Linux's `e2fsck` on the root
partition afterwards (it starts at LBA 204834 of the image).

`tools/qemu-uefi-x86.sh disk.raw boot.log 480` does the same for the x86_64
image (OVMF, NVMe, a legacy virtio network card). On an arm64 host it is pure
emulation: allow about eight minutes for a boot through the self-tests.

## System calls compared with Linux

`/bin/zconform` (source and how to record: `userspace/zconform/README.md`)
runs at boot as `[conform-test]`: a few hundred system calls, each answer
compared with what Linux gave for the same call. Every difference is a line
`[conform] <check>: Linux <x>, here <y>`, then `Results: n/m passed`. A
difference Zigix makes by design (`userspace/zconform/intended.txt`) is
marked `(on purpose)` and counted apart. It is reported by the acceptance
script and not gated on while the list is being worked through. The
expectations were recorded on real Linux kernels; never edit them by hand.

## Running your own program

Zigix runs static Linux-ABI ELF binaries: for Zig, target `x86_64-linux-none` or
`aarch64-linux-none` with `link_libc = false`. To try one on real hardware:

1. **Put it on the image.** Point `ZIGIX_EXTRA_BINS` at a directory of prebuilt
   binaries; each file lands in `/bin` under its own name.
   ```bash
   ZIGIX_EXTRA_BINS=/path/to/x86-bins ARCH=x86_64 TEST_VM=zigix-test-x86 \
     MACHINE_TYPE=c4d-standard-4 tools/gce-image-test.sh --local
   ```
   A program that makes TLS connections also needs trust anchors. The image
   carries none unless `ZIGIX_CA_BUNDLE` names a PEM file, which becomes
   `/etc/ssl/certs/ca-certificates.crt` (where `std.http.Client` and most TLS
   libraries look). Mozilla's list as published by curl is one source; check
   it against the hash published beside it:
   ```bash
   curl -sO https://curl.se/ca/cacert.pem
   curl -s https://curl.se/ca/cacert.pem.sha256   # compare with: shasum -a 256 cacert.pem
   ZIGIX_CA_BUNDLE=$PWD/cacert.pem ZIGIX_EXTRA_BINS=... tools/gce-image-test.sh --local
   ```
2. **Run it at boot.** zinit's `runClientTest(path, tag, trace_level)` runs a
   binary if it is on the image, waits at most 30 s, and prints `[tag] PASS`
   (exit 0) or `[tag] FAIL (...)` to the serial console. http_sentinel's demo is wired in
   this way as `[sentinel-test]`, and the acceptance script gates on it. Add a
   line next to it for a new program, or log in on the serial console and start
   it by hand.
3. **Read what the kernel did.** A process that calls
   `prctl(0x5A474958, level)` (`sys.trace(level)` in `userspace/lib/sys.zig`)
   gets its syscalls logged, and so does everything it forks or execs. Level 1
   logs the ones that fail:
   ```
   [sc-err] pid=36 nr=257 ret=-9 a0=0x00000000ffffff9c a1=0x00007ffffffe70d0
   ```
   Level 2 logs every call as `[sc] ...` in the same shape, which shows where a
   program that hangs stopped; level 0 turns it off. `nr` is the Linux syscall
   number for that architecture, `ret` the errno or result, `a0`/`a1` the first
   two arguments. `runClientTest` sets the level it is given for the program it
   starts. A syscall the kernel does not have at all is always logged
   (`[ENOSYS]` on x86_64, `Unknown syscall` on aarch64).

What works for a network client, as measured with http_sentinel's client (a
stock `std.http.Client`) on both machine types: name lookup over UDP against
the resolver in `/etc/resolv.conf`, TCP connect, and TLS with the
certificate checked against the bundle on disk and the kernel's wall clock.
zinit runs `/bin/zigix-sentinel-ext` (plain HTTP by hostname) and
`/bin/zigix-sentinel-tls` (HTTPS) when they are on the image; the acceptance
script reports both without gating on them, since they need a route out.

Things an unmodified program may assume that Zigix does not provide yet are
listed in `PRODUCTION_ROADMAP.md`; the ones that bite first: one CPU reported by
`sched_getaffinity`, no EINTR from a signal during `poll`, a 10 ms monotonic
clock on x86_64, no IPv6 (`socket(AF_INET6)` is EAFNOSUPPORT), no `/etc/hosts`,
no `/bin/sh`, no `$HOME`.

## One-time: build machine

Only if `zigix-axion` doesn't exist (`gcloud compute instances list`):

```bash
gcloud compute instances create zigix-axion \
  --project=YOUR_PROJECT_ID --zone=europe-west4-a \
  --machine-type=c4a-standard-4 \
  --image-family=ubuntu-2404-lts-arm64 --image-project=ubuntu-os-cloud \
  --boot-disk-size=100GB --boot-disk-type=hyperdisk-balanced \
  --labels=purpose=zigix-build

# Grow the FS to the full disk (resize happened after first boot):
gcloud compute ssh zigix-axion --zone=europe-west4-a --command='
  D=$(findmnt -no SOURCE /); DISK=$(lsblk -no PKNAME "$D")
  sudo growpart /dev/$DISK 1 && sudo resize2fs "$D"'

# Install build tools + Zig 0.16.0 (aarch64):
gcloud compute ssh zigix-axion --zone=europe-west4-a --command='
  set -e; export DEBIAN_FRONTEND=noninteractive
  sudo apt-get update -qq
  sudo apt-get install -y -qq git build-essential xorriso qemu-utils curl xz-utils
  cd /tmp
  curl -sSL -o zig.tar.xz https://ziglang.org/download/0.16.0/zig-aarch64-linux-0.16.0.tar.xz
  tar xf zig.tar.xz
  sudo rm -rf /usr/local/zig; sudo mv zig-aarch64-linux-0.16.0 /usr/local/zig
  sudo ln -sf /usr/local/zig/zig /usr/local/bin/zig
  zig version'
```

The build machine is **persistent** — teardown/recreate is slow, so leave it up
between sprints. Cost is a c4a-standard-4 while running; stop it (not delete) to
pause billing: `gcloud compute instances stop zigix-axion --zone=europe-west4-a`.

## Per-iteration loop (by hand)

### 1. Sync source to the build machine

No git remote required. Tar the working tree (excluding artifacts) straight to
the VM:

```bash
tar czf - --exclude=.git --exclude=.zig-cache --exclude=zig-out \
          --exclude='*.raw' --exclude='*.img' --exclude='*.iso' . \
  | gcloud compute ssh zigix-axion --zone=europe-west4-a --command='
      rm -rf ~/zigix && mkdir -p ~/zigix && tar xzf - -C ~/zigix'
```

*(Alternative: push this repo to a git remote and `git pull` on the VM — cleaner
history, but every test needs a commit. Tar-sync is faster for rapid iteration.)*

### 2–3. Build the kernel + disk image on the VM

```bash
gcloud compute ssh zigix-axion --zone=europe-west4-a --command='
  cd ~/zigix
  bash deploy_gce_image.sh build          # kernel + bootloader + ext4 root + GPT UEFI disk.raw
  tar -czf zigix-arm64.tar.gz disk.raw
  ls -lh zigix-arm64.tar.gz'
```

### 4. Pull the image tarball back

```bash
gcloud compute scp zigix-axion:~/zigix/zigix-arm64.tar.gz /tmp/zigix-arm64.tar.gz \
  --zone=europe-west4-a
```

### 5. Upload + create the GCE image (from your workstation, owner creds)

The build VM's default service account is storage read-only, so do this locally.
**Both guest-OS features are mandatory** — `GVNIC` or the c4a instance create
fails; `UEFI_COMPATIBLE` for the UEFI boot path.

```bash
IMG=zigix-arm64-$(date +%Y%m%d-%H%M)
gcloud storage cp /tmp/zigix-arm64.tar.gz gs://YOUR_BUCKET/$IMG.tar.gz \
  --project=YOUR_PROJECT_ID
gcloud compute images create $IMG \
  --project=YOUR_PROJECT_ID \
  --source-uri=gs://YOUR_BUCKET/$IMG.tar.gz \
  --guest-os-features=UEFI_COMPATIBLE,GVNIC \
  --architecture=ARM64
```

### 6. Boot the test VM

```bash
gcloud compute instances delete zigix-test --zone=europe-west4-a --quiet 2>/dev/null
# wait for the delete to finish:
until ! gcloud compute instances describe zigix-test --zone=europe-west4-a \
        --format='value(name)' >/dev/null 2>&1; do sleep 3; done

gcloud compute instances create zigix-test \
  --project=YOUR_PROJECT_ID --zone=europe-west4-a \
  --machine-type=c4a-standard-1 --image=$IMG \
  --boot-disk-size=100GB --boot-disk-type=hyperdisk-balanced \
  --network-interface=nic-type=GVNIC,stack-type=IPV4_ONLY,subnet=default \
  --no-shielded-secure-boot --no-shielded-vtpm --no-shielded-integrity-monitoring \
  --maintenance-policy=TERMINATE --no-restart-on-failure \
  --metadata=serial-port-enable=TRUE --labels=purpose=zigix-test
```

Boot-disk must be **≥ 4 GB** (hyperdisk minimum) even though the image is 2 GB.
Shielded features are off because Zigix isn't secure-boot signed.

### 7. Read the serial console

```bash
# Read-only dump of the boot log:
gcloud compute instances get-serial-port-output zigix-test --zone=europe-west4-a --port=1

# Interactive (to type at the login prompt once a getty is wired):
gcloud compute connect-to-serial-port zigix-test --zone=europe-west4-a
```

A healthy boot ends at `login:` after `[cpu] ARM Neoverse-V2`,
`[rng] Hardware RNG available (FEAT_RNG)`, `[fs-test] 20/20 passed`,
`zhttpd: listening on port 80`, with no `PSCI CPU_ON failed`, `DEADLOCK`,
`[tick]`, or `[dp]` noise. Both arches also print `[fpu-test] PASS` and
`[smp-spread] user code ran on N CPUs`, N being the number online.

## Gotchas (learned the hard way)

- **No `/dev/kvm` on c4a** — GCE ARM has no nested virt. Don't try QEMU-KVM on the
  VM; boot Zigix as a GCE guest instead.
- **Image needs `GVNIC` guest-OS feature** or `c4a` instance creation errors with
  "NicType can only be set to GVNIC". Zigix has a gVNIC driver, so it works.
- **Boot disk ≥ 4 GB** — hyperdisk-balanced minimum, though the image is 2 GB.
- **Upload/image-create needs owner creds** — the build VM's default SA is
  `devstorage.read_only`. Do steps 5 from your workstation, not the VM.
- **`disk.raw` compresses to ~3.5 MB** (mostly zeros) — cheap to move; never
  transfer the uncompressed 2 GB or the ~1 GB ext4 root.
- **`grep` on this box** is a wrapper that can fail silently — use `/usr/bin/grep`
  or `rg` in scripts.
- **x86_64 is validated on GCE** (2026-07-18, c3-standard-4): boots to `login:`
  with 4 CPUs online, NVMe root (hyperdisk), gVNIC configured, ext4 tests 7/8,
  `zhttpd: listening on port 80`. The loop mirrors aarch64 but uses
  `deploy_gce_image_x86.sh` (kernel `zig build`, `bootloader_x86` BOOTX64.efi,
  unsuffixed userspace binaries, `make_gce_disk.py --arch=x86_64`), tarball
  `zigix-x86.tar.gz`, image arch `X86_64` with `UEFI_COMPATIBLE,GVNIC`.
  On c3 the boot disk is NVMe (no virtio-blk) and the NIC is gVNIC-only — both
  drivers are exercised. Local pre-flight: `deploy_gce_image_x86.sh build`
  then `test-qemu` (OVMF, virtio-blk path).

## Teardown / cost

```bash
# Pause the build machine (keeps disk, stops compute billing):
gcloud compute instances stop zigix-axion --zone=europe-west4-a
# Delete the throwaway test VM:
gcloud compute instances delete zigix-test --zone=europe-west4-a --quiet
# Old images/tarballs accumulate in gs://YOUR_BUCKET and `gcloud compute images`;
# prune periodically.
```
