//! The parts of macOS's Hypervisor.framework that the machine uses (arm64, macOS 15 or
//! later for the interrupt controller). The functions are looked up when the program runs,
//! so building needs no SDK. tools/hvf_layout.py compares the numbers with the headers.

const std = @import("std");

pub const Vcpu = u64;
pub const Return = u32;
pub const success: Return = 0;
pub const denied: Return = 0xfae94007;

pub const Exit = extern struct {
    reason: u32,
    exception: extern struct { syndrome: u64, virtual_address: u64, physical_address: u64 },
};

pub const EXIT_REASON_CANCELED = 0;
pub const EXIT_REASON_EXCEPTION = 1;
pub const EXIT_REASON_VTIMER_ACTIVATED = 2;

pub const REG_X0 = 0;
pub const REG_PC = 31;
pub const REG_CPSR = 34;

pub const SYS_REG_MPIDR_EL1 = 0xc005;
pub const SYS_REG_SCTLR_EL1 = 0xc080;
pub const SYS_REG_CPACR_EL1 = 0xc082;

pub const MEMORY_READ = 1;
pub const MEMORY_WRITE = 2;
pub const MEMORY_EXEC = 4;

const Object = ?*anyopaque;

pub const Api = struct {
    hv_vm_create: *const fn (config: Object) callconv(.c) Return,
    hv_vm_map: *const fn (address: *anyopaque, ipa: u64, size: usize, flags: u64) callconv(.c) Return,
    hv_vcpu_create: *const fn (vcpu: *Vcpu, exit: **Exit, config: Object) callconv(.c) Return,
    hv_vcpu_run: *const fn (vcpu: Vcpu) callconv(.c) Return,
    hv_vcpu_get_reg: *const fn (vcpu: Vcpu, reg: u32, value: *u64) callconv(.c) Return,
    hv_vcpu_set_reg: *const fn (vcpu: Vcpu, reg: u32, value: u64) callconv(.c) Return,
    hv_vcpu_get_sys_reg: *const fn (vcpu: Vcpu, reg: u16, value: *u64) callconv(.c) Return,
    hv_vcpu_set_sys_reg: *const fn (vcpu: Vcpu, reg: u16, value: u64) callconv(.c) Return,
    hv_gic_config_create: *const fn () callconv(.c) Object,
    hv_gic_config_set_distributor_base: *const fn (config: Object, base: u64) callconv(.c) Return,
    hv_gic_config_set_redistributor_base: *const fn (config: Object, base: u64) callconv(.c) Return,
    hv_gic_create: *const fn (config: Object) callconv(.c) Return,
    hv_gic_set_spi: *const fn (interrupt: u32, level: bool) callconv(.c) Return,

    pub fn load() ?Api {
        const handle = std.c.dlopen("/System/Library/Frameworks/Hypervisor.framework/Hypervisor", .{ .NOW = true }) orelse return null;
        var api: Api = undefined;
        inline for (comptime std.meta.fieldNames(Api)) |name| {
            const at = std.c.dlsym(handle, name ++ "") orelse return null;
            @field(api, name) = @ptrCast(@alignCast(at));
        }
        return api;
    }
};

comptime {
    std.debug.assert(@sizeOf(Exit) == 32);
    std.debug.assert(@offsetOf(Exit, "exception") == 8);
}
