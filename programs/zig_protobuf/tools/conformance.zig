//! The program that protobuf's conformance runner talks to: length-prefixed ConformanceRequests
//! on standard input, ConformanceResponses on standard output.

const std = @import("std");
const pb = @import("protobuf");
const protos = @import("conformance-protos");

const c = protos.@"conformance/conformance.proto";
const p2 = protos.@"google/protobuf/test_messages_proto2.proto";
const p3 = protos.@"google/protobuf/test_messages_proto3.proto";
const e2 = protos.@"editions/golden/test_messages_proto2_editions.proto";
const e3 = protos.@"editions/golden/test_messages_proto3_editions.proto";
const e23 = protos.@"conformance/test_protos/test_messages_edition2023.proto";

const types = .{ p2.TestAllTypesProto2, p3.TestAllTypesProto3, e2.TestAllTypesProto2, e3.TestAllTypesProto3, e23.TestAllTypesEdition2023 };

const registry: pb.json.Registry = .{
    .messages = &.{
        pb.json.message(p2.TestAllTypesProto2),       pb.json.message(p3.TestAllTypesProto3),
        pb.json.message(e2.TestAllTypesProto2),       pb.json.message(e3.TestAllTypesProto3),
        pb.json.message(e23.TestAllTypesEdition2023),
    },
    .extensions = &.{
        pb.json.extension(p2.extension_int32),  pb.json.extension(p2.extension_string), pb.json.extension(p2.extension_bytes),
        pb.json.extension(e2.extension_int32),  pb.json.extension(e2.extension_string), pb.json.extension(e2.extension_bytes),
        pb.json.extension(e23.extension_int32),
    },
};

const known = [_]pb.KnownExtension{
    p2.extension_string.known, e2.extension_string.known, e23.extension_string.known,
};

fn answer(comptime T: type, arena: std.mem.Allocator, r: *const c.ConformanceRequest) !c.ConformanceResponse {
    const input = r.payload orelse return .{ .result = .{ .runtime_error = "no payload" } };
    const msg = switch (input) {
        .protobuf_payload => |b| pb.decode(T, arena, b, .{ .extensions = &known }) catch |err| return .{ .result = .{ .parse_error = @errorName(err) } },
        .json_payload => |s| pb.json.decode(T, arena, s, .{
            .registry = registry,
            .ignore_unknown = r.test_category == .JSON_IGNORE_UNKNOWN_PARSING_TEST,
        }) catch |err| return .{ .result = .{ .parse_error = @errorName(err) } },
        .jspb_payload => return .{ .result = .{ .skipped = "JSPB is not supported" } },
        .text_payload => return .{ .result = .{ .skipped = "the text format is not supported" } },
    };
    return switch (r.requested_output_format) {
        .PROTOBUF => .{ .result = .{ .protobuf_payload = pb.encodeAlloc(arena, msg) catch |err| return .{ .result = .{ .serialize_error = @errorName(err) } } } },
        .JSON => .{ .result = .{ .json_payload = pb.json.encodeAlloc(arena, msg, .{ .registry = registry }) catch |err| return .{ .result = .{ .serialize_error = @errorName(err) } } } },
        else => .{ .result = .{ .skipped = "the output format is not supported" } },
    };
}

pub fn main(init: std.process.Init) !void {
    var in_buf: [65536]u8 = undefined;
    var out_buf: [65536]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(init.io, &in_buf);
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    while (true) {
        _ = arena_state.reset(.free_all);
        const arena = arena_state.allocator();
        const len = in.interface.takeInt(u32, .little) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        const bytes = try in.interface.readAlloc(arena, len);
        const r = try pb.decode(c.ConformanceRequest, arena, bytes, .{});
        var response: c.ConformanceResponse = .{ .result = .{ .skipped = "the message type is not supported" } };
        if (std.mem.eql(u8, r.message_type, "conformance.FailureSet")) {
            response = .{ .result = .{ .protobuf_payload = "" } };
        } else inline for (types) |T| if (std.mem.eql(u8, r.message_type, T._pb.name)) {
            response = try answer(T, arena, &r);
        };
        const reply = try pb.encodeAlloc(arena, response);
        try out.interface.writeInt(u32, @intCast(reply.len), .little);
        try out.interface.writeAll(reply);
        try out.interface.flush();
    }
}
