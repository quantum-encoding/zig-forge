//! Compiled for freestanding targets only, to prove the core needs no operating system:
//! every public function is referenced, so an OS call anywhere fails the build.

const core = @import("core.zig");

fn touch(comptime T: type) void {
    inline for (comptime @import("std").meta.declarations(T)) |name| {
        const D = @TypeOf(@field(T, name));
        if (D == type) {
            const Inner = @field(T, name);
            switch (@typeInfo(Inner)) {
                .@"struct", .@"union", .@"enum" => touch(Inner),
                else => {},
            }
        } else if (@typeInfo(D) == .@"fn" and !@typeInfo(D).@"fn".is_generic) {
            _ = &@field(T, name);
        }
    }
}

export fn zedit_core_check() void {
    @setEvalBranchQuota(100_000);
    comptime touch(core);
}
