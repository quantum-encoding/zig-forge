//! RegExp objects.
const v = @import("../value.zig");
const obj = @import("../object.zig");
const bytecode = @import("../bytecode.zig");
const regexp = @import("../regexp.zig");
const String = @import("../string.zig").String;
const Runtime = @import("../runtime.zig").Runtime;
const Object = obj.Object;
const Error = v.Error;

/// Takes over the caller's reference to `prog`, also on failure.
pub fn create(rt: *Runtime, proto: *Object, source: *String, flags: *String, prog: *regexp.Program) Error!*Object {
    const r = rt.gpa.create(obj.RegExp) catch |e| {
        prog.release(rt.gpa);
        return e;
    };
    r.* = .{ .source = source, .flags = flags, .program = prog };
    const o = Object.create(rt, proto, .{ .regexp = r }) catch |e| {
        prog.release(rt.gpa);
        rt.gpa.destroy(r);
        return e;
    };
    try o.put(rt, rt.key(.lastIndex), .zero, .{ .writable = true });
    return o;
}

pub fn fromLiteral(rt: *Runtime, l: *const bytecode.RegExpLiteral) Error!*Object {
    l.program.retain();
    return create(rt, rt.realm.get(.regexp_prototype), l.source, l.flags, l.program);
}

/// RegExpCreate on strings already converted.
pub fn compileNew(rt: *Runtime, proto: *Object, source: *String, flags: *String) Error!*Object {
    const f = regexp.Flags.parse(try flags.view(rt)) orelse
        return rt.throwSyntaxMsg("Invalid flags supplied to RegExp constructor '{f}'", .{rt.fmtStr(flags)});
    try rt.heap.root(&source.cell);
    try rt.heap.root(&flags.cell);
    return create(rt, proto, source, flags, try rt.compileRegExp(try source.view(rt), f, .{}));
}
