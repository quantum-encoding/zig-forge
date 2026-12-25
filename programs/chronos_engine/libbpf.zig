//! Hand bindings for the part of libbpf (bpf/bpf.h, bpf/libbpf.h, linux/bpf.h) that the chronos
//! programs use. Zig 0.17 has no @cImport. `zig build check-bindings` compares all of it with
//! the installed headers.

pub const bpf_object = opaque {};
pub const bpf_program = opaque {};
pub const bpf_map = opaque {};
pub const bpf_link = opaque {};
pub const ring_buffer = opaque {};
pub const ring_buffer_opts = opaque {};

/// The kernel fills in as much as the size it is given, so an older or newer kernel is no
/// problem; only `type` and `name` are read.
pub const bpf_map_info = extern struct {
    type: u32,
    id: u32,
    key_size: u32,
    value_size: u32,
    max_entries: u32,
    map_flags: u32,
    name: [16]u8,
    ifindex: u32,
    btf_vmlinux_value_type_id: u32,
    netns_dev: u64,
    netns_ino: u64,
    btf_id: u32,
    btf_key_type_id: u32,
    btf_value_type_id: u32,
    btf_vmlinux_id: u32,
    map_extra: u64,
    hash: u64,
    hash_size: u32,
    reserved: u32,
};

pub const BPF_ANY: c_int = 0;
pub const BPF_MAP_TYPE_HASH: c_int = 1;

pub const ring_buffer_sample_fn = ?*const fn (ctx: ?*anyopaque, data: ?*anyopaque, size: c_ulong) callconv(.c) c_int;

pub extern "c" fn bpf_obj_get(path: [*c]const u8) c_int;
pub extern "c" fn bpf_obj_get_info_by_fd(fd: c_int, info: ?*anyopaque, info_len: *u32) c_int;
pub extern "c" fn bpf_map_get_next_id(start_id: u32, next_id: *u32) c_int;
pub extern "c" fn bpf_map_get_fd_by_id(id: u32) c_int;
pub extern "c" fn bpf_map_lookup_elem(fd: c_int, key: ?*const anyopaque, value: ?*anyopaque) c_int;
pub extern "c" fn bpf_map_update_elem(fd: c_int, key: ?*const anyopaque, value: ?*const anyopaque, flags: u64) c_int;

pub extern "c" fn bpf_object__open(path: [*c]const u8) ?*bpf_object;
pub extern "c" fn bpf_object__load(obj: ?*bpf_object) c_int;
pub extern "c" fn bpf_object__close(obj: ?*bpf_object) void;
pub extern "c" fn bpf_object__find_program_by_name(obj: ?*const bpf_object, name: [*c]const u8) ?*bpf_program;
pub extern "c" fn bpf_object__find_map_by_name(obj: ?*const bpf_object, name: [*c]const u8) ?*bpf_map;
pub extern "c" fn bpf_program__attach(prog: ?*const bpf_program) ?*bpf_link;
pub extern "c" fn bpf_map__fd(map: ?*const bpf_map) c_int;

pub extern "c" fn ring_buffer__new(map_fd: c_int, sample_cb: ring_buffer_sample_fn, ctx: ?*anyopaque, opts: ?*const ring_buffer_opts) ?*ring_buffer;
pub extern "c" fn ring_buffer__poll(rb: ?*ring_buffer, timeout_ms: c_int) c_int;
pub extern "c" fn ring_buffer__free(rb: ?*ring_buffer) void;
