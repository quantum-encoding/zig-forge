# Guardian Shield

**[Guardian Shield v9](guardian-shield-v9/INSTALL.md)** keeps AI coding agents and the build tools they
start away from the files you name. The kernel enforces it (BPF-LSM), so it makes no difference which
program, language or system call they use. [V9_STATUS.md](guardian-shield-v9/V9_STATUS.md) says what is
enforced, on which kernels that was tested, and what is not covered.

The other folders are separate tools that watch and report, and older documents. `uninstall-libwarden.sh`
takes the former `libwarden.so` off a machine.
