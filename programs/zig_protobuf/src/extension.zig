//! Extensions (proto2). A decoded message keeps them among its unknown fields; the generated
//! constant for an extension reads and writes them there.

const std = @import("std");
const binary = @import("binary.zig");
const builder = @import("builder.zig");
const schema = @import("schema.zig");
const wire = @import("wire.zig");
const Allocator = std.mem.Allocator;

/// `V` is the type of the member the field would be: `?i32`, `[]const Foo`, `?*const Foo`.
/// `f.name` must be "value".
pub fn Extension(comptime Extendee: type, comptime V: type, comptime full_name: []const u8, comptime f: schema.Field) type {
    return struct {
        pub const extendee = Extendee;
        pub const name = full_name;
        pub const field = f;

        /// A message with this one field: `_unknown` of the extendee is read as such.
        pub const Holder = struct {
            value: V = if (f.card == .repeated) &.{} else null,
            _unknown: []const u8 = "",

            pub const _pb: schema.Message = .{ .name = full_name, .fields = &.{f} };
        };

        /// For `DecodeOptions.extensions`.
        pub const known: binary.KnownExtension = .{ .extendee = Extendee._pb.name, .number = f.number, .check = check };

        fn check(mem: *builder.Builder, bytes: []const u8, options: binary.DecodeOptions) binary.DecodeError!void {
            // The fields of a message may come in parts, so a part need not be complete.
            var o = options;
            o.check_required = false;
            _ = try binary.decodeFrom(Holder, mem, bytes, o);
        }

        /// Null (or empty) when it is not there.
        pub fn get(arena: Allocator, msg: *const Extendee, options: binary.DecodeOptions) binary.DecodeError!V {
            var o = options;
            o.keep_unknown = false;
            return (try binary.decode(Holder, arena, msg._unknown, o)).value;
        }

        /// Takes the place of what was there. Null (or empty) removes it.
        pub fn set(arena: Allocator, msg: *Extendee, value: V) (binary.EncodeError || Allocator.Error)!void {
            const rest = try without(arena, msg._unknown);
            const holder: Holder = .{ .value = value, ._unknown = rest };
            msg._unknown = try binary.encodeAlloc(arena, holder);
        }

        fn without(arena: Allocator, unknown: []const u8) (binary.EncodeError || Allocator.Error)![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            var in: wire.Cursor = .{ .buf = unknown };
            while (!in.atEnd()) {
                const start = in.pos;
                const tag = in.tag() catch return error.InvalidUnknown;
                in.skip(tag, 100) catch return error.InvalidUnknown;
                if (tag.number != f.number) try out.appendSlice(arena, unknown[start..in.pos]);
            }
            return out.items;
        }
    };
}
