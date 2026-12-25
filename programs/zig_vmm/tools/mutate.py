#!/usr/bin/env python3
"""Break one rule at a time in a copy of the source and see that `zig build unit` turns red.

    python3 -I tools/mutate.py ZIG [NAME...]          # from programs/zig_vmm

A mutant that does not compile or that runs into the time limit is reported as such and does
not count as caught.
"""
import concurrent.futures, os, pathlib, re, shutil, subprocess, sys, tempfile

M = [
 # name, file, old, new
 ("mem-end", "memory.zig", "len > r.bytes.len - off", "len > r.bytes.len - off + 1"),
 ("mem-overlap", "memory.zig", "r.base < o.base + o.bytes.len and o.base < end", "r.base == o.base and end == 0"),
 ("queue-size-power", "virtq.zig", " or !std.math.isPowerOfTwo(q.size)", ""),
 ("queue-align-desc", "virtq.zig", "q.desc_addr % 16 != 0 or ", ""),
 ("queue-align-avail", "virtq.zig", "q.avail_addr % 2 != 0 or ", ""),
 ("queue-align-used", "virtq.zig", " or q.used_addr % 4 != 0", ""),
 ("queue-desc-extent", "virtq.zig", "mem.slice(q.desc_addr, 16 * n)", "mem.slice(q.desc_addr, 16 * n - 16)"),
 ("queue-avail-extent", "virtq.zig", "mem.slice(q.avail_addr, 6 + 2 * n)", "mem.slice(q.avail_addr, 4 + 2 * n)"),
 ("queue-used-extent", "virtq.zig", "mem.slice(q.used_addr, 6 + 8 * n)", "mem.slice(q.used_addr, 4 + 8 * n)"),
 ("avail-index", "virtq.zig", "if (waiting > q.size) return error.BadAvailIndex;", ""),
 ("desc-index", "virtq.zig", "if (index >= entries) return error.BadDescriptorIndex;", "if (index > entries) return error.BadDescriptorIndex;"),
 ("chain-length", "virtq.zig", "if (seen == q.size) return error.ChainTooLong;", "if (seen == q.size + 1) return error.ChainTooLong;"),
 ("indirect-negotiated", "virtq.zig", "!direct or !q.indirect or", "!direct or"),
 ("indirect-nested", "virtq.zig", "!direct or !q.indirect or", "!q.indirect or"),
 ("indirect-next", "virtq.zig", "!q.indirect or flags & f_next != 0", "!q.indirect"),
 ("indirect-ragged", "virtq.zig", "len == 0 or len % 16 != 0", "len == 0"),
 ("indirect-empty", "virtq.zig", "len == 0 or len % 16 != 0", "len % 16 != 0"),
 ("readable-first", "virtq.zig", "if (chain.readable != chain.count) return error.ReadableAfterWritable;", ""),
 ("no-interrupt-flag", "virtq.zig", "return memory.load(u16, q.avail) & 1 == 0;", "return true;"),
 ("event-idx", "virtq.zig", "return q.next_used -% event -% 1 < q.next_used -% old;", "return q.next_used != old or event == 0;"),
 ("avail-event", "virtq.zig", "if (q.event_idx) memory.store(u16, q.used[4 + 8 * @as(usize, q.size) ..], q.next_avail);", ""),
 ("unpop", "virtq.zig", "q.next_avail -%= 1;", "q.next_avail -%= 0;"),
 ("features-offered", "virtio.zig", "c.driver_features & ~c.offered() == 0 and c.modern()", "c.modern()"),
 ("features-version-1", "virtio.zig", "c.driver_features & ~c.offered() == 0 and c.modern()", "c.driver_features & ~c.offered() == 0"),
 ("features-late", "virtio.zig", "if (c.status & (Status.features_ok | Status.driver_ok) != 0) return;", ""),
 ("features-legacy-mask", "virtio.zig", "c.driver_features &= c.offered() & 0xffff_ffff;", ""),
 ("driver-ok-alone", "virtio.zig", "if (v & Status.features_ok == 0) v &= ~Status.driver_ok;", "if (v & Status.features_ok == 0) v |= Status.driver_ok;"),
 ("stop-after-trouble", "virtio.zig", "c.status |= Status.needs_reset;", "c.status &= ~Status.driver_ok;"),
 ("tell-of-trouble", "virtio.zig", "        c.interrupt.raise(c.interrupt.ctx, null);\n", ""),
 ("reset-features", "virtio.zig", "        c.driver_features = 0;\n        c.trouble", "        c.trouble"),
 ("reset-queues", "virtio.zig", "        c.resetQueues();\n        c.device.reset", "        c.device.reset"),
 ("moving-queue", "virtio_pci.zig", "if (q.enabled) return;\n                        setHalf", "setHalf"),
 ("config-end", "virtio.zig", "if (offset >= config.len) return;", "if (offset > config.len + 8) return;"),
 ("blk-past-end", "blk.zig", " or len / sector > b.sectors - first", ""),
 ("blk-first", "blk.zig", "first > b.sectors or len / sector > b.sectors - first", "(first *% sector +% len) / sector > b.sectors"),
 ("blk-ragged", "blk.zig", "len % sector != 0 or len > max_request", "len > max_request"),
 ("blk-read-only", "blk.zig", "if (b.read_only) return .io_error;", ""),
 ("blk-sync", "blk.zig", "if (!core.has(Feature.flush)) try b.store.sync(b.store.ctx);", "if (core.has(Feature.flush)) try b.store.sync(b.store.ctx);"),
 ("blk-status-place", "blk.zig", "_ = virtq.scatter(chain.out(), writable - 1,", "_ = virtq.scatter(chain.out(), 0,"),
 ("blk-short-header", "blk.zig", "if (virtq.gather(chain.in(), 0, &header) != header.len) return .io_error;", "_ = virtq.gather(chain.in(), 0, &header);"),
 ("net-long", "net.zig", " or total > header + max_frame", ""),
 ("net-short", "net.zig", "total < header + min_frame or ", ""),
 ("net-legacy-header", "net.zig", "return if (core.modern()) 12 else 10;", "return if (core.modern()) 12 else 12;"),
 ("net-small-buffer", "net.zig", "if (virtq.length(chain.out()) < header + frame.len) {", "if (false) {"),
 ("blk-max", "blk.zig", " or len > max_request", ""),
 ("console-max", "console.zig", ", .limit = max_output", ""),
 ("batch-bytes", "virtio.zig", " and bytes < batch_bytes", " and (bytes < batch_bytes or true)"),
 ("lock-exclusion", "lock.zig", "if (now == ticket) return;", "if (now == ticket or now != ticket) return;"),
 ("sandbox-live", "sandbox.zig", "if (linux.seccomp(1, 1, &program) != 0) return error.SandboxFailed;", "_ = &program;"),
 ("rng-limit", "rng.zig", ", .limit = max_request", ""),
 ("msix-vector", "virtio_pci.zig", "return if (v < vectors) v else no_vector;", "return v;"),
 ("msix-mask", "virtio_pci.zig", "if (v.masked or", "if ("),
 ("msix-table-end", "virtio_pci.zig", " or offset / 16 >= vectors", ""),
 ("isr-clears", "virtio_pci.zig", "        const v = f.isr;\n        f.isr = 0;", "        const v = f.isr;"),
 ("window-bar", "virtio_pci.zig", "bar >= pci.max_bars or ", ""),
 ("window-extent", "virtio_pci.zig", "if (offset >= size or n > size - offset) return null;", "if (offset >= size and size == 0) return null;"),
 ("window-length", "virtio_pci.zig", "(n != 1 and n != 2 and n != 4)", "n == 0"),
 ("bar-io-switch", "pci.zig", "if (c.get(u16, 0x04) & needed == 0) return null;", "if (c.get(u16, 0x04) & needed == 0xffff) return null;"),
 ("bar-extent", "pci.zig", "off < bar.size and len <= bar.size - off", "off < bar.size and len <= bar.size"),
 ("bar-read-only", "pci.zig", "(c.bytes[at + i] & ~mask) | (b & mask)", "(mask & 0) | b"),
 ("pci-one-bus", "pci.zig", "a >> 16 & 0xff != 0 or ", ""),
 ("pci-one-function", "pci.zig", " or a >> 8 & 7 != 0", ""),
 ("uart-room", "serial.zig", "@min(bytes.len, s.room())", "bytes.len"),
 ("uart-priority", "serial.zig", "s.enable & Enable.received != 0 and s.held > 0", "s.enable & Enable.received != 0 and s.held > 9"),
 ("uart-identify", "serial.zig", "if (c == 2) s.empty_event = false;", ""),
 ("s5-type", "pc.zig", " and v >> 10 & 7 == s5", ""),
 ("s5-enable", "pc.zig", "v & 1 << 13 != 0 and ", ""),
 ("acpi-checksum", "acpi.zig", "h[9] = checksum(&h) +% checksum(body);", "h[9] = checksum(&h);"),
 ("linux-extent", "boot.zig", "    if (end > lowEnd(mem)) return error.NotEnoughMemory;\n    mem.copyIn(at, body)", "    mem.copyIn(at, body)"),
 ("linux-64-bit", "boot.zig", "if (xloadflags & 1 == 0) return error.UnsupportedKernel;", "if (xloadflags == 0xffff) return error.UnsupportedKernel;"),
 ("linux-cmdline", "boot.zig", "if (in.cmdline.len > header.get(k, u32, 0x238)) return error.CommandLineTooLong;", ""),
 ("linux-setup-end", "boot.zig", " or setup_end > 0x290", ""),
 ("initrd-floor", "boot.zig", "if (at < floor) return error.NotEnoughMemory;", "if (at < floor and floor == 0) return error.NotEnoughMemory;"),
 ("elf-file-extent", "elf.zig", "if (offset > file.len or len > file.len - offset) return error.BadKernel;", "if (offset > file.len or len > file.len - offset) return file[0..0];"),
 ("elf-filesz", "elf.zig", "if (s.filesz > s.memsz) return error.BadKernel;", ""),
 ("elf-low", "elf.zig", "if (at < p.floor) return error.UnsupportedKernel;", ""),
 ("elf-top", "elf.zig", "            if (end > p.ceiling) return error.NotEnoughMemory;\n            // The rest", "            // The rest"),
 ("note-end", "elf.zig", "if (end > rest.len) break;", ""),
 ("cmdline-nul", "boot.zig", " or std.mem.indexOfScalar(u8, in.cmdline, 0) != null", ""),
 ("zigix-size", "boot.zig", "if (end > zigix_physical + (1 << 30)) return error.UnsupportedKernel;", ""),
 ("zigix-far", "boot.zig", "if (gigabytes > 512) return error.UnsupportedKernel;", ""),
 ("sandbox-arch", "sandbox.zig", "p.add(jump_equal, arch_x86_64, 1, 0);", "p.add(jump_equal, arch_x86_64, 1, 1);"),
 ("sandbox-argument", "sandbox.zig", "p.add(jump_equal, w.value, 0, steps);", "p.add(jump_equal, w.value, 0, 0);"),
 ("sandbox-default", "sandbox.zig", "    p.add(return_constant, kill_process, 0, 0);\n    return p;", "    p.add(return_constant, allow, 0, 0);\n    return p;"),
 ("elf-machine", "elf.zig", "!= @backingInt(machine)) return", "== 0 * @backingInt(machine)) return"),
 ("arm-ram", "boot_arm64.zig", "if (end > tree_at) return error.NotEnoughMemory;", ""),
 ("arm-initrd", "boot_arm64.zig", "if (in.initrd.len > tree_at - end) return error.NotEnoughMemory;", ""),
 ("arm-endian", "boot_arm64.zig", "flags & 1 != 0) return", "flags & 1 > 1) return"),
 ("arm-old-image", "boot_arm64.zig", "if (image_size == 0 or", "if ("),
 ("arm-offset", "boot_arm64.zig", "text_offset >= block or text_offset % layout.page != 0", "text_offset >= block"),
 ("arm-offset-far", "boot_arm64.zig", "text_offset >= block or text_offset % layout.page != 0", "text_offset % layout.page != 0"),
 ("arm-entry", "boot_arm64.zig", "if (e.entry < layout.ram or e.entry >= end) return error.UnsupportedKernel;", ""),
 ("arm-cmdline", "boot_arm64.zig", "in.cmdline.len >= cmdline_max or ", ""),
 ("mmio-width", "virtio_mmio.zig", "if (in.len != 4 or offset >= config_at) return null;", "if (offset >= config_at) return null;"),
 ("mmio-disable", "virtio_mmio.zig", "else q.enabled = false;", "else q.enabled = true;"),
 ("mmio-size", "virtio_mmio.zig", "std.math.cast(u16, v) orelse 0),", "@truncate(v)),"),
 ("mmio-ack", "virtio_mmio.zig", "s.isr &= ~v;", ""),
 ("mmio-page-size", "virtio_mmio.zig", "if (v != 0 and (s.page_size == 0 or s.alignment == 0)) return;", ""),
 ("mmio-power", "virtio_mmio.zig", "v != 0 and std.math.isPowerOfTwo(v) and", "v != 0 and"),
 ("mmio-reset", "virtio_mmio.zig", "        // Not the page size:", "        s.page_size = 0; //"),
 ("mmio-old-features", "virtio_mmio.zig", "if (s.legacy) s.core.offered() & 0xffff_ffff else s.core.offered()", "s.core.offered()"),
 ("psci-target", "psci.zig", "if (affinity < p.cpus)", "if (affinity <= p.cpus)"),
 ("psci-address", "psci.zig", "a[1] >= p.ram_end or ", ""),
 ("psci-twice", "psci.zig", ".pending => return .{ .answer = on_pending },", ".pending => {},"),
 ("psci-narrow", "psci.zig", "if (wide) x[1..4].* else", "if (wide or true) x[1..4].* else"),
 ("abort-valid", "abort.zig", "if (!valid or table_walk) return null;", "if (!valid and table_walk) return null;"),
 ("abort-sign", "abort.zig", "const extended: u64 = if (a.signed)", "const extended: u64 = if (false)"),
 ("input-pending", "input.zig", "std.mem.copyForwards(u8, &i.pending, i.pending[n..i.len]);", ""),
 ("fdt-room", "fdt.zig", "if (padded > w.buf.len -| w.at) return error.TreeTooLarge;\n        @memset(w.buf[w.at..][0..padded], 0);\n        @memcpy(w.buf[w.at..][0..data.len]", "@memset(w.buf[w.at..][0..padded], 0);\n        @memcpy(w.buf[w.at..][0..data.len]"),
]


def attempt(m):
    name, file, old, new = m
    with tempfile.TemporaryDirectory(prefix="mutant-") as d:
        d = pathlib.Path(d)
        shutil.copytree("src", d / "src")
        for f in ("build.zig", "build.zig.zon"):
            if os.path.exists(f):
                shutil.copy(f, d)
        p = d / "src" / file
        text = p.read_text()
        if text.count(old) != 1:
            return name, f"BAD MUTATION: found {text.count(old)} times", ""
        p.write_text(text.replace(old, new))
        try:
            r = subprocess.run([zig, "build", "unit", "-Doptimize=Debug", "--cache-dir", str(d / "cache")], cwd=d,
                               capture_output=True, text=True, timeout=100)
        except subprocess.TimeoutExpired:
            return name, "TIMEOUT", ""
        out = r.stdout + r.stderr
        if r.returncode == 0:
            return name, "SURVIVED", ""
        if re.search(r"src/\S+: error: ", out):
            return name, "DOES NOT COMPILE", out[:400]
        tests = sorted(set(re.findall(r"error: '[\w.]*?test\.([^']+)' (?:failed|terminated|logged)", out)))
        tests = tests or re.findall(r"(?:thread \d+ )?panic: (.*)", out)[:1] or re.findall(r"error: .*", out)[:1]
        return name, "red", "; ".join(tests)[:160]


zig = os.path.abspath(sys.argv[1])
if __name__ == "__main__":
    chosen = [m for m in M if not sys.argv[2:] or m[0] in sys.argv[2:]]
    red = 0
    with concurrent.futures.ThreadPoolExecutor(os.cpu_count()) as pool:
        for name, verdict, by in pool.map(attempt, chosen):
            red += verdict == "red"
            print(f"| `{name}` | {verdict} | {by} |", flush=True)
    print(f"{red} of {len(chosen)} red")
    sys.exit(red != len(chosen))
