//! Metal through the Objective-C runtime: enough to compile shaders, run compute passes and
//! give a window its frame. Metal's shaders are written in Metal's own language; everything on
//! this side of them is Zig.

const std = @import("std");
const builtin = @import("builtin");
const objc = @import("objc.zig");
const Id = objc.Id;
const msg = objc.msg;

extern "c" fn MTLCreateSystemDefaultDevice() ?Id;

/// BGRA8Unorm: byte for byte zraster's ARGB pixel.
pub const pixel_format: usize = 80;
pub const rgba16_float: usize = 115;
pub const r32_float: usize = 55;

pub const Size = extern struct { w: usize, h: usize, d: usize = 1 };
const Region = extern struct { x: usize = 0, y: usize = 0, z: usize = 0, size: Size };

pub const Device = struct {
    device: Id,
    queue: Id,

    pub fn init() error{NoGpu}!Device {
        if (builtin.os.tag != .macos) return error.NoGpu;
        const d = MTLCreateSystemDefaultDevice() orelse return error.NoGpu;
        const q = msg(?Id, d, "newCommandQueue", .{}) orelse return error.NoGpu;
        return .{ .device = d, .queue = q };
    }

    pub fn deinit(d: Device) void {
        objc.release(d.queue);
        objc.release(d.device);
    }

    pub fn name(d: Device) []const u8 {
        return objc.utf8Of(msg(Id, d.device, "name", .{}));
    }

    /// Compile Metal source. A compile error is printed and returned.
    pub fn library(d: Device, source: []const u8) error{ShaderError}!Id {
        const pool = objc.Pool.begin();
        defer pool.end();
        var err: ?Id = null;
        const none: ?Id = null;
        return msg(?Id, d.device, "newLibraryWithSource:options:error:", .{ objc.string(source), none, &err }) orelse {
            if (err) |e| std.debug.print("{s}\n", .{objc.utf8Of(msg(Id, e, "localizedDescription", .{}))});
            return error.ShaderError;
        };
    }

    pub fn kernel(d: Device, lib: Id, function: []const u8) error{ShaderError}!Kernel {
        const pool = objc.Pool.begin();
        defer pool.end();
        const f = msg(?Id, lib, "newFunctionWithName:", .{objc.string(function)}) orelse return error.ShaderError;
        defer objc.release(f);
        var err: ?Id = null;
        const p = msg(?Id, d.device, "newComputePipelineStateWithFunction:error:", .{ f, &err }) orelse {
            if (err) |e| std.debug.print("{s}\n", .{objc.utf8Of(msg(Id, e, "localizedDescription", .{}))});
            return error.ShaderError;
        };
        return .{ .pipeline = p };
    }

    /// Zeroed memory both the CPU and the GPU see.
    pub fn buffer(d: Device, comptime E: type, n: usize) error{OutOfMemory}!Buffer(E) {
        const shared: usize = 0;
        const b = msg(?Id, d.device, "newBufferWithLength:options:", .{ @max(n, 1) * @sizeOf(E), shared }) orelse return error.OutOfMemory;
        const p = msg([*]align(16) u8, b, "contents", .{});
        return .{ .id = b, .items = @as([*]E, @ptrCast(@alignCast(p)))[0..n] };
    }

    /// A 2D texture kernels can read and write. `shared` lets the CPU read it too.
    pub fn texture(d: Device, format: usize, w: usize, h: usize, shared: bool) error{OutOfMemory}!Id {
        return d.make(format, w, h, 1 | 2, shared);
    }

    /// A picture in memory in place of the window's: render passes can draw into it as well, which
    /// Metal wants to be told, and the CPU can read it.
    pub fn target(d: Device, format: usize, w: usize, h: usize) error{OutOfMemory}!Id {
        return d.make(format, w, h, 1 | 2 | 4, true);
    }

    fn make(d: Device, format: usize, w: usize, h: usize, usage: usize, shared: bool) error{OutOfMemory}!Id {
        const pool = objc.Pool.begin();
        defer pool.end();
        const mip: objc.Bool = 0;
        const desc = msg(Id, objc.class("MTLTextureDescriptor"), "texture2DDescriptorWithPixelFormat:width:height:mipmapped:", .{ format, w, h, mip });
        const storage: usize = if (shared) 0 else 2;
        msg(void, desc, "setUsage:", .{usage});
        msg(void, desc, "setStorageMode:", .{storage});
        return msg(?Id, d.device, "newTextureWithDescriptor:", .{desc}) orelse error.OutOfMemory;
    }

    /// Autoreleased: use it inside a pool.
    pub fn commands(d: Device) Commands {
        return .{ .buffer = msg(Id, d.queue, "commandBuffer", .{}) };
    }
};

pub fn Buffer(comptime E: type) type {
    return struct {
        id: Id,
        items: []E,
        pub fn deinit(b: @This()) void {
            objc.release(b.id);
        }
    };
}

pub const Kernel = struct {
    pipeline: Id,
    pub fn deinit(k: Kernel) void {
        objc.release(k.pipeline);
    }
};

/// One command buffer. Kernels run in order; each sees what the one before it wrote.
pub const Commands = struct {
    buffer: Id,

    /// Run `k` once for each point of `grid`. `resources` is a tuple: an `Id` from
    /// `Device.texture` takes the next texture slot, a `Buffer` the next buffer slot, and any
    /// other value is copied into the next buffer slot as constant data.
    pub fn dispatch(c: Commands, k: Kernel, grid: Size, resources: anytype) void {
        const e = msg(Id, c.buffer, "computeCommandEncoder", .{});
        msg(void, e, "setComputePipelineState:", .{k.pipeline});
        var tex: usize = 0;
        var buf: usize = 0;
        inline for (resources) |r| {
            const R = @TypeOf(r);
            if (R == Id) {
                msg(void, e, "setTexture:atIndex:", .{ r, tex });
                tex += 1;
            } else if (@typeInfo(R) == .@"struct" and @hasField(R, "id") and @hasField(R, "items")) {
                const zero: usize = 0;
                msg(void, e, "setBuffer:offset:atIndex:", .{ r.id, zero, buf });
                buf += 1;
            } else {
                const p: *const anyopaque = @ptrCast(&r);
                const n: usize = @sizeOf(R);
                msg(void, e, "setBytes:length:atIndex:", .{ p, n, buf });
                buf += 1;
            }
        }
        const width = msg(usize, k.pipeline, "threadExecutionWidth", .{});
        const max = msg(usize, k.pipeline, "maxTotalThreadsPerThreadgroup", .{});
        const group: Size = if (grid.h == 1) .{ .w = @min(max, 256), .h = 1 } else .{ .w = width, .h = @max(1, @min(8, max / width)) };
        msg(void, e, "dispatchThreads:threadsPerThreadgroup:", .{ grid, group });
        msg(void, e, "endEncoding", .{});
    }

    pub fn commit(c: Commands) void {
        msg(void, c.buffer, "commit", .{});
    }

    pub fn wait(c: Commands) error{GpuFailed}!void {
        msg(void, c.buffer, "waitUntilCompleted", .{});
        const completed: usize = 4;
        if (msg(usize, c.buffer, "status", .{}) != completed) {
            if (msg(?Id, c.buffer, "error", .{})) |e| std.debug.print("{s}\n", .{objc.utf8Of(msg(Id, e, "localizedDescription", .{}))});
            return error.GpuFailed;
        }
    }

    /// Seconds the GPU spent on it, after `wait`.
    pub fn gpuSeconds(c: Commands) f64 {
        return msg(f64, c.buffer, "GPUEndTime", .{}) - msg(f64, c.buffer, "GPUStartTime", .{});
    }
};

/// What a `.metal` window's frame offers: encode into `commands`, leave the picture in
/// `texture`. The window commits and shows it.
pub const Target = struct {
    device: Device,
    commands: Commands,
    texture: Id,
    width: u32,
    height: u32,
};

/// Copy a shared BGRA texture's pixels out.
pub fn readPixels(texture: Id, out: []u32, w: usize, h: usize) void {
    std.debug.assert(out.len >= w * h);
    const mip: usize = 0;
    msg(void, texture, "getBytes:bytesPerRow:fromRegion:mipmapLevel:", .{ @as(*anyopaque, @ptrCast(out.ptr)), w * 4, Region{ .size = .{ .w = w, .h = h } }, mip });
}

test "a kernel doubles a buffer" {
    const d = Device.init() catch return error.SkipZigTest;
    defer d.deinit();
    const pool = objc.Pool.begin();
    defer pool.end();
    const lib = try d.library(
        \\#include <metal_stdlib>
        \\using namespace metal;
        \\kernel void go(device uint *v [[buffer(0)]], constant uint &k [[buffer(1)]], uint i [[thread_position_in_grid]]) { v[i] *= k; }
    );
    defer objc.release(lib);
    const k = try d.kernel(lib, "go");
    defer k.deinit();
    const b = try d.buffer(u32, 1000);
    defer b.deinit();
    for (b.items, 0..) |*v, i| v.* = @intCast(i);
    const c = d.commands();
    c.dispatch(k, .{ .w = 1000, .h = 1 }, .{ b, @as(u32, 2) });
    c.commit();
    try c.wait();
    for (b.items, 0..) |v, i| try std.testing.expectEqual(@as(u32, @intCast(i * 2)), v);
}
