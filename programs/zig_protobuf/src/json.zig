//! The JSON mapping of proto3, which proto2 messages use too. Text is parsed straight into the
//! message, without a tree in between.

const std = @import("std");
const binary = @import("binary.zig");
const builder = @import("builder.zig");
const schema = @import("schema.zig");
const time = @import("time.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Field = schema.Field;

/// What generated code cannot know by itself: the messages that may be inside an `Any`, and
/// the extensions to give by name. The types of `protobuf.google` need no entry.
pub const Registry = struct {
    messages: []const AnyMessage = &.{},
    extensions: []const AnyExtension = &.{},
};

pub const EncodeOptions = struct {
    registry: Registry = .{},
    /// Also write fields that have no presence and are zero, and empty lists and maps.
    emit_defaults: bool = false,
    /// `field_name` as in the .proto instead of `fieldName`.
    proto_names: bool = false,
    enum_numbers: bool = false,
    /// For the content of `Any` and for extensions, which are decoded on the way.
    max_memory: usize = 64 << 20,
};

pub const EncodeError = binary.DecodeError || Writer.Error || error{
    /// An `Any` of a type that is not in the registry.
    UnknownType,
    /// A value that JSON has no form for: a Timestamp or Duration out of range, a FieldMask
    /// path that would not come back, a Value that is not set or not finite.
    InvalidValue,
};

pub const DecodeOptions = struct {
    registry: Registry = .{},
    /// Skip fields and names of enum values that are not in the schema.
    ignore_unknown: bool = false,
    max_depth: u16 = 100,
    max_memory: usize = 64 << 20,
    check_required: bool = true,
};

pub const DecodeError = builder.Error || builder.FinishError || error{
    /// Not JSON.
    Syntax,
    /// JSON, but not a value of the field it is for.
    InvalidValue,
    /// A field or an extension that the schema or the registry does not have.
    UnknownField,
    /// The type of an `Any` is not in the registry.
    UnknownType,
    /// Two fields of one oneof, or one field twice.
    DuplicateField,
    TooDeep,
};

/// Writes `msg` to `w`. `gpa` is used only for `Any` and extensions, and all of it is freed.
pub fn encode(gpa: Allocator, msg: anytype, w: *Writer, options: EncodeOptions) EncodeError!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var mem: builder.Builder = .{ .arena = arena.allocator(), .left = options.max_memory };
    var e: Encoder = .{ .w = w, .options = options, .mem = &mem };
    try e.message(@TypeOf(msg), &msg);
}

pub fn encodeAlloc(gpa: Allocator, msg: anytype, options: EncodeOptions) EncodeError![]u8 {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    encode(gpa, msg, &out.writer, options) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
    return out.toOwnedSlice();
}

/// `text` is all of one JSON value. As with the binary format, `arena` should be an arena.
pub fn decode(comptime T: type, arena: Allocator, text: []const u8, options: DecodeOptions) DecodeError!T {
    var mem: builder.Builder = .{ .arena = arena, .left = options.max_memory };
    var p: Parser = .{ .text = text, .options = options, .mem = &mem };
    var msg: T = .{};
    try p.message(T, &msg);
    p.blank();
    if (p.pos != text.len) return error.Syntax;
    try builder.finish(T, &msg, .{ .check_required = options.check_required, .reject_duplicates = true });
    return msg;
}

pub const AnyMessage = struct {
    name: []const u8,
    write: *const fn (e: *Encoder, bytes: []const u8) EncodeError!void,
    read: *const fn (p: *Parser) DecodeError![]const u8,
};

pub const AnyExtension = struct {
    extendee: []const u8,
    name: []const u8,
    write: *const fn (e: *Encoder, unknown: []const u8, first: *bool) EncodeError!void,
    read: *const fn (p: *Parser) DecodeError![]const u8,
};

pub fn message(comptime T: type) AnyMessage {
    const S = struct {
        fn write(e: *Encoder, bytes: []const u8) EncodeError!void {
            const msg = try binary.decodeFrom(T, e.mem, bytes, .{ .strings = .borrow });
            if (comptime special(T) != .none) {
                try e.w.writeAll(",\"value\":");
                return e.message(T, &msg);
            }
            var first = false;
            try e.fields(T, &msg, &first);
        }

        fn read(p: *Parser) DecodeError![]const u8 {
            var msg: T = .{};
            if (comptime special(T) != .none) try p.valueMember(T, &msg) else try p.object(T, &msg, true);
            return p.toBinary(T, &msg);
        }
    };
    return .{ .name = T._pb.name, .write = S.write, .read = S.read };
}

/// `X` is a constant that `zprotoc` made for an `extend`.
pub fn extension(comptime X: type) AnyExtension {
    const f = X.Holder._pb.fields[0];
    const S = struct {
        fn write(e: *Encoder, unknown: []const u8, first: *bool) EncodeError!void {
            const holder = try binary.decodeFrom(X.Holder, e.mem, unknown, .{ .strings = .borrow, .keep_unknown = false });
            if (f.card == .repeated) {
                if (holder.value.len == 0) return;
            } else if (holder.value == null) return;
            try e.comma(first);
            try e.w.writeAll("\"[" ++ X.name ++ "]\":");
            try e.member(X.Holder, f, &holder);
        }

        fn read(p: *Parser) DecodeError![]const u8 {
            var holder: X.Holder = .{};
            try p.member(X.Holder, f, &holder);
            return p.toBinary(X.Holder, &holder);
        }
    };
    return .{ .extendee = X.extendee._pb.name, .name = X.name, .write = S.write, .read = S.read };
}

const Special = enum { none, any, timestamp, duration, field_mask, @"struct", value, list, wrapper };

/// Messages with a JSON form of their own.
fn special(comptime T: type) Special {
    const name = T._pb.name;
    const prefix = "google.protobuf.";
    if (!std.mem.startsWith(u8, name, prefix)) return .none;
    const table = .{
        .{ "Any", .any },             .{ "Timestamp", .timestamp }, .{ "Duration", .duration },   .{ "FieldMask", .field_mask },
        .{ "Struct", .@"struct" },    .{ "Value", .value },         .{ "ListValue", .list },      .{ "DoubleValue", .wrapper },
        .{ "FloatValue", .wrapper },  .{ "Int64Value", .wrapper },  .{ "UInt64Value", .wrapper }, .{ "Int32Value", .wrapper },
        .{ "UInt32Value", .wrapper }, .{ "BoolValue", .wrapper },   .{ "StringValue", .wrapper }, .{ "BytesValue", .wrapper },
    };
    @setEvalBranchQuota(10_000);
    for (table) |row| if (std.mem.eql(u8, name[prefix.len..], row[0])) return row[1];
    return .none;
}

fn isNullValue(comptime E: type) bool {
    return @typeInfo(E) == .@"enum" and std.mem.eql(u8, E._pb.name, "google.protobuf.NullValue");
}

const google = @import("runtime.zig").google;

/// Found without being registered.
const own = [_]AnyMessage{
    message(google.any.Any),              message(google.timestamp.Timestamp),  message(google.duration.Duration),
    message(google.field_mask.FieldMask), message(google.@"struct".Struct),     message(google.@"struct".Value),
    message(google.@"struct".ListValue),  message(google.empty.Empty),          message(google.wrappers.DoubleValue),
    message(google.wrappers.FloatValue),  message(google.wrappers.Int64Value),  message(google.wrappers.UInt64Value),
    message(google.wrappers.Int32Value),  message(google.wrappers.UInt32Value), message(google.wrappers.BoolValue),
    message(google.wrappers.StringValue), message(google.wrappers.BytesValue),
};

fn findType(registry: Registry, url: []const u8) ?*const AnyMessage {
    const slash = std.mem.lastIndexOfScalar(u8, url, '/') orelse return null;
    const name = url[slash + 1 ..];
    for (&own) |*m| if (std.mem.eql(u8, m.name, name)) return m;
    for (registry.messages) |*m| if (std.mem.eql(u8, m.name, name)) return m;
    return null;
}

// ---- writing ----

pub const Encoder = struct {
    w: *Writer,
    options: EncodeOptions,
    mem: *builder.Builder,
    depth: usize = 0,

    fn comma(e: *Encoder, first: *bool) EncodeError!void {
        if (!first.*) try e.w.writeByte(',');
        first.* = false;
    }

    fn string(e: *Encoder, s: []const u8) EncodeError!void {
        if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
        try e.w.writeByte('"');
        var done: usize = 0;
        for (s, 0..) |c, i| {
            if (c >= 0x20 and c != '"' and c != '\\') continue;
            try e.w.writeAll(s[done..i]);
            done = i + 1;
            switch (c) {
                '"' => try e.w.writeAll("\\\""),
                '\\' => try e.w.writeAll("\\\\"),
                '\n' => try e.w.writeAll("\\n"),
                '\r' => try e.w.writeAll("\\r"),
                '\t' => try e.w.writeAll("\\t"),
                else => try e.w.print("\\u{x:0>4}", .{c}),
            }
        }
        try e.w.writeAll(s[done..]);
        try e.w.writeByte('"');
    }

    fn message(e: *Encoder, comptime T: type, msg: *const T) EncodeError!void {
        if (e.depth >= 100) return error.TooDeep;
        e.depth += 1;
        defer e.depth -= 1;
        switch (comptime special(T)) {
            .none => {
                try e.w.writeByte('{');
                var first = true;
                try e.fields(T, msg, &first);
                try e.w.writeByte('}');
            },
            .any => {
                if (msg.type_url.len == 0) {
                    if (msg.value.len > 0) return error.InvalidValue;
                    return e.w.writeAll("{}");
                }
                const m = findType(e.options.registry, msg.type_url) orelse return error.UnknownType;
                try e.w.writeAll("{\"@type\":");
                try e.string(msg.type_url);
                try m.write(e, msg.value);
                try e.w.writeByte('}');
            },
            .timestamp => {
                var buf: [40]u8 = undefined;
                try e.w.print("\"{s}\"", .{time.printTimestamp(&buf, msg.seconds, msg.nanos) orelse return error.InvalidValue});
            },
            .duration => {
                var buf: [40]u8 = undefined;
                try e.w.print("\"{s}\"", .{time.printDuration(&buf, msg.seconds, msg.nanos) orelse return error.InvalidValue});
            },
            .field_mask => {
                try e.w.writeByte('"');
                for (msg.paths, 0..) |path, i| {
                    if (i > 0) try e.w.writeByte(',');
                    var up = false;
                    for (path) |c| {
                        switch (c) {
                            '_' => if (up) return error.InvalidValue,
                            'a'...'z' => try e.w.writeByte(if (up) c - 32 else c),
                            '0'...'9', '.' => if (up) return error.InvalidValue else try e.w.writeByte(c),
                            else => return error.InvalidValue,
                        }
                        up = c == '_';
                    }
                    if (up) return error.InvalidValue;
                }
                try e.w.writeByte('"');
            },
            .@"struct" => try e.member(T, T._pb.fields[0], msg),
            .list => try e.member(T, T._pb.fields[0], msg),
            .value => switch (msg.kind orelse return error.InvalidValue) {
                .null_value => try e.w.writeAll("null"),
                .number_value => |v| {
                    if (!std.math.isFinite(v)) return error.InvalidValue;
                    try e.scalar(f64, .double, v);
                },
                .string_value => |v| try e.string(v),
                .bool_value => |v| try e.w.writeAll(if (v) "true" else "false"),
                .struct_value => |v| try e.message(@TypeOf(v.*), v),
                .list_value => |v| try e.message(@TypeOf(v.*), v),
            },
            .wrapper => try e.scalar(@TypeOf(msg.value), T._pb.fields[0].kind, msg.value),
        }
    }

    fn fields(e: *Encoder, comptime T: type, msg: *const T, first: *bool) EncodeError!void {
        inline for (T._pb.fields) |f| try e.named(T, f, msg, first);
        if (msg._unknown.len > 0) for (e.options.registry.extensions) |*x| {
            if (std.mem.eql(u8, x.extendee, T._pb.name)) try x.write(e, msg._unknown, first);
        };
    }

    noinline fn named(e: *Encoder, comptime T: type, comptime f: Field, msg: *const T, first: *bool) EncodeError!void {
        const present = if (f.oneof) |o|
            (if (@field(msg, o)) |u| u == @field(std.meta.Tag(@TypeOf(u)), f.name) else false)
        else switch (f.card) {
            .implicit => e.options.emit_defaults or binary.isSet(f.kind, @field(msg, f.name)),
            .explicit, .required => @field(msg, f.name) != null,
            .repeated => e.options.emit_defaults or @field(msg, f.name).len > 0,
            .map => e.options.emit_defaults or @field(msg, f.name).entries.len > 0,
        };
        if (!present) return;
        try e.comma(first);
        try e.string(if (e.options.proto_names) f.proto else f.json);
        try e.w.writeByte(':');
        try e.member(T, f, msg);
    }

    /// The value of a field that is there.
    fn member(e: *Encoder, comptime T: type, comptime f: Field, msg: *const T) EncodeError!void {
        const E = schema.Element(T, f);
        if (f.oneof) |o| return e.one(E, f.kind, @field(@field(msg, o).?, f.name));
        const slot = &@field(msg, f.name);
        switch (f.card) {
            .implicit => try e.one(E, f.kind, slot.*),
            .explicit, .required => try e.one(E, f.kind, slot.*.?),
            .repeated => {
                try e.w.writeByte('[');
                for (slot.*, 0..) |*v, i| {
                    if (i > 0) try e.w.writeByte(',');
                    try e.one(E, f.kind, if (comptime f.kind.isMessage()) v else v.*);
                }
                try e.w.writeByte(']');
            },
            .map => {
                const Key = @TypeOf(slot.*).Key;
                try e.w.writeByte('{');
                for (slot.entries, 0..) |*x, i| {
                    if (i > 0) try e.w.writeByte(',');
                    switch (Key) {
                        []const u8 => try e.string(x.key),
                        bool => try e.w.writeAll(if (x.key) "\"true\"" else "\"false\""),
                        else => try e.w.print("\"{d}\"", .{x.key}),
                    }
                    try e.w.writeByte(':');
                    try e.one(E, f.kind, if (comptime f.kind.isMessage()) &x.value else x.value);
                }
                try e.w.writeByte('}');
            },
        }
    }

    fn one(e: *Encoder, comptime E: type, comptime kind: schema.Kind, v: anytype) EncodeError!void {
        if (comptime kind.isMessage()) try e.message(E, v) else try e.scalar(E, kind, v);
    }

    fn scalar(e: *Encoder, comptime E: type, comptime kind: schema.Kind, v: E) EncodeError!void {
        switch (kind) {
            .double, .float => {
                if (std.math.isNan(v)) return e.w.writeAll("\"NaN\"");
                if (std.math.isInf(v)) return e.w.writeAll(if (v > 0) "\"Infinity\"" else "\"-Infinity\"");
                const size = @abs(v);
                if (size != 0 and (size < 1e-5 or size >= 1e16)) try e.w.print("{e}", .{v}) else try e.w.print("{d}", .{v});
            },
            .int64, .uint64, .fixed64, .sfixed64, .sint64 => try e.w.print("\"{d}\"", .{v}),
            .int32, .uint32, .fixed32, .sfixed32, .sint32 => try e.w.print("{d}", .{v}),
            .bool => try e.w.writeAll(if (v) "true" else "false"),
            .string => try e.string(v),
            .bytes => {
                try e.w.writeByte('"');
                try std.base64.standard.Encoder.encodeWriter(e.w, v);
                try e.w.writeByte('"');
            },
            .@"enum" => {
                if (comptime isNullValue(E)) return e.w.writeAll("null");
                const n = @intFromEnum(v);
                if (!e.options.enum_numbers) if (schema.enumName(E, n)) |name| return e.string(name);
                try e.w.print("{d}", .{n});
            },
            .message, .group => comptime unreachable,
        }
    }
};

// ---- reading ----

pub const Parser = struct {
    text: []const u8,
    pos: usize = 0,
    options: DecodeOptions,
    mem: *builder.Builder,
    depth: u16 = 0,

    fn blank(p: *Parser) void {
        while (p.pos < p.text.len) : (p.pos += 1) switch (p.text[p.pos]) {
            ' ', '\t', '\n', '\r' => {},
            else => return,
        };
    }

    /// The next octet that is not blank, not taken; 0 at the end.
    fn peek(p: *Parser) u8 {
        p.blank();
        return if (p.pos < p.text.len) p.text[p.pos] else 0;
    }

    fn accept(p: *Parser, c: u8) bool {
        if (p.peek() != c) return false;
        p.pos += 1;
        return true;
    }

    fn expect(p: *Parser, c: u8) DecodeError!void {
        if (!p.accept(c)) return error.Syntax;
    }

    fn word(p: *Parser, w: []const u8) bool {
        p.blank();
        if (!std.mem.startsWith(u8, p.text[p.pos..], w)) return false;
        const end = p.pos + w.len;
        if (end < p.text.len and std.ascii.isAlphanumeric(p.text[end])) return false;
        p.pos = end;
        return true;
    }

    fn enter(p: *Parser) DecodeError!void {
        if (p.depth >= p.options.max_depth) return error.TooDeep;
        p.depth += 1;
    }

    /// Between members: true when another one follows.
    fn more(p: *Parser, close: u8) DecodeError!bool {
        if (p.accept(',')) return true;
        try p.expect(close);
        return false;
    }

    /// A string between its quotes, not looked at any further but for escapes.
    const Raw = struct {
        text: []const u8,
        escapes: bool,

        /// Whether the string is `name`. No escape is longer than 6 for one.
        fn is(r: Raw, comptime name: []const u8) DecodeError!bool {
            if (!r.escapes) return std.mem.eql(u8, r.text, name);
            var buf: [6 * name.len]u8 = undefined;
            const n = try unescape(r.text, if (r.text.len <= buf.len) &buf else null);
            return r.text.len <= buf.len and std.mem.eql(u8, buf[0..n], name);
        }
    };

    fn rawString(p: *Parser) DecodeError!Raw {
        if (p.peek() != '"') return if (p.pos < p.text.len) error.InvalidValue else error.Syntax;
        p.pos += 1;
        const start = p.pos;
        var escapes = false;
        while (true) {
            if (p.pos >= p.text.len) return error.Syntax;
            switch (p.text[p.pos]) {
                '"' => break,
                '\\' => {
                    escapes = true;
                    p.pos += 1;
                    if (p.pos >= p.text.len) return error.Syntax;
                },
                0...0x1f => return error.Syntax,
                else => {},
            }
            p.pos += 1;
        }
        const raw: Raw = .{ .text = p.text[start..p.pos], .escapes = escapes };
        p.pos += 1;
        if (!std.unicode.utf8ValidateSlice(raw.text)) return error.Syntax;
        return raw;
    }

    /// Points into the text unless there is an escape in it.
    fn string(p: *Parser) DecodeError![]const u8 {
        const raw = try p.rawString();
        if (!raw.escapes) return raw.text;
        const out = try p.mem.alloc(u8, raw.text.len);
        return out[0..try unescape(raw.text, out)];
    }

    /// The length of what `raw`, from `rawString`, stands for: never more than its own. Written
    /// to `out` if there is one; without, the escapes are only checked.
    fn unescape(raw: []const u8, out: ?[]u8) DecodeError!usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] != '\\') {
                if (out) |o| o[n] = raw[i];
                n += 1;
                i += 1;
                continue;
            }
            const c = raw[i + 1]; // a backslash is never the last octet, see `rawString`
            i += 2;
            if (c == 'u') {
                var v: u21 = try hex4(raw, &i);
                if (v >= 0xd800 and v < 0xdc00) {
                    if (!std.mem.startsWith(u8, raw[i..], "\\u")) return error.Syntax;
                    i += 2;
                    const low = try hex4(raw, &i);
                    if (low < 0xdc00 or low > 0xdfff) return error.Syntax;
                    v = 0x10000 + ((v - 0xd800) << 10) + (low - 0xdc00);
                }
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(v, &buf) catch return error.Syntax;
                if (out) |o| @memcpy(o[n..][0..len], buf[0..len]);
                n += len;
                continue;
            }
            const plain: u8 = switch (c) {
                '"', '\\', '/' => c,
                'b' => 8,
                'f' => 12,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => return error.Syntax,
            };
            if (out) |o| o[n] = plain;
            n += 1;
        }
        return n;
    }

    fn hex4(s: []const u8, i: *usize) DecodeError!u16 {
        if (s.len - i.* < 4) return error.Syntax;
        var v: u16 = 0;
        for (s[i.*..][0..4]) |c| v = v << 4 | (std.fmt.charToDigit(c, 16) catch return error.Syntax);
        i.* += 4;
        return v;
    }

    /// A number token as written.
    fn number(p: *Parser) DecodeError![]const u8 {
        p.blank();
        const n = numberLen(p.text[p.pos..]) orelse
            // Another kind of value, or a number written wrongly.
            return if (p.pos < p.text.len and p.text[p.pos] != '-' and !std.ascii.isDigit(p.text[p.pos])) error.InvalidValue else error.Syntax;
        const s = p.text[p.pos..][0..n];
        p.pos += n;
        if (p.pos < p.text.len) switch (p.text[p.pos]) {
            '0'...'9', 'a'...'z', 'A'...'Z', '.', '+', '-', '_' => return error.Syntax,
            else => {},
        };
        return s;
    }

    /// Past one value of any kind, which must be valid JSON.
    fn skip(p: *Parser) DecodeError!void {
        switch (p.peek()) {
            '{' => {
                try p.enter();
                defer p.depth -= 1;
                p.pos += 1;
                if (p.accept('}')) return;
                while (true) {
                    try p.skipString();
                    try p.expect(':');
                    try p.skip();
                    if (!try p.more('}')) return;
                }
            },
            '[' => {
                try p.enter();
                defer p.depth -= 1;
                p.pos += 1;
                if (p.accept(']')) return;
                while (true) {
                    try p.skip();
                    if (!try p.more(']')) return;
                }
            },
            '"' => try p.skipString(),
            else => if (!p.word("true") and !p.word("false") and !p.word("null")) {
                _ = p.number() catch return error.Syntax;
            },
        }
    }

    fn skipString(p: *Parser) DecodeError!void {
        if (p.peek() != '"') return error.Syntax;
        const raw = try p.rawString();
        if (raw.escapes) _ = try unescape(raw.text, null);
    }

    fn toBinary(p: *Parser, comptime T: type, msg: *T) DecodeError![]const u8 {
        try builder.finish(T, msg, .{ .check_required = p.options.check_required, .reject_duplicates = true });
        const n = binary.encodedLen(msg.*) catch |err| return refused(err);
        const buf = try p.mem.alloc(u8, n);
        return binary.encode(msg.*, buf) catch |err| return refused(err);
    }

    fn refused(err: anyerror) DecodeError {
        return switch (err) {
            error.TooDeep => error.TooDeep,
            error.MissingRequired => error.MissingRequired,
            else => error.InvalidValue,
        };
    }

    fn message(p: *Parser, comptime T: type, msg: *T) DecodeError!void {
        switch (comptime special(T)) {
            .none => try p.object(T, msg, false),
            .any => try p.any(T, msg),
            .timestamp => {
                const t = time.parseTimestamp(try p.string()) orelse return error.InvalidValue;
                msg.seconds = t.seconds;
                msg.nanos = t.nanos;
            },
            .duration => {
                const t = time.parseDuration(try p.string()) orelse return error.InvalidValue;
                msg.seconds = t.seconds;
                msg.nanos = t.nanos;
            },
            .field_mask => {
                const s = try p.string();
                if (s.len == 0) return;
                var paths = std.mem.splitScalar(u8, s, ',');
                while (paths.next()) |path| {
                    if (path.len == 0) return error.InvalidValue;
                    var extra: usize = 0;
                    for (path) |c| switch (c) {
                        'A'...'Z' => extra += 1,
                        'a'...'z', '0'...'9', '.' => {},
                        else => return error.InvalidValue,
                    };
                    const out = try p.mem.alloc(u8, path.len + extra);
                    var n: usize = 0;
                    for (path) |c| {
                        if (std.ascii.isUpper(c)) {
                            out[n] = '_';
                            n += 1;
                        }
                        out[n] = std.ascii.toLower(c);
                        n += 1;
                    }
                    try p.mem.append([]const u8, &msg.paths, out);
                }
            },
            .@"struct" => try p.nested(T, msg),
            .list => try p.nested(T, msg),
            .value => switch (p.peek()) {
                '"' => msg.kind = .{ .string_value = try p.mem.dupe(try p.string()) },
                '{' => {
                    const S = google.@"struct".Struct;
                    const s = try p.mem.create(S);
                    msg.kind = .{ .struct_value = s };
                    try p.message(S, s);
                },
                '[' => {
                    const L = google.@"struct".ListValue;
                    const l = try p.mem.create(L);
                    msg.kind = .{ .list_value = l };
                    try p.message(L, l);
                },
                else => msg.kind = if (p.word("null"))
                    .{ .null_value = .NULL_VALUE }
                else if (p.word("true"))
                    .{ .bool_value = true }
                else if (p.word("false"))
                    .{ .bool_value = false }
                else
                    .{ .number_value = try float(f64, try p.number()) },
            },
            .wrapper => msg.value = (try p.scalar(@TypeOf(msg.value), T._pb.fields[0].kind)).?,
        }
    }

    fn nested(p: *Parser, comptime T: type, msg: *T) DecodeError!void {
        try p.enter();
        defer p.depth -= 1;
        try p.member(T, T._pb.fields[0], msg);
    }

    /// `typed`: inside an Any, where "@type" has been read.
    fn object(p: *Parser, comptime T: type, msg: *T, typed: bool) DecodeError!void {
        const count = T._pb.fields.len;
        const names = comptime blk: {
            @setEvalBranchQuota(1_000_000);
            var n: usize = 0;
            var list: [2 * count]struct { []const u8, u16 } = undefined;
            for (T._pb.fields, 0..) |f, i| {
                list[n] = .{ f.json, i };
                n += 1;
            }
            // A JSON name wins over the original name of another field.
            for (T._pb.fields, 0..) |f, i| {
                for (list[0..n]) |x| {
                    if (std.mem.eql(u8, x[0], f.proto)) break;
                } else {
                    list[n] = .{ f.proto, i };
                    n += 1;
                }
            }
            break :blk std.StaticStringMap(u16).initComptime(list[0..n]);
        };
        try p.enter();
        defer p.depth -= 1;
        if (p.peek() != '{') return if (p.pos < p.text.len) error.InvalidValue else error.Syntax;
        p.pos += 1;
        if (p.accept('}')) return;
        var seen: [@max(count, 1)]bool = @splat(false);
        while (true) {
            if (p.peek() != '"') return error.Syntax;
            const name = try p.string();
            try p.expect(':');
            if (names.get(name)) |i| {
                if (seen[i]) return error.DuplicateField;
                seen[i] = true;
                if (count > 0) switch (i) {
                    inline 0...count - 1 => |c| {
                        const f = T._pb.fields[c];
                        try p.known(T, f, msg);
                    },
                    else => unreachable, // the map holds only indexes of fields
                };
            } else if (typed and std.mem.eql(u8, name, "@type")) {
                try p.skipString();
            } else if (name.len > 2 and name[0] == '[' and name[name.len - 1] == ']') {
                try p.extensionMember(T, msg, name[1 .. name.len - 1]);
            } else if (p.options.ignore_unknown) try p.skip() else return error.UnknownField;
            if (!try p.more('}')) return;
        }
    }

    fn extensionMember(p: *Parser, comptime T: type, msg: *T, name: []const u8) DecodeError!void {
        for (p.options.registry.extensions) |*x| {
            if (!std.mem.eql(u8, x.name, name) or !std.mem.eql(u8, x.extendee, T._pb.name)) continue;
            if (p.word("null")) return;
            const bytes = try x.read(p);
            @memcpy(try p.mem.extend(u8, &msg._unknown, bytes.len), bytes);
            return;
        }
        return if (p.options.ignore_unknown) p.skip() else error.UnknownField;
    }

    /// Null leaves a field as it is, except where null is a value.
    noinline fn known(p: *Parser, comptime T: type, comptime f: Field, msg: *T) DecodeError!void {
        const E = schema.Element(T, f);
        const null_is_value = comptime f.card != .repeated and f.card != .map and
            (if (f.kind.isMessage()) special(E) == .value else isNullValue(E));
        if (!null_is_value and p.word("null")) return;
        if (f.oneof) |o| if (@field(msg, o) != null) return error.DuplicateField;
        try p.member(T, f, msg);
    }

    fn member(p: *Parser, comptime T: type, comptime f: Field, msg: *T) DecodeError!void {
        const E = schema.Element(T, f);
        if (f.card == .map) return p.map(T, f, msg);
        if (f.card == .repeated) {
            const slot = &@field(msg, f.name);
            if (p.peek() != '[') return error.InvalidValue;
            p.pos += 1;
            if (p.accept(']')) return;
            while (true) {
                if (comptime f.kind.isMessage()) {
                    if (comptime special(E) != .value) if (p.word("null")) return error.InvalidValue;
                    const new = &(try p.mem.extend(E, slot, 1))[0];
                    new.* = .{};
                    try p.message(E, new);
                } else if (try p.scalar(E, f.kind)) |v| try p.mem.append(E, slot, v);
                if (!try p.more(']')) return;
            }
        }
        if (comptime f.kind.isMessage()) {
            const new = try p.mem.create(E);
            try p.message(E, new);
            if (f.oneof) |o| {
                const U = @typeInfo(@FieldType(T, o)).optional.child;
                @field(msg, o) = @unionInit(U, f.name, new);
            } else @field(msg, f.name) = new;
            return;
        }
        const v = try p.scalar(E, f.kind) orelse return;
        if (f.oneof) |o| {
            const U = @typeInfo(@FieldType(T, o)).optional.child;
            @field(msg, o) = @unionInit(U, f.name, v);
        } else @field(msg, f.name) = v;
    }

    fn map(p: *Parser, comptime T: type, comptime f: Field, msg: *T) DecodeError!void {
        const M = @FieldType(T, f.name);
        const slot = &@field(msg, f.name);
        if (p.peek() != '{') return error.InvalidValue;
        p.pos += 1;
        if (p.accept('}')) return;
        while (true) {
            if (p.peek() != '"') return error.Syntax;
            const name = try p.string();
            const key: M.Key = switch (M.Key) {
                []const u8 => try p.mem.dupe(name),
                bool => if (std.mem.eql(u8, name, "true")) true else if (std.mem.eql(u8, name, "false")) false else return error.InvalidValue,
                else => try integer(M.Key, name),
            };
            try p.expect(':');
            if (comptime f.kind.isMessage()) {
                if (comptime special(M.Value) != .value) if (p.word("null")) return error.InvalidValue;
                const new = &(try p.mem.extend(M.Entry, &slot.entries, 1))[0];
                new.* = .{ .key = key, .value = .{} };
                try p.message(M.Value, &new.value);
            } else if (try p.scalar(M.Value, f.kind)) |v| try p.mem.append(M.Entry, &slot.entries, .{ .key = key, .value = v });
            if (!try p.more('}')) return;
        }
    }

    /// Null: the name of an enum value that is not known, and is to be ignored.
    fn scalar(p: *Parser, comptime E: type, comptime kind: schema.Kind) DecodeError!?E {
        switch (kind) {
            .double, .float => {
                if (p.peek() != '"') return try float(E, try p.number());
                const s = try p.string();
                if (std.mem.eql(u8, s, "NaN")) return std.math.nan(E);
                if (std.mem.eql(u8, s, "Infinity")) return std.math.inf(E);
                if (std.mem.eql(u8, s, "-Infinity")) return -std.math.inf(E);
                if (numberLen(s) != s.len) return error.InvalidValue;
                return try float(E, s);
            },
            .bool => return if (p.word("true")) true else if (p.word("false")) false else error.InvalidValue,
            .string => return try p.mem.dupe(try p.string()),
            .bytes => return try p.base64(try p.string()),
            .@"enum" => {
                if (comptime isNullValue(E)) if (p.word("null")) return .NULL_VALUE;
                if (p.peek() == '"') {
                    const s = try p.string();
                    if (schema.enumNumber(E, s)) |n| return @enumFromInt(n);
                    return if (p.options.ignore_unknown) null else error.InvalidValue;
                }
                const n = try integer(i32, try p.number());
                if (E._pb.closed and !schema.enumHas(E, n)) return if (p.options.ignore_unknown) null else error.InvalidValue;
                return @enumFromInt(n);
            },
            .message, .group => comptime unreachable,
            else => return try integer(E, if (p.peek() == '"') try p.string() else try p.number()),
        }
    }

    /// Either alphabet, with or without padding.
    fn base64(p: *Parser, s: []const u8) DecodeError![]const u8 {
        const body = std.mem.trimEnd(u8, s, "=");
        const padding = s.len - body.len;
        if (body.len % 4 == 1 or (padding > 0 and (padding > 2 or s.len % 4 != 0))) return error.InvalidValue;
        const out = try p.mem.alloc(u8, body.len / 4 * 3 + (body.len % 4 * 3) / 4);
        var bits: u32 = 0;
        var have: u5 = 0;
        var n: usize = 0;
        for (body) |c| {
            const v: u32 = switch (c) {
                'A'...'Z' => c - 'A',
                'a'...'z' => c - 'a' + 26,
                '0'...'9' => c - '0' + 52,
                '+', '-' => 62,
                '/', '_' => 63,
                else => return error.InvalidValue,
            };
            bits = (bits << 6 | v) & 0xffff;
            have += 6;
            if (have >= 8) {
                have -= 8;
                out[n] = @truncate(bits >> have);
                n += 1;
            }
        }
        return out[0..n];
    }

    // ---- Any ----

    fn any(p: *Parser, comptime T: type, msg: *T) DecodeError!void {
        if (p.peek() != '{') return error.InvalidValue;
        const start = p.pos;
        try p.enter();
        defer p.depth -= 1;
        p.pos += 1;
        if (p.accept('}')) return;
        // "@type" may come after the members that need it.
        var url: ?[]const u8 = null;
        while (true) {
            if (p.peek() != '"') return error.Syntax;
            const name = try p.rawString();
            try p.expect(':');
            if (try name.is("@type")) {
                if (url != null) return error.DuplicateField;
                url = try p.string();
            } else try p.skip();
            if (!try p.more('}')) break;
        }
        msg.type_url = try p.mem.dupe(url orelse return error.InvalidValue);
        const m = findType(p.options.registry, msg.type_url) orelse return error.UnknownType;
        p.pos = start;
        msg.value = try m.read(p);
    }

    /// `{"@type": ..., "value": ...}`.
    fn valueMember(p: *Parser, comptime T: type, msg: *T) DecodeError!void {
        try p.expect('{');
        var found = false;
        while (true) {
            const name = try p.rawString();
            try p.expect(':');
            if (try name.is("@type")) {
                try p.skipString();
            } else if (try name.is("value")) {
                if (found) return error.DuplicateField;
                found = true;
                try p.message(T, msg);
            } else if (p.options.ignore_unknown) try p.skip() else return error.UnknownField;
            if (!try p.more('}')) break;
        }
        if (!found) return error.InvalidValue;
    }
};

// ---- numbers ----

/// The length of the JSON number that `s` starts with.
fn numberLen(s: []const u8) ?usize {
    var i: usize = 0;
    if (i < s.len and s[i] == '-') i += 1;
    const whole = digits(s, i);
    if (whole == 0 or (whole > 1 and s[i] == '0')) return null;
    i += whole;
    if (i < s.len and s[i] == '.') {
        const n = digits(s, i + 1);
        if (n == 0) return null;
        i += 1 + n;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const n = digits(s, i);
        if (n == 0) return null;
        i += n;
    }
    return i;
}

fn digits(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') i += 1;
    return i - from;
}

fn float(comptime E: type, s: []const u8) DecodeError!E {
    const v = std.fmt.parseFloat(E, s) catch return error.InvalidValue;
    return if (std.math.isInf(v)) error.InvalidValue else v;
}

/// Also `1.0` and `1e3`: whatever is a whole number, computed without rounding.
fn integer(comptime E: type, s: []const u8) DecodeError!E {
    if (numberLen(s) != s.len) return error.InvalidValue;
    const negative = s[0] == '-';
    const e_at = std.mem.indexOfAny(u8, s, "eE") orelse s.len;
    const mantissa = s[@intFromBool(negative)..e_at];
    const dot = std.mem.indexOfScalar(u8, mantissa, '.') orelse mantissa.len;
    // An exponent that does not fit here is far out of range, or its number is zero.
    const exponent: i64 = if (e_at == s.len) 0 else std.fmt.parseInt(i32, s[e_at + 1 ..], 10) catch
        if (s[e_at + 1] == '-') std.math.minInt(i32) else std.math.maxInt(i32);
    // Digits before this one count, those from it on must be zero.
    const point = @as(i64, @intCast(dot)) + exponent;
    var value: u64 = 0;
    var at: i64 = 0;
    for (mantissa) |c| {
        if (c == '.') continue;
        if (at < point) {
            value = std.math.mul(u64, value, 10) catch return error.InvalidValue;
            value = std.math.add(u64, value, c - '0') catch return error.InvalidValue;
        } else if (c != '0') return error.InvalidValue;
        at += 1;
    }
    if (value > 0) while (at < point) : (at += 1) {
        value = std.math.mul(u64, value, 10) catch return error.InvalidValue;
    };
    const wide = if (negative) -@as(i128, value) else @as(i128, value);
    return std.math.cast(E, wide) orelse error.InvalidValue;
}
