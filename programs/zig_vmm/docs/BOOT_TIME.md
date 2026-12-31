# Boot time under zig_vmm

Measured 25 Dec 2026 with `tools/compare_qemu.py` (8 rounds, taking turns) on a Google Cloud
n2-standard-4 with nested virtualization, so all three are slower than on real hardware. Debian's
6.1.0-59-cloud-amd64, 512 MiB, one processor, a disk and an entropy device; zvmm also has a console
device. Seconds from starting the monitor, median (least to most):

| Monitor | init's first line | guest switched off |
|---|---|---|
| zvmm (ReleaseSafe) | 0.528 (0.522 to 0.543) | 0.606 (0.579 to 0.624) |
| QEMU 7.2.22 `-M microvm,pcie=on,rtc=on` | 0.567 (0.555 to 0.577) | 0.647 (0.644 to 0.657) |
| QEMU 7.2.22 `-M pc` | 0.680 (0.665 to 0.687) | 0.758 (0.737 to 0.784) |

0.2 s of each is a sleep in the guest's init. QEMU does far more than zvmm; this compares only the boot of
one small guest. Disk and network throughput were not measured.

On an Apple M5 Max with macOS 27.3.1, the same script with Debian's 6.1.0-59-cloud-arm64, 6 rounds, while
other work kept the Mac busy (load average 43 on 18 processors), so the spread is wide and the two are not told apart:

| Monitor | init's first line | guest switched off |
|---|---|---|
| zvmm (ReleaseSafe) | 0.939 (0.701 to 1.166) | 0.950 (0.710 to 1.173) |
| QEMU 11.1.4 `-M virt -accel hvf` | 0.944 (0.860 to 1.102) | 0.952 (0.869 to 1.142) |
