//! What zcomp needs of the system for a client's buffers: look at a descriptor, map it
//! read-only, let go. The process implements it with system calls, the tests with a fake.

const zwp = @import("zwp");
pub const Fd = zwp.Fd;

pub const page_size = 4096;

pub const MemfdInfo = struct {
    size: u64,
    /// F_GET_SEALS has F_SEAL_SHRINK. Only then does `size` stay a lower bound.
    shrink_sealed: bool,
};

pub const Mapping = []align(page_size) const u8;

pub const Platform = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The seals are read before the size. NotMemfd: a descriptor that has no seals.
        inspect: *const fn (*anyopaque, Fd) error{NotMemfd}!MemfdInfo,
        /// Map `len` bytes at `offset` (both whole pages) shared and read-only.
        map: *const fn (*anyopaque, Fd, offset: u64, len: usize) error{MapFailed}!Mapping,
        unmap: *const fn (*anyopaque, Mapping) void,
        close: *const fn (*anyopaque, Fd) void,
    };

    pub fn inspect(p: Platform, fd: Fd) error{NotMemfd}!MemfdInfo {
        return p.vtable.inspect(p.ptr, fd);
    }
    pub fn map(p: Platform, fd: Fd, offset: u64, len: usize) error{MapFailed}!Mapping {
        return p.vtable.map(p.ptr, fd, offset, len);
    }
    pub fn unmap(p: Platform, m: Mapping) void {
        p.vtable.unmap(p.ptr, m);
    }
    pub fn close(p: Platform, fd: Fd) void {
        p.vtable.close(p.ptr, fd);
    }
};
