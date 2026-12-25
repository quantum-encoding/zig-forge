//! Compiled for targets without an operating system: the runtime with a generated message.

const std = @import("std");
const pb = @import("protobuf");
const Main = @import("protos").@"three.proto".Main;

export fn use(input: [*]const u8, input_len: usize, memory: [*]u8, memory_len: usize, out: [*]u8, out_len: usize) usize {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    const gpa = fixed.allocator();
    const a = pb.decode(Main, gpa, input[0..input_len], .{}) catch return 0;
    const b = pb.json.decode(Main, gpa, input[0..input_len], .{}) catch a;
    var w: std.Io.Writer = .fixed(out[0..out_len]);
    pb.json.encode(gpa, b, &w, .{}) catch return 0;
    return (pb.encode(a, out[0..out_len]) catch return 0).len;
}
