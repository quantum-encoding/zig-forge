# What the tools need from a kernel

The library needs nothing: files, memory and registers come from the caller. `zsym` reads
files. `ztrace` and `zdbg` use the interfaces below, with the numbers and layouts of Linux on
x86_64 and AArch64. zigix-os at 629c8ab has none of the `ptrace` part, no `process_vm_readv`
and no core files; of `/proc/PID` it has `maps` and `exe`, but not `mem` and `task`.

## In the order in which they become useful

1. **Core files.** `zdbg -c` works on any machine with a file that has these notes, so this
   part helps before anything can be traced. An ELF file of type `ET_CORE` with a `PT_LOAD`
   for each mapping and one `PT_NOTE`:

   | Note | Contents that are used |
   |---|---|
   | `NT_PRSTATUS` (1), one for each thread, the one that crashed first | signal, thread number, registers at byte 112 |
   | `NT_PRFPREG` (2) after its thread | vector registers |
   | `NT_ARM_TLS` (0x401) after its thread | thread pointer, AArch64 |
   | `NT_PRPSINFO` (3) | name and arguments |
   | `NT_AUXV` (6) | `AT_ENTRY`, `AT_SYSINFO_EHDR` |
   | `NT_SIGINFO` (0x53494749) | the address that faulted |
   | `NT_FILE` (0x46494c45) | which file is mapped where |

2. **Stop, look, go on.** `ptrace` with `SEIZE`, `INTERRUPT`, `CONT`, `DETACH`,
   `GETSIGINFO`, and `GETREGSET`/`SETREGSET` for `NT_PRSTATUS`; `NT_PRFPREG` and `NT_ARM_TLS`
   for reading. `wait4` with `__WALL` that reports stops, and `WNOHANG`. `ATTACH` and
   `TRACEME` are not used: with `SEIZE` a stop by job control can be told from others.
3. **Memory.** `process_vm_readv` to read. `/proc/PID/mem` to write, also into pages that the
   process itself may not write, which get a private copy: this is how breakpoints get into
   the code. A new page must be made visible to the processor's instruction side on AArch64.
4. **Single steps.** `SINGLESTEP`: `TF` on x86_64, `MDSCR_EL1.SS` with `SPSR.SS` on AArch64.
   The step of a system call instruction ends behind it.
5. **System calls.** `SYSCALL`, the option `TRACESYSGOOD`, and `GET_SYSCALL_INFO` (Linux 5.3),
   which has the number, arguments and result in one form for all processors.
6. **Children and threads.** The options `TRACEFORK`, `TRACEVFORK`, `TRACEVFORKDONE`,
   `TRACECLONE`, `TRACEEXEC`, `EXITKILL`; `GETEVENTMSG`; `LISTEN` for processes that job
   control has stopped. New children start seized and stopped, with the options of the parent.
7. **`/proc/PID/maps`** with names of files and `[vdso]`, and **`/proc/PID/task`**, to attach
   to all threads. `personality(ADDR_NO_RANDOMIZE)` is wanted and not needed.

## Who may trace whom

The kernel has to refuse, both for `ptrace` and for `process_vm_readv` and `/proc/PID/mem`:
a process of another user, one that has gained privileges by `exec` (set-user-ID or file
capabilities), and one that made itself undumpable. The check for `/proc/PID/mem` belongs to
each access or to the memory that was opened, and not to the process number, because an `exec`
can come between. A traced process that calls `exec` on such a file must not gain anything.
Core files of such processes are not written, or only for the administrator.
