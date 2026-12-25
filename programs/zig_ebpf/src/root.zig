//! zig_ebpf: eBPF programs written, read, checked and run without LLVM or libbpf.
//! The core does no I/O and uses the caller's allocator.

pub const insn = @import("insn.zig");
pub const helpers = @import("helpers.zig");
pub const disasm = @import("disasm.zig");
pub const builder = @import("builder.zig");
pub const interp = @import("interp.zig");
pub const checker = @import("check.zig");
pub const btf = @import("btf.zig");
pub const elf = @import("elf.zig");
pub const core_relo = @import("core_relo.zig");
pub const object = @import("object.zig");
pub const Btf = btf.Btf;
pub const Object = object.Object;
pub const section = @import("section.zig");
/// Loading into Linux. Everything else works without an operating system.
pub const linux = if (on_linux) @import("linux.zig") else struct {};
pub const attach = if (on_linux) @import("attach.zig") else struct {};
pub const loader = if (on_linux) @import("loader.zig") else struct {};
const on_linux = @import("builtin").os.tag == .linux;
const asm_ = @import("asm.zig");

pub const Insn = insn.Insn;
pub const Op = insn.Op;
pub const Reg = insn.Reg;
pub const Size = insn.Size;
pub const Helper = disasm.Helper;

pub const assemble = asm_.assemble;
pub const Program = asm_.Program;
pub const Report = asm_.Report;
pub const max_insns = asm_.max_insns;

pub const Builder = builder.Builder;
pub const Label = builder.Label;
pub const check = checker.check;
pub const Finding = checker.Finding;
pub const Vm = interp.Vm;

test {
    _ = @import("anchor_test.zig");
    _ = @import("unit_test.zig");
    _ = @import("object_test.zig");
}
