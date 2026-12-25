//! The core as a kernel would hold it, compiled for the freestanding targets (build.zig). It is
//! never linked or run: the exports make the compiler generate the code of every entry point.
const std = @import("std");
const ebpf = @import("root.zig");

var heap: [1 << 20]u8 = undefined;
var code: [4096]ebpf.Insn = undefined;

export fn ebpf_assemble(text: [*]const u8, len: usize) usize {
    var fba: std.heap.FixedBufferAllocator = .init(&heap);
    var report: ebpf.Report = .{};
    const p = ebpf.assemble(fba.allocator(), text[0..len], &report) catch return 0;
    return p.insns.len;
}

export fn ebpf_check(bytes: [*]const u8, len: usize) usize {
    var fba: std.heap.FixedBufferAllocator = .init(&heap);
    var found: [16]ebpf.Finding = undefined;
    const insns = ebpf.insn.fromBytes(bytes[0..len], &code) orelse return 1;
    return (ebpf.check(fba.allocator(), insns, .xdp, &found) catch return 1).len;
}

export fn ebpf_run(bytes: [*]const u8, len: usize, memory: [*]u8, size: usize) u64 {
    const insns = ebpf.insn.fromBytes(bytes[0..len], &code) orelse return 0;
    var vm: ebpf.Vm = .init(insns, .{});
    const base = vm.add(memory[0..size], true) orelse return 0;
    return vm.run(&.{ base, size }) catch 0;
}

export fn ebpf_print(bytes: [*]const u8, len: usize, out: [*]u8, size: usize) usize {
    var w: std.Io.Writer = .fixed(out[0..size]);
    const insns = ebpf.insn.fromBytes(bytes[0..len], &code) orelse return 0;
    ebpf.disasm.write(&w, insns, .{}) catch {};
    return w.end;
}

export fn ebpf_build() usize {
    var fba: std.heap.FixedBufferAllocator = .init(&heap);
    var b: ebpf.Builder = .init(fba.allocator());
    const l = b.label();
    b.jump(.r1, .eq, 0, l);
    b.place(l);
    b.ret(0);
    return (b.finish() catch return 0).len;
}
