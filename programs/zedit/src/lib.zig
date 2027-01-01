//! zedit for other programs: the core, the system's files behind it, and the pretend ones its
//! tests use. What a program does not use is not compiled.

pub const core = @import("core.zig");
pub const os = @import("os.zig");
pub const memfs = @import("memfs.zig");
