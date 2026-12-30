//! Source text modules (ECMA-262 section 16.2): loading through the host, linking, cyclic
//! evaluation with top-level await, namespace objects and dynamic import.
const std = @import("std");
const heap = @import("heap.zig");
const v = @import("value.zig");
const ast = @import("ast.zig");
const obj = @import("object.zig");
const vm = @import("vm.zig");
const bytecode = @import("bytecode.zig");
const compiler = @import("compiler.zig");
const promise = @import("builtins/promise.zig");
const function = @import("builtins/function.zig");
const Runtime = @import("runtime.zig").Runtime;
const String = @import("string.zig").String;
const Mode = @import("coroutine.zig").Mode;
const Object = obj.Object;
const Value = v.Value;
const Key = v.Key;
const Desc = v.Desc;
const Prop = v.Prop;
const Error = v.Error;

/// Where an import or export finally lives. `slot` null is the module's namespace.
pub const Binding = struct { module: *Module, slot: ?u16 };

const Import = struct { request: u32, name: ?*String, local: *String };
const Export = struct { name: ?*String, local: ?*String, request: ?u32, import_name: ?*String };
const NsEntry = struct { name: *String, binding: Binding };

pub const Request = ast.Request;

pub const Module = struct {
    pub const Status = enum { new, linking, linked, evaluating, evaluating_async, evaluated };

    cell: heap.Cell,
    /// Set by the compiler; null only while compiling.
    code: ?*bytecode.Code = null,
    requests: []Request = &.{},
    /// An import has an attribute other than `type`: linking fails.
    unknown_attribute: bool = false,
    /// What `default` is in a module made by `fixed`.
    given: Value = .empty,
    loaded: []?*Module = &.{},
    imports: []Import = &.{},
    exports: []Export = &.{},
    /// Resolved imports, in the compiler's numbering.
    bindings: []Binding = &.{},
    names: []NsEntry = &.{},
    namespace: ?*Object = null,
    meta: ?*Object = null,
    /// The suspended body; its environment holds the module's variables.
    body: ?*Object = null,
    env: ?*@import("env.zig").Env = null,
    status: Status = .new,
    failed: bool = false,
    failure: Value = .undefined,
    index: u32 = 0,
    ancestor: u32 = 0,
    root: ?*Module = null,
    /// Order in which asynchronous evaluation began; 0 when synchronous.
    async_order: u64 = 0,
    pending: u32 = 0,
    parents: std.ArrayList(*Module) = .empty,
    promise: ?*Object = null,
    /// For the embedder: e.g. the resolved name, for its loader and `import.meta`.
    host_data: Value = .undefined,

    pub fn trace(m: *Module, h: *heap.Heap) void {
        if (m.code) |c| h.visit(&c.cell);
        for (m.requests) |r| {
            h.visit(&r.spec.cell);
            if (r.kind) |s| h.visit(&s.cell);
        }
        h.visitValue(m.given);
        for (m.loaded) |x| if (x) |y| h.visit(&y.cell);
        for (m.imports) |i| {
            if (i.name) |s| h.visit(&s.cell);
            h.visit(&i.local.cell);
        }
        for (m.exports) |e| {
            inline for (.{ e.name, e.local, e.import_name }) |s| if (s) |x| h.visit(&x.cell);
        }
        for (m.bindings) |b| h.visit(&b.module.cell);
        for (m.names) |n| {
            h.visit(&n.name.cell);
            h.visit(&n.binding.module.cell);
        }
        inline for (.{ m.namespace, m.meta, m.body, m.promise }) |o| if (o) |x| h.visit(&x.cell);
        if (m.env) |e| h.visit(&e.cell);
        h.visitValue(m.failure);
        if (m.root) |r| h.visit(&r.cell);
        for (m.parents.items) |p| h.visit(&p.cell);
        h.visitValue(m.host_data);
    }

    pub fn deinit(m: *Module, gpa: std.mem.Allocator) void {
        gpa.free(m.requests);
        gpa.free(m.loaded);
        gpa.free(m.imports);
        gpa.free(m.exports);
        gpa.free(m.bindings);
        gpa.free(m.names);
        m.parents.deinit(gpa);
    }

    /// Called by the compiler with the parsed import and export lists.
    pub fn setEntries(m: *Module, rt: *Runtime, prog: *ast.Program, code: *bytecode.Code) Error!void {
        const gpa = rt.gpa;
        m.code = code;
        m.requests = try gpa.dupe(Request, prog.requests.items);
        m.unknown_attribute = prog.unknown_attribute;
        m.loaded = try gpa.alloc(?*Module, m.requests.len);
        @memset(m.loaded, null);
        m.imports = try gpa.alloc(Import, prog.imports.items.len);
        for (m.imports, prog.imports.items) |*d, s| d.* = .{ .request = s.request, .name = s.name, .local = s.local };
        m.exports = try gpa.alloc(Export, prog.exports.items.len);
        for (m.exports, prog.exports.items) |*d, s| {
            d.* = .{ .name = s.name, .local = s.local, .request = s.request, .import_name = s.import_name };
            // Re-exporting an import is an indirect export of the original.
            if (s.local) |l| for (m.imports) |i| if (i.local == l) {
                d.* = .{ .name = s.name, .local = null, .request = i.request, .import_name = i.name };
                break;
            };
            try rt.tick(m.imports.len / 16);
        }
    }

    fn slotOf(m: *Module, name: *String) ?u16 {
        for (m.code.?.scopes[0].vars) |x| if (x.name == name and x.kind != .import) return x.slot;
        return null;
    }
};

pub fn compile(rt: *Runtime, source: *String) Error!*Module {
    try rt.heap.root(&source.cell);
    const m = try rt.heap.create(Module, .module, .{ .cell = undefined });
    _ = try compiler.compile(rt, source, .{ .mode = .module, .strict = true, .module = m });
    try rt.heap.root(&m.cell);
    return m;
}

/// A synthetic module: `default` is `x`, and there is nothing else in it.
pub fn fixed(rt: *Runtime, x: Value) Error!*Module {
    try rt.rootValue(x);
    const m = try compile(rt, try @import("string.zig").fromLatin1(rt, "export default 0"));
    m.given = x;
    return m;
}

/// A JSON module with this text (ECMA-262 §16.2.1.8.1).
pub fn json(rt: *Runtime, text: *String) Error!*Module {
    try rt.heap.root(&text.cell);
    return fixed(rt, try @import("builtins/json.zig").parseText(rt, text));
}

// Loading and linking ---------------------------------------------------------------------

/// Load everything `m` reaches. Iterative, so a long import chain cannot recurse.
fn load(rt: *Runtime, start: *Module) Error!void {
    var work: std.ArrayList(*Module) = .empty;
    defer work.deinit(rt.gpa);
    try work.append(rt.gpa, start);
    while (work.pop()) |m| {
        try checkAttributes(rt, m);
        for (m.loaded, m.requests) |*slot, r| {
            if (slot.* != null) continue;
            const x = try hostLoad(rt, m, r);
            slot.* = x;
            try work.append(rt.gpa, x);
        }
        try rt.tick(1);
    }
}

/// Throws when an import has attributes that mean nothing. A host that looks at the names of what a
/// module imports calls this first.
pub fn checkAttributes(rt: *Runtime, m: *const Module) Error!void {
    if (m.unknown_attribute) return rt.throwSyntaxMsg(unsupported, .{});
}

const unsupported = "Import attributes other than 'type' are not supported";

fn hostLoad(rt: *Runtime, referrer: ?*Module, r: Request) Error!*Module {
    const f = rt.host.load_module orelse return rt.throwType("Cannot load module '{f}': the host provides no loader", .{rt.fmtStr(r.spec)});
    const m = try f(rt.host.ctx, rt, referrer, r);
    try rt.heap.root(&m.cell);
    return m;
}

const Seen = std.AutoHashMapUnmanaged(struct { *Module, *String }, void);
const Resolution = union(enum) { none, ambiguous, found: Binding };

fn resolveExport(rt: *Runtime, m: *Module, name: *String, seen: *Seen) Error!Resolution {
    try rt.checkStack();
    try rt.tick(m.exports.len / 8 + 1);
    if ((try seen.getOrPut(rt.gpa, .{ m, name })).found_existing) return .none;
    for (m.exports) |e| {
        if (e.name != name) continue;
        if (e.local) |l| return .{ .found = .{ .module = m, .slot = m.slotOf(l) } };
        const from = m.loaded[e.request.?].?;
        const n = e.import_name orelse return .{ .found = .{ .module = from, .slot = null } };
        return resolveExport(rt, from, n, seen);
    }
    if (name == rt.atom(.default)) return .none;
    var star: ?Binding = null;
    for (m.exports) |e| {
        if (e.name != null) continue;
        switch (try resolveExport(rt, m.loaded[e.request.?].?, name, seen)) {
            .none => {},
            .ambiguous => return .ambiguous,
            .found => |b| if (star) |s| {
                if (s.module != b.module or s.slot != b.slot) return .ambiguous;
            } else {
                star = b;
            },
        }
    }
    return if (star) |s| .{ .found = s } else .none;
}

fn lookupExport(rt: *Runtime, m: *Module, name: *String) Error!Resolution {
    var seen: Seen = .empty;
    defer seen.deinit(rt.gpa);
    return resolveExport(rt, m, name, &seen);
}

fn requireExport(rt: *Runtime, m: *Module, request: u32, name: *String) Error!Binding {
    return switch (try lookupExport(rt, m.loaded[request].?, name)) {
        .found => |b| b,
        .none => rt.throwSyntaxMsg("The requested module '{f}' does not provide an export named '{f}'", .{ rt.fmtStr(m.requests[request].spec), rt.fmtStr(name) }),
        .ambiguous => rt.throwSyntaxMsg("The requested module '{f}' contains conflicting star exports for name '{f}'", .{ rt.fmtStr(m.requests[request].spec), rt.fmtStr(name) }),
    };
}

/// Resolve imports and create the environment, functions included.
fn initialize(rt: *Runtime, m: *Module) Error!void {
    for (m.exports) |e| if (e.request) |r| if (e.name != null) if (e.import_name) |n| {
        _ = try requireExport(rt, m, r, n);
    };
    const b = try rt.gpa.alloc(Binding, m.imports.len);
    {
        errdefer rt.gpa.free(b);
        for (b, m.imports) |*d, i| d.* = if (i.name) |n|
            try requireExport(rt, m, i.request, n)
        else
            .{ .module = m.loaded[i.request].?, .slot = null };
    }
    rt.gpa.free(m.bindings);
    m.bindings = b;
    const f = try vm.newClosure(rt, m.code.?, null);
    const body = try rt.call(.{ .object = f }, .undefined, &.{});
    m.body = body.object;
    m.env = body.object.data.coroutine.frame.env;
}

const Dfs = struct {
    rt: *Runtime,
    stack: std.ArrayList(*Module) = .empty,
    next: u32 = 0,

    fn enter(d: *Dfs, m: *Module) Error!void {
        m.index = d.next;
        m.ancestor = d.next;
        d.next += 1;
        try d.stack.append(d.rt.gpa, m);
    }

    fn link(d: *Dfs, m: *Module) Error!void {
        if (m.status != .new) return;
        try d.rt.checkStack();
        try d.enter(m);
        m.status = .linking;
        for (m.loaded) |x| {
            const r = x.?;
            try d.link(r);
            if (r.status == .linking) m.ancestor = @min(m.ancestor, r.ancestor);
        }
        try initialize(d.rt, m);
        if (m.ancestor == m.index) while (true) {
            const r = d.stack.pop().?;
            r.status = .linked;
            if (r == m) break;
        };
    }

    fn evaluate(d: *Dfs, m: *Module) Error!void {
        const rt = d.rt;
        switch (m.status) {
            .evaluating_async, .evaluated => {
                if (m.failed) return rt.throwValue(m.failure);
                return;
            },
            .evaluating => return,
            else => {},
        }
        try rt.checkStack();
        try d.enter(m);
        m.status = .evaluating;
        m.pending = 0;
        for (m.loaded) |x| {
            var r = x.?;
            try d.evaluate(r);
            if (r.status == .evaluating) {
                m.ancestor = @min(m.ancestor, r.ancestor);
            } else {
                r = r.root.?;
                if (r.failed) return rt.throwValue(r.failure);
            }
            if (r.async_order != 0 and r.status != .evaluated) {
                m.pending += 1;
                try r.parents.append(rt.gpa, m);
            }
        }
        if (m.pending > 0 or m.code.?.kind.is_async) {
            rt.async_seq += 1;
            m.async_order = rt.async_seq;
            if (m.pending == 0) try execute(rt, m);
        } else try execute(rt, m);
        if (m.ancestor == m.index) while (true) {
            const r = d.stack.pop().?;
            r.status = if (r.async_order != 0) .evaluating_async else .evaluated;
            r.root = m;
            if (r == m) break;
        };
    }
};

pub fn link(rt: *Runtime, m: *Module) Error!void {
    try load(rt, m);
    var d: Dfs = .{ .rt = rt };
    defer d.stack.deinit(rt.gpa);
    d.link(m) catch |e| {
        for (d.stack.items) |x| x.status = .new;
        return e;
    };
}

/// Evaluate a linked module; the promise settles when it and its dependencies finish.
pub fn evaluate(rt: *Runtime, start: *Module) Error!*Object {
    var m = start;
    if (m.status == .evaluating_async or m.status == .evaluated) m = m.root orelse m;
    if (m.promise) |p| return p;
    if (m.status == .new or m.status == .linking) return rt.throwType("The module is not linked", .{});
    const p = try promise.newPromise(rt);
    m.promise = p;
    var d: Dfs = .{ .rt = rt };
    defer d.stack.deinit(rt.gpa);
    d.evaluate(m) catch |e| {
        const x = if (e == error.Throw) try rt.catchValue() else .undefined;
        for (d.stack.items) |s| {
            s.status = .evaluated;
            s.failed = true;
            s.failure = x;
            s.root = s;
        }
        if (e != error.Throw) return e;
        try promise.rejectPromise(rt, p, x);
        return p;
    };
    if (m.status == .evaluated and !m.failed) try promise.resolvePromise(rt, p, .undefined);
    return p;
}

/// Run a body. Synchronous ones finish here; asynchronous ones report through
/// `resumeModule`.
fn execute(rt: *Runtime, m: *Module) Error!void {
    if (!m.code.?.kind.is_async) {
        _ = try vm.resumeCoroutine(rt, m.body.?, .next, .undefined);
        if (m.given != .empty) m.env.?.slots[m.slotOf(m.exports[0].local.?).?] = m.given;
        return;
    }
    m.body.?.data.coroutine.owner = m;
    try resumeModule(rt, m.body.?, .next, .undefined);
}

pub fn resumeModule(rt: *Runtime, o: *Object, mode: Mode, x: Value) Error!void {
    const m = o.data.coroutine.owner.?;
    _ = vm.resumeCoroutine(rt, o, mode, x) catch |e| {
        if (e != error.Throw) return e;
        return settled(rt, m, false, try rt.catchValue());
    };
    if (o.data.coroutine.state == .done) try settled(rt, m, true, .undefined);
}

/// An asynchronous body ended. Its importers hear of it from a job, never from inside the
/// evaluation that started it: a body need not reach an `await` it contains.
fn settled(rt: *Runtime, m: *Module, ok: bool, x: Value) Error!void {
    try rt.heap.root(&m.cell);
    try rt.enqueue(.{ .kind = .module, .realm = m.code.?.realm, .ok = ok, .value = x, .module = m });
}

pub fn runSettled(rt: *Runtime, m: *Module, ok: bool, x: Value) Error!void {
    return if (ok) fulfilled(rt, m) else rejected(rt, m, x);
}

fn rejected(rt: *Runtime, start: *Module, x: Value) Error!void {
    var work: std.ArrayList(*Module) = .empty;
    defer work.deinit(rt.gpa);
    try work.append(rt.gpa, start);
    while (work.pop()) |m| {
        if (m.failed) continue;
        m.failed = true;
        m.failure = x;
        m.status = .evaluated;
        if (m.promise) |p| if (m.root == m or m.root == null) try promise.rejectPromise(rt, p, x);
        var i = m.parents.items.len;
        while (i > 0) {
            i -= 1;
            try work.append(rt.gpa, m.parents.items[i]);
        }
    }
}

/// AsyncModuleExecutionFulfilled.
fn fulfilled(rt: *Runtime, m: *Module) Error!void {
    if (m.status == .evaluated) return;
    m.status = .evaluated;
    if (m.promise) |p| try promise.resolvePromise(rt, p, .undefined);
    var ready: std.ArrayList(*Module) = .empty;
    defer ready.deinit(rt.gpa);
    try ready.append(rt.gpa, m);
    var at: usize = 0;
    while (at < ready.items.len) : (at += 1) {
        const cur = ready.items[at];
        // A module that itself awaits releases its parents when it completes.
        if (at > 0 and cur.code.?.kind.is_async) continue;
        for (cur.parents.items) |p| {
            if (p.failed or (p.root != null and p.root.?.failed)) continue;
            p.pending -= 1;
            if (p.pending == 0) try ready.append(rt.gpa, p);
        }
    }
    const list = ready.items[1..];
    std.sort.pdq(*Module, list, {}, struct {
        fn lt(_: void, a: *Module, b: *Module) bool {
            return a.async_order < b.async_order;
        }
    }.lt);
    for (list) |p| {
        if (p.status == .evaluated) continue;
        if (p.code.?.kind.is_async) {
            try execute(rt, p);
            continue;
        }
        execute(rt, p) catch |e| {
            if (e != error.Throw) return e;
            try rejected(rt, p, try rt.catchValue());
            continue;
        };
        p.status = .evaluated;
        if (p.promise) |q| try promise.resolvePromise(rt, q, .undefined);
    }
}

// Imports ---------------------------------------------------------------------------------

fn readBinding(rt: *Runtime, b: Binding, name: ?*String) Error!Value {
    const slot = b.slot orelse return .{ .object = try getNamespace(rt, b.module) };
    const x: Value = if (b.module.env) |e| e.slots[slot] else .empty;
    if (x == .empty) return rt.throwReference("Cannot access '{f}' before initialization", .{rt.fmtStr(name orelse rt.empty_string)});
    return x;
}

pub fn readImport(rt: *Runtime, m: *Module, i: u16) Error!Value {
    return readBinding(rt, m.bindings[i], m.imports[i].local);
}

pub fn importMeta(rt: *Runtime, m: *Module) Error!*Object {
    if (m.meta) |o| return o;
    const o = try Object.create(rt, null, .ordinary);
    if (rt.host.import_meta) |f| try f(rt.host.ctx, rt, m, o);
    m.meta = o;
    return o;
}

/// `import(spec)`: always a promise, even for a bad specifier.
pub fn dynamicImport(rt: *Runtime, referrer: ?*Module, spec: Value, options: Value) Error!Value {
    const p = try promise.newPromise(rt);
    startImport(rt, referrer, spec, options, p) catch |e| {
        if (e != error.Throw) return e;
        try promise.rejectPromise(rt, p, try rt.catchValue());
    };
    return .{ .object = p };
}

fn startImport(rt: *Runtime, referrer: ?*Module, spec: Value, options: Value, p: *Object) Error!void {
    const s = try rt.toStr(spec);
    try rt.heap.root(&s.cell);
    var r: Request = .{ .spec = s };
    if (options != .undefined) {
        if (options != .object) return rt.throwType("The second argument of import() must be an object", .{});
        const w = try options.object.get(rt, .{ .string = try rt.intern(.{ .latin1 = "with" }) });
        try rt.rootValue(w);
        if (w != .undefined) r.kind = try typeAmong(rt, w);
    }
    if (rt.host.import_module) |f| return f(rt.host.ctx, rt, referrer, r, p);
    const m = try hostLoad(rt, referrer, r);
    // Evaluation waits for a job, so an import cannot run ahead of the modules around it.
    try rt.enqueue(.{ .kind = .import, .realm = rt.realm, .value = .{ .object = p }, .module = m });
}

/// The `type` in the attributes `x` of an `import()`. Rooted.
fn typeAmong(rt: *Runtime, x: Value) Error!?*String {
    if (x != .object) return rt.throwType("The 'with' option of import() must be an object", .{});
    const o = x.object;
    var keys = try o.ownKeys(rt);
    defer keys.deinit(rt.gpa);
    var kind: ?*String = null;
    var other = false;
    for (keys.items) |k| {
        try rt.tick(1);
        if (k == .symbol) continue;
        const own = try o.getOwn(rt, k) orelse continue;
        if (!own.attr.enumerable) continue;
        const y = try o.get(rt, k);
        if (y != .string) return rt.throwType("The value of an import attribute must be a string", .{});
        try rt.rootValue(y);
        const name = try rt.keyToValue(k);
        if (name == .string and (try name.string.view(rt)).eqlAscii("type")) kind = y.string else other = true;
    }
    return if (other) rt.throwType(unsupported, .{}) else kind;
}

pub fn finishImport(rt: *Runtime, m: *Module, p: *Object) Error!void {
    evaluateInto(rt, m, p) catch |e| {
        if (e != error.Throw) return e;
        try promise.rejectPromise(rt, p, try rt.catchValue());
    };
}

fn evaluateInto(rt: *Runtime, m: *Module, p: *Object) Error!void {
    try link(rt, m);
    const done = try evaluate(rt, m);
    const ns = try getNamespace(rt, m);
    const ok = try function.newNative(rt, importDone, "", 1, 1, &.{ .{ .object = p }, .{ .object = ns } });
    const err = try function.newNative(rt, importDone, "", 1, 0, &.{.{ .object = p }});
    try promise.thenNative(rt, done, .{ .object = ok }, .{ .object = err });
}

fn importDone(rt: *Runtime, c: *const obj.Call) Error!Value {
    const n = c.native();
    if (n.magic == 1) try promise.resolvePromise(rt, n.slots[0].object, n.slots[1]) else try promise.rejectPromise(rt, n.slots[0].object, c.arg(0));
    return .undefined;
}

// Namespace objects -----------------------------------------------------------------------

fn collectNames(rt: *Runtime, m: *Module, seen: *std.AutoHashMapUnmanaged(*Module, void), out: *std.AutoArrayHashMapUnmanaged(*String, void)) Error!void {
    try rt.checkStack();
    if ((try seen.getOrPut(rt.gpa, m)).found_existing) return;
    for (m.exports) |e| if (e.name) |n| try out.put(rt.gpa, n, {});
    for (m.exports) |e| if (e.name == null) {
        var inner: std.AutoArrayHashMapUnmanaged(*String, void) = .empty;
        defer inner.deinit(rt.gpa);
        try collectNames(rt, m.loaded[e.request.?].?, seen, &inner);
        for (inner.keys()) |n| if (n != rt.atom(.default)) try out.put(rt.gpa, n, {});
    };
}

pub fn getNamespace(rt: *Runtime, m: *Module) Error!*Object {
    if (m.namespace) |o| return o;
    const gpa = rt.gpa;
    var seen: std.AutoHashMapUnmanaged(*Module, void) = .empty;
    defer seen.deinit(gpa);
    var names: std.AutoArrayHashMapUnmanaged(*String, void) = .empty;
    defer names.deinit(gpa);
    try collectNames(rt, m, &seen, &names);
    var list: std.ArrayList(NsEntry) = .empty;
    errdefer list.deinit(gpa);
    for (names.keys()) |n| switch (try lookupExport(rt, m, n)) {
        .found => |b| try list.append(gpa, .{ .name = n, .binding = b }),
        else => {},
    };
    std.sort.pdq(NsEntry, list.items, {}, struct {
        fn lt(_: void, a: NsEntry, b: NsEntry) bool {
            return a.name.flat().order(b.name.flat()) == .lt;
        }
    }.lt);
    const o = try Object.create(rt, null, .{ .namespace = m });
    try o.rawPut(rt, rt.sym(.toStringTag), .{ .string = try rt.intern(.{ .latin1 = "Module" }) }, .none);
    o.flags.extensible = false;
    gpa.free(m.names);
    m.names = try list.toOwnedSlice(gpa);
    m.namespace = o;
    return o;
}

fn findName(rt: *Runtime, m: *Module, k: Key) Error!?*const NsEntry {
    if (k == .symbol) return null;
    // Export names may spell an index ("export { x as '0' }"), which keys as a number.
    const s = try rt.keyToString(k);
    for (m.names) |*n| {
        if (n.name == s) return n;
        if (k == .index and n.name.len == s.len and n.name.flat().eql(s.flat())) return n;
    }
    return null;
}

pub fn namespaceGetOwn(rt: *Runtime, m: *Module, o: *Object, k: Key) Error!?Prop {
    if (k == .symbol) return o.privateGet(k);
    const n = (try findName(rt, m, k)) orelse return null;
    return .{ .value = try readBinding(rt, n.binding, n.name), .attr = .{ .writable = true, .enumerable = true } };
}

pub fn namespaceHas(rt: *Runtime, m: *Module, o: *Object, k: Key) Error!bool {
    if (k == .symbol) return o.privateGet(k) != null;
    return try findName(rt, m, k) != null;
}

pub fn namespaceDefine(rt: *Runtime, m: *Module, o: *Object, k: Key, d: Desc) Error!bool {
    const c = (try namespaceGetOwn(rt, m, o, k)) orelse return false;
    if (k == .symbol) {
        if (d.value) |x| if (x == .string) {
            _ = try x.string.view(rt);
        };
        return Object.compatible(false, d, c);
    }
    if (d.configurable == true or d.enumerable == false or d.isAccessor() or d.writable == false) return false;
    if (d.value) |x| return rt.sameValue(x, c.value);
    return true;
}

pub fn namespaceDelete(rt: *Runtime, m: *Module, o: *Object, k: Key) Error!bool {
    return !try namespaceHas(rt, m, o, k);
}

pub fn namespaceKeys(rt: *Runtime, m: *Module, out: *std.ArrayList(Key)) Error!void {
    for (m.names) |n| try out.append(rt.gpa, try rt.toKeyString(n.name));
}
