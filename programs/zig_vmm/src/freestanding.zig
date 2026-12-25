//! Root of the freestanding compile check: reaches every part of the device model.

const vmm = @import("root.zig");

export fn zig_vmm_check(f: *vmm.virtio_pci.Function, mem: *const vmm.memory.Memory, s: *vmm.serial.Serial, b: *vmm.blk.Block, n: *vmm.net.Net, c: *vmm.console.Console, r: *vmm.rng.Rng, lines: *const vmm.virtio_pci.Lines) usize {
    var bytes: [8]u8 = undefined;
    for ([_]vmm.virtio.Device{ b.device(), n.device(), c.device(), r.device() }) |d| {
        f.init(d, mem, lines.*, .{ .slot = 1, .irq = 1, .io = 0, .table = 0, .modern = 0 });
        f.readConfig(0, &bytes);
        _ = f.writeConfig(0, &bytes);
        _ = f.readBar(4, 0, &bytes);
        _ = f.writeBar(4, 0, &bytes);
    }
    n.deliver(&f.core, &bytes);
    s.out(0, s.in(0));
    const clock: vmm.pc.Clock = .{};
    vmm.acpi.install(mem, 1) catch return 1;
    const entry = vmm.boot.load(mem, .linux, .{ .kernel = &bytes, .seed = &@splat(0) }) catch return 2;
    return c.input(&f.core, &bytes) + s.receive(&bytes) + clock.read(0) + @as(usize, @truncate(entry.rip));
}
