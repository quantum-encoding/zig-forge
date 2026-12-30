//! Scope analysis and code generation. `resolve` decides for every binding whether it can
//! live in a frame slot or must live in a heap environment, and whether a read needs the
//! uninitialized check; `Gen` then emits one function at a time.
const std = @import("std");
const ast = @import("ast.zig");
const bytecode = @import("bytecode.zig");
const regexp = @import("regexp.zig");
const string = @import("string.zig");
const String = string.String;
const v = @import("value.zig");
const Value = v.Value;
const Key = v.Key;
const Error = v.Error;
const Runtime = @import("runtime.zig").Runtime;
const Module = @import("module.zig").Module;
const parser = @import("parser.zig");
const Node = ast.Node;
const Scope = ast.Scope;
const Function = ast.Function;
const Code = bytecode.Code;
const Op = bytecode.Op;

pub const Options = struct {
    mode: parser.Mode = .script,
    strict: bool = false,
    /// Direct eval: what the call site allows, and the private names it can see.
    direct: bool = false,
    eval: bytecode.EvalContext = .{},
    private_names: []const *String = &.{},
    module: ?*Module = null,
};

/// Parse and compile. The result is rooted in temps.
pub fn compile(rt: *Runtime, source: *String, opts: Options) Error!*Code {
    rt.syntax_at = 0;
    // Compiled for the host: the error is where the source is wrong, as no script is running.
    errdefer if (rt.exception == .object and rt.exception.object.data == .err) {
        const at = &rt.exception.object.data.err;
        if (at.source == null) at.* = .{ .source = source, .pos = rt.syntax_at };
    };
    try rt.checkStack();
    const temps = rt.heap.mark();
    var arena_state = std.heap.ArenaAllocator.init(rt.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var programs: std.ArrayList(*regexp.Program) = .empty;
    defer {
        for (programs.items) |p| p.release(rt.gpa);
        programs.deinit(rt.gpa);
    }
    try rt.heap.root(&source.cell);
    const src = try source.view(rt);
    // Reading, resolving and generating code, all linear in the text.
    try rt.tick(@as(u64, src.len()) * 4);
    var p: parser.Parser = .init(rt, arena, src, .{ .mode = opts.mode, .strict = opts.strict }, &programs);
    p.eval_private = opts.private_names.len != 0;
    const prog = if (opts.mode == .function_params)
        try p.parseDynamicFunction()
    else
        try p.parseProgram(opts.eval);

    var r: Resolver = .{ .rt = rt, .arena = arena, .opts = &opts, .src = src };
    const free = try r.resolve(prog.func.scope, prog.func);
    for (free.keys(), free.values()) |name, use| {
        const n = name.flat();
        if (n.len() == 0 or n.at(0) != '#') continue;
        for (opts.private_names) |x| {
            if (x == name) break;
        } else return rt.throwSyntax(src, use.pos, "Private field '{f}' must be declared in an enclosing class", .{rt.fmtStr(name)});
    }

    var shared: Shared = .{ .rt = rt, .arena = arena, .source = source, .opts = &opts, .program = prog, .origin = null, .importer = null };
    if (opts.mode == .eval or opts.mode == .function_params) if (rt.active()) |c| {
        shared.origin = c.origin orelse c.source;
        shared.importer = c.importer orelse c.module;
    };
    const code = try Gen.function(&shared, null, prog.func, rt.empty_string);
    if (opts.module) |m| try m.setEntries(rt, prog, code);
    rt.heap.release(temps);
    try rt.heap.root(&code.cell);
    return code;
}

// Scope analysis --------------------------------------------------------------------------

const Use = struct { captured: bool, pos: u32 };
const Uses = std.AutoArrayHashMapUnmanaged(*String, Use);

const Resolver = struct {
    rt: *Runtime,
    arena: std.mem.Allocator,
    opts: *const Options,
    src: string.View,

    fn note(r: *Resolver, m: *Uses, name: *String, use: Use) Error!void {
        const g = try m.getOrPut(r.arena, name);
        if (!g.found_existing) {
            g.value_ptr.* = use;
            return;
        }
        g.value_ptr.captured = g.value_ptr.captured or use.captured;
        g.value_ptr.pos = @min(g.value_ptr.pos, use.pos);
    }

    fn atom(r: *Resolver, comptime n: []const u8) Error!*String {
        return r.rt.intern(.{ .latin1 = n });
    }

    /// Names used in `s` and below that `s` does not bind.
    fn resolve(r: *Resolver, s: *Scope, func: *Function) Error!Uses {
        try r.rt.checkStack();
        s.func = func;
        var m: Uses = .empty;
        for (s.refs.items) |x| try r.note(&m, x.name, .{ .captured = false, .pos = x.pos });
        for (s.children.items) |c| {
            const crossing = c.kind == .function;
            const inner = try r.resolve(c, if (crossing) c.func else func);
            try r.rt.tick(@as(u64, inner.count()) * 8);
            for (inner.keys(), inner.values()) |name, use|
                try r.note(&m, name, .{ .captured = use.captured or crossing or c.kind == .with, .pos = use.pos });
        }
        const eval_name = try r.atom(".eval");
        if (m.getPtr(eval_name)) |use| {
            s.has_eval = true;
            if (s.isVarScope() and !use.captured) {
                s.dynamic = !func.kind.strict and s.kind != .program;
                use.captured = true;
            }
        }
        if (s.kind == .function and !func.kind.arrow) {
            inline for (.{ ".this", ".newtarget", ".func", ".home" }) |n| {
                const name = try r.atom(n);
                if (s.has_eval or m.contains(name))
                    try s.vars.put(r.arena, name, .{ .kind = .internal, .needs_tdz = std.mem.eql(u8, n, ".this") and func.kind.derived });
            }
            const args = r.rt.atom(.arguments);
            if (!func.kind.class_fields and !func.is_static_block) {
                if (s.vars.get(args)) |x| {
                    func.uses_arguments = !x.lexical and !x.is_param and !x.is_function;
                } else if (m.contains(args) or s.has_eval) {
                    func.uses_arguments = true;
                    try s.vars.put(r.arena, args, .{ .kind = .variable });
                }
            }
            if (func.self_name) |n| if (!s.vars.contains(n) and (m.contains(n) or s.has_eval))
                try s.vars.put(r.arena, n, .{ .kind = .fn_name });
        } else if (s.kind == .program or s.kind == .module or (s.kind == .eval and !r.opts.direct)) {
            const name = try r.atom(".this");
            if (s.has_eval or m.contains(name)) try s.vars.put(r.arena, name, .{ .kind = .internal });
        }
        const mapped = func.uses_arguments and s == func.scope and func.kind.simple_params and !func.kind.strict and !func.kind.arrow;
        for (s.vars.keys(), s.vars.values()) |name, *x| {
            if (x.is_param and func.has_param_exprs) x.needs_tdz = true;
            if (x.is_param and mapped) x.captured = true;
            if (s.kind == .module) x.captured = true;
            if (s.has_eval) {
                x.captured = true;
                if (x.lexical) x.needs_tdz = true;
            }
            const global = (s.kind == .program and x.kind != .internal) or
                (s.kind == .eval and !func.kind.strict and !x.lexical and x.kind != .internal);
            if (global) continue;
            const use = m.get(name) orelse continue;
            if (use.captured) x.captured = true;
            if (x.lexical and x.kind != .import and x.init_pos != 0 and
                (use.captured or use.pos < x.init_pos or s.kind == .switch_block)) x.needs_tdz = true;
            _ = m.swapRemove(name);
        }
        return m;
    }
};

// Code generation -------------------------------------------------------------------------

const Shared = struct {
    rt: *Runtime,
    arena: std.mem.Allocator,
    source: *String,
    opts: *const Options,
    program: *ast.Program,
    origin: ?*String,
    importer: ?*Module,
};

const Label = struct { pc: u32 = unbound, depth: ?u32 = null, uses: std.ArrayList(u32) = .empty };
const unbound = std.math.maxInt(u32);

/// Something between here and the function's entry that a jump out must undo.
const Ctl = union(enum) {
    /// Where `break` lands. `plain`: only a labelled break stops here.
    break_to: struct { label: *Label, names: []const *String, plain: bool },
    continue_to: struct { label: *Label, names: []const *String },
    env,
    /// Operand stack slots to drop.
    stack: u8,
    handler,
    finally: *Label,
    iter,
    async_iter,
};

/// A construct and the operand depth inside it.
const Entry = struct { c: Ctl, depth: u32 };

const Loc = union(enum) {
    arg: u16,
    local: u16,
    env: struct { depth: u16, slot: u16 },
    import: u16,
    global,
    dynamic,
};

const Found = struct { loc: Loc, kind: bytecode.VarKind = .variable, tdz: bool = false };

const Gen = struct {
    sh: *Shared,
    rt: *Runtime,
    arena: std.mem.Allocator,
    parent: ?*Gen,
    func: *Function,
    scope: *Scope,
    ops: std.ArrayList(u8) = .empty,
    consts: std.ArrayList(Value) = .empty,
    keys: std.ArrayList(Key) = .empty,
    key_map: std.HashMapUnmanaged(Key, u32, Key.Context, 75) = .empty,
    codes: std.ArrayList(*Code) = .empty,
    scopes: std.ArrayList(bytecode.ScopeInfo) = .empty,
    templates: std.ArrayList(bytecode.Template) = .empty,
    regexps: std.ArrayList(bytecode.RegExpLiteral) = .empty,
    evals: std.ArrayList(bytecode.EvalContext) = .empty,
    lines: std.ArrayList(bytecode.Line) = .empty,
    locals: std.ArrayList(?*String) = .empty,
    ctl: std.ArrayList(Entry) = .empty,
    /// Operand stack depth at this point of the code; the verifier checks it independently.
    depth: u32 = 0,
    /// Where the `dup` of the store that ends the code so far is, while nothing jumps past it.
    kept: ?struct { dup: usize, end: usize } = null,
    /// Labels immediately before the statement being compiled.
    pending_labels: std.ArrayList(*String) = .empty,
    /// Scripts and eval: local holding the completion value.
    completion: ?u16 = null,
    /// Nesting depth of `finally` bodies, so nested returns use separate locals.
    finally_depth: u32 = 0,
    ret_locals: std.ArrayList(u16) = .empty,

    // Emission ----------------------------------------------------------------------------

    fn pushCtl(g: *Gen, c: Ctl) Error!void {
        try g.ctl.append(g.arena, .{ .c = c, .depth = g.depth });
    }

    fn track(g: *Gen, o: Op, n: u32) void {
        // Unreachable code may not balance, so saturate; reachable code is verified later.
        const e = o.effect(n);
        g.depth = if (o == .cut) n else g.depth -| e[0] + e[1];
    }

    fn op(g: *Gen, o: Op) Error!void {
        g.track(o, 0);
        std.debug.assert(o.fmt() == .none);
        try g.ops.append(g.arena, @intFromEnum(o));
    }

    /// Pop the value just computed, or not leave it there in the first place.
    fn drop(g: *Gen) Error!void {
        const k = g.kept orelse return g.op(.pop);
        g.kept = null;
        if (k.end != g.ops.items.len) return g.op(.pop);
        _ = g.ops.orderedRemove(k.dup);
        var i = g.lines.items.len;
        while (i > 0 and g.lines.items[i - 1].pc > k.dup) : (i -= 1) g.lines.items[i - 1].pc -= 1;
        g.track(.pop, 0);
    }

    /// Evaluate for the effects only.
    fn effect(g: *Gen, n: *Node) Error!void {
        if (n.data == .update) try g.update(n.data.update.arg, n.data.update.inc, true) else try g.expr(n);
        try g.drop();
    }

    /// Move the top value under `n` others.
    fn sink(g: *Gen, n: u8) Error!void {
        switch (n) {
            0 => {},
            1 => try g.op(.swap),
            else => try g.op8(.rotr, n + 1),
        }
    }

    fn op8(g: *Gen, o: Op, n: u8) Error!void {
        g.track(o, n);
        std.debug.assert(o.fmt() == .u8);
        try g.ops.appendSlice(g.arena, &.{ @intFromEnum(o), n });
    }

    fn put(g: *Gen, comptime I: type, x: I) Error!void {
        var b: [@sizeOf(I)]u8 = undefined;
        std.mem.writeInt(I, &b, x, .little);
        try g.ops.appendSlice(g.arena, &b);
    }

    fn op16(g: *Gen, o: Op, n: u16) Error!void {
        g.track(o, n);
        std.debug.assert(o.fmt() == .u16);
        try g.ops.append(g.arena, @intFromEnum(o));
        try g.put(u16, n);
    }

    fn op32(g: *Gen, o: Op, n: u32) Error!void {
        g.track(o, n);
        std.debug.assert(o.fmt() == .u32);
        try g.ops.append(g.arena, @intFromEnum(o));
        try g.put(u32, n);
    }

    fn op1616(g: *Gen, o: Op, a: u16, b: u16) Error!void {
        g.track(o, a);
        std.debug.assert(o.fmt() == .u16_u16);
        try g.ops.append(g.arena, @intFromEnum(o));
        try g.put(u16, a);
        try g.put(u16, b);
    }

    fn op832(g: *Gen, o: Op, a: u8, b: u32) Error!void {
        g.track(o, a);
        std.debug.assert(o.fmt() == .u8_u32);
        try g.ops.appendSlice(g.arena, &.{ @intFromEnum(o), a });
        try g.put(u32, b);
    }

    fn labelRef(g: *Gen, l: *Label) Error!void {
        if (l.pc == unbound) try l.uses.append(g.arena, @intCast(g.ops.items.len));
        try g.put(u32, l.pc);
    }

    fn jump(g: *Gen, o: Op, l: *Label) Error!void {
        std.debug.assert(o.fmt() == .label);
        l.depth = o.jumpDepth(g.depth);
        g.track(o, 0);
        try g.ops.append(g.arena, @intFromEnum(o));
        try g.labelRef(l);
    }

    fn newLabel(g: *Gen) Error!*Label {
        const l = try g.arena.create(Label);
        l.* = .{};
        return l;
    }

    fn bind(g: *Gen, l: *Label) void {
        g.kept = null;
        l.pc = @intCast(g.ops.items.len);
        if (l.depth) |d| g.depth = d;
        for (l.uses.items) |at| std.mem.writeInt(u32, g.ops.items[at..][0..4], l.pc, .little);
    }

    fn constant(g: *Gen, x: Value) Error!void {
        try g.consts.append(g.arena, x);
        try g.op32(.constant, @intCast(g.consts.items.len - 1));
    }

    fn numberConst(g: *Gen, x: f64) Error!void {
        if (x == @trunc(x) and @abs(x) < 1 << 30 and !(x == 0 and std.math.signbit(x))) {
            try g.op32(.int, @bitCast(@as(i32, @intFromFloat(x))));
        } else try g.constant(.{ .number = x });
    }

    fn keyIndex(g: *Gen, k: Key) Error!u32 {
        const e = try g.key_map.getOrPutContext(g.arena, k, .{});
        if (!e.found_existing) {
            e.value_ptr.* = @intCast(g.keys.items.len);
            try g.keys.append(g.arena, k);
        }
        return e.value_ptr.*;
    }

    /// A key entry, and so an inline cache, that no other instruction shares.
    fn siteKey(g: *Gen, k: Key) Error!u32 {
        try g.keys.append(g.arena, k);
        return @intCast(g.keys.items.len - 1);
    }

    fn nameKey(g: *Gen, name: *String) Error!u32 {
        return g.keyIndex(try g.rt.toKeyString(name));
    }

    /// Variable names are never array indices, so they stay plain atoms.
    fn opName(g: *Gen, o: Op, name: *String) Error!void {
        try g.op32(o, try g.keyIndex(.{ .string = name }));
    }

    fn line(g: *Gen, pos: u32) Error!void {
        const pc: u32 = @intCast(g.ops.items.len);
        if (g.lines.items.len != 0) {
            const last = &g.lines.items[g.lines.items.len - 1];
            if (last.pos == pos) return;
            if (last.pc == pc) {
                last.pos = pos;
                return;
            }
        }
        try g.lines.append(g.arena, .{ .pc = pc, .pos = pos });
    }

    fn throwError(g: *Gen, kind: ErrorKind, msg: []const u8) Error!void {
        try g.consts.append(g.arena, .{ .string = try string.fromLatin1(g.rt, msg) });
        try g.op832(.throw_error, @intFromEnum(kind), @intCast(g.consts.items.len - 1));
    }

    fn tooMany(g: *Gen, what: []const u8) Error {
        return g.rt.throwRange("Too many {s}", .{what});
    }

    fn newLocal(g: *Gen, name: ?*String) Error!u16 {
        if (g.locals.items.len >= 65535) return g.tooMany("variables");
        try g.locals.append(g.arena, name);
        return @intCast(g.locals.items.len - 1);
    }

    fn atom(g: *Gen, comptime n: []const u8) Error!*String {
        return g.rt.intern(.{ .latin1 = n });
    }

    // Scopes ------------------------------------------------------------------------------

    fn isGlobalVar(s: *const Scope, x: *const ast.Var) bool {
        return (s.kind == .program and x.kind != .internal) or
            (s.kind == .eval and !s.func.kind.strict and !x.lexical and x.kind != .internal);
    }

    /// Assign slots, push the scope's environment if it needs one, and mark bindings
    /// uninitialized. Entering the same scope twice (loop heads) reuses the slots.
    fn enterScope(g: *Gen, s: *Scope) Error!void {
        const first = s.nslots == 0 and !s.has_env;
        g.scope = s;
        if (first) {
            var nslots: usize = 0;
            var imports: u16 = 0;
            for (s.vars.keys(), s.vars.values()) |name, *x| {
                if (isGlobalVar(s, x)) continue;
                if (x.kind == .import) {
                    if (imports == 65535) return g.tooMany("imports");
                    x.loc = .{ .env = imports };
                    imports += 1;
                } else if (x.captured) {
                    if (nslots >= 65535) return g.tooMany("variables");
                    x.loc = .{ .env = @intCast(nslots) };
                    nslots += 1;
                } else if (x.loc == .none) x.loc = .{ .local = try g.newLocal(name) };
            }
            s.nslots = @intCast(nslots);
            s.has_env = nslots > 0 or s.dynamic or s.kind == .module;
            if (s.has_env) {
                var info: bytecode.ScopeInfo = .{ .nslots = s.nslots, .is_var_scope = s.isVarScope() and s.kind != .program and !(s.kind == .eval and !s.func.kind.strict), .dynamic = s.dynamic, .params = s.kind == .function and s.func.body_scope != s };
                var vars: std.ArrayList(bytecode.ScopeInfo.Var) = .empty;
                var undef: std.ArrayList(u16) = .empty;
                for (s.vars.keys(), s.vars.values()) |name, *x| {
                    if (isGlobalVar(s, x) or !(x.captured or x.kind == .import)) continue;
                    try vars.append(g.arena, .{ .name = name, .kind = x.kind, .slot = x.loc.env, .lexical = x.lexical });
                    if (x.kind != .import and !x.lexical and !x.needs_tdz) try undef.append(g.arena, x.loc.env);
                }
                info.vars = vars.items;
                info.undef_slots = undef.items;
                try g.scopes.append(g.arena, info);
                s.info_index = @intCast(g.scopes.items.len - 1);
            }
        }
        if (s.has_env) {
            try g.op32(.push_env, s.info_index);
            try g.pushCtl(.env);
        }
        for (s.vars.values()) |x| if (x.loc == .local and x.needs_tdz) {
            try g.op(.empty);
            try g.op16(.put_loc, x.loc.local);
        };
    }

    fn leaveScope(g: *Gen, s: *Scope) Error!void {
        if (s.has_env) {
            try g.op(.pop_env);
            _ = g.ctl.pop();
        }
        g.scope = s.parent.?;
    }

    fn instantiateFunctions(g: *Gen, s: *Scope) Error!void {
        for (s.functions.items) |n| {
            const d = n.data.function_decl;
            try g.closure(d.func, null);
            try g.initName(declName(s, d.func));
        }
    }

    /// `export default function () {}` is named "default" but bound as `*default*`.
    fn declName(s: *Scope, f: *Function) *String {
        const n = f.name.?;
        if (s.vars.contains(n)) return n;
        for (s.vars.keys()) |k| if (k.flat().eqlAscii("*default*")) return k;
        return n;
    }

    fn lookup(g: *Gen, name: *String, after: ?*Scope) Found {
        var skipping = after != null;
        const special = name.len > 0 and (name.flat().at(0) == '.' or name.flat().at(0) == '#');
        var depth: u16 = 0;
        var s: *Scope = g.scope;
        while (true) {
            if (!skipping) {
                if (s.kind == .with and !special) return .{ .loc = .dynamic };
                if (s.vars.getPtr(name)) |x| {
                    if (s.dynamic and x.kind == .fn_name) return .{ .loc = .dynamic };
                    if (!isGlobalVar(s, x)) {
                        const loc: Loc = switch (x.loc) {
                            .none => unreachable,
                            .arg => |i| .{ .arg = i },
                            .local => |i| .{ .local = i },
                            .env => |i| if (x.kind == .import) .{ .import = i } else .{ .env = .{ .depth = depth, .slot = i } },
                        };
                        return .{ .loc = loc, .kind = x.kind, .tdz = x.needs_tdz };
                    }
                }
                if (s.dynamic and !special) return .{ .loc = .dynamic };
            }
            if (s == after) skipping = false;
            if (s.has_env or s.kind == .with) depth += 1;
            s = s.parent orelse
                return .{ .loc = if (s.kind == .eval and g.sh.opts.direct) .dynamic else .global };
        }
    }

    fn load(g: *Gen, name: *String) Error!void {
        const f = g.lookup(name, null);
        switch (f.loc) {
            .arg => |i| try g.op16(.get_arg, i),
            .local => |i| try g.op16(if (f.tdz) .get_loc_check else .get_loc, i),
            .env => |e| try g.op1616(if (f.tdz) .get_env_check else .get_env, e.depth, e.slot),
            .import => |i| try g.op16(.get_import, i),
            .global => try g.opName(.get_global, name),
            .dynamic => try g.opName(.get_name, name),
        }
    }

    /// Pop into a binding, initializing it: no uninitialized or constant check.
    fn storeLoc(g: *Gen, loc: Loc) Error!void {
        switch (loc) {
            .arg => |i| try g.op16(.put_arg, i),
            .local => |i| try g.op16(.put_loc, i),
            .env => |e| try g.op1616(.put_env, e.depth, e.slot),
            else => unreachable,
        }
    }

    fn initName(g: *Gen, name: *String) Error!void {
        const f = g.lookup(name, null);
        switch (f.loc) {
            .global => {
                // Only lexical declarations of a script reach here.
                try g.opName(.init_lex, name);
            },
            .dynamic => {
                try g.opName(.resolve_name, name);
                try g.op(.swap);
                try g.opName(.put_ref, name);
                try g.op(.pop);
            },
            else => try g.storeLoc(f.loc),
        }
    }

    // Assignment targets ------------------------------------------------------------------

    /// A target whose operands may sit on the stack while the value is computed.
    const Target = union(enum) {
        /// Nothing on the stack.
        fixed: struct { name: *String, found: Found },
        /// Reference on the stack.
        named: *String,
        /// Object on the stack.
        member: u32,
        /// Object and key.
        index,
        /// this, home prototype, key.
        super,
        /// Object and private symbol.
        private,
        pattern: *Node,

        fn size(t: Target) u8 {
            return switch (t) {
                .fixed, .pattern => 0,
                .named, .member => 1,
                .index, .private => 2,
                .super => 3,
            };
        }
    };

    fn nameTarget(g: *Gen, name: *String, value_is_simple: bool) Error!Target {
        const f = g.lookup(name, null);
        switch (f.loc) {
            .global => if (g.func.kind.strict and !value_is_simple) {
                try g.opName(.resolve_name, name);
                return .{ .named = name };
            },
            .dynamic => {
                try g.opName(.resolve_name, name);
                return .{ .named = name };
            },
            else => {},
        }
        return .{ .fixed = .{ .name = name, .found = f } };
    }

    /// Evaluate the operands of an assignment target.
    fn target(g: *Gen, n: *Node, value_is_simple: bool) Error!Target {
        switch (n.data) {
            .ident => |name| return g.nameTarget(name, value_is_simple),
            .member => |m| {
                if (m.object.data == .super) {
                    try g.superBase();
                    try g.constant(.{ .string = m.name });
                    return .super;
                }
                try g.expr(m.object);
                return .{ .member = try g.siteKey(try g.rt.toKeyString(m.name)) };
            },
            .index => |m| {
                if (m.object.data == .super) {
                    try g.load(try g.atom(".this"));
                    try g.expr(m.index);
                    try g.load(try g.atom(".home"));
                    try g.op(.home_proto);
                    try g.op(.swap);
                    return .super;
                }
                try g.expr(m.object);
                try g.expr(m.index);
                return .index;
            },
            .private_member => |m| {
                try g.expr(m.object);
                try g.load(m.name);
                return .private;
            },
            .call => {
                // Sloppy code may write `f() = 1`; it calls f, then throws.
                try g.expr(n);
                try g.op(.pop);
                try g.throwError(.reference, "Invalid left-hand side in assignment");
                try g.op(.undef);
                return .{ .member = try g.nameKey(g.rt.empty_string) };
            },
            else => return .{ .pattern = n },
        }
    }

    /// this, home prototype.
    fn superBase(g: *Gen) Error!void {
        try g.load(try g.atom(".this"));
        try g.load(try g.atom(".home"));
        try g.op(.home_proto);
    }

    /// [operands] -> [operands value], for compound assignment.
    fn loadTarget(g: *Gen, t: *Target, pos: u32) Error!void {
        try g.line(pos);
        switch (t.*) {
            .fixed => |f| try g.load(f.name),
            .named => |name| try g.opName(.get_ref, name),
            .member => |k| {
                try g.op(.dup);
                try g.op32(.get_field, k);
            },
            .index => {
                try g.op(.to_key);
                try g.op8(.pick, 1);
                try g.op8(.pick, 1);
                try g.op(.get_elem);
            },
            .super => {
                try g.op(.to_propkey);
                try g.op8(.pick, 2);
                try g.op8(.pick, 2);
                try g.op8(.pick, 2);
                try g.op(.get_super);
            },
            .private => {
                try g.op8(.pick, 1);
                try g.op8(.pick, 1);
                try g.op(.get_private);
            },
            .pattern => unreachable,
        }
    }

    /// [operands value] -> [value].
    fn store(g: *Gen, t: Target, pos: u32) Error!void {
        try g.line(pos);
        switch (t) {
            .fixed => |f| switch (f.found.kind) {
                .constant, .import => {
                    // The uninitialized check comes before the constant check.
                    if (f.found.tdz) {
                        try g.load(f.name);
                        try g.op(.pop);
                    }
                    try g.opName(.throw_const, f.name);
                },
                .fn_name => if (g.func.kind.strict) try g.opName(.throw_const, f.name),
                else => {
                    const at = g.ops.items.len;
                    try g.op(.dup);
                    defer g.kept = .{ .dup = at, .end = g.ops.items.len };
                    switch (f.found.loc) {
                        .global => try g.opName(.put_global, f.name),
                        .local => |i| try g.op16(if (f.found.tdz) .put_loc_check else .put_loc, i),
                        .env => |e| try g.op1616(if (f.found.tdz) .put_env_check else .put_env, e.depth, e.slot),
                        else => try g.storeLoc(f.found.loc),
                    }
                },
            },
            .named => |name| try g.opName(.put_ref, name),
            .member => |k| try g.op32(.set_field, k),
            .index => try g.op(.set_elem),
            .super => try g.op(.set_super),
            .private => try g.op(.set_private),
            .pattern => |n| {
                try g.op(.dup);
                try g.destructure(n, .assign);
            },
        }
    }

    const Bind = enum { assign, init };

    /// Pop a value into a pattern or plain target.
    fn bindValue(g: *Gen, n: *Node, how: Bind) Error!void {
        switch (n.data) {
            .array_pattern, .object_pattern => try g.destructure(n, how),
            .ident => |name| if (how == .init) try g.initName(name) else {
                const f = g.lookup(name, null);
                if (f.loc == .dynamic or (f.loc == .global and g.func.kind.strict)) {
                    try g.opName(.resolve_name, name);
                    try g.op(.swap);
                    try g.opName(.put_ref, name);
                } else try g.store(.{ .fixed = .{ .name = name, .found = f } }, n.pos);
                try g.drop();
            },
            else => {
                const t = try g.target(n, false);
                if (t.size() == 1) try g.op(.swap) else if (t.size() != 0) try g.op8(.rotl, t.size() + 1);
                try g.store(t, n.pos);
                try g.drop();
            },
        }
    }

    /// [value] -> []: apply a default, then bind.
    fn bindElement(g: *Gen, n: *Node, t: Target, how: Bind) Error!void {
        const inner = if (n.data == .default) n.data.default.target else n;
        if (n.data == .default) {
            const l = try g.newLabel();
            try g.jump(.default_jmp, l);
            try g.named(n.data.default.value, if (inner.data == .ident) inner.data.ident else null);
            g.bind(l);
        }
        switch (t) {
            .pattern => |p| try g.destructure(p, how),
            .fixed => |f| {
                if (how == .init) try g.initName(f.name) else {
                    try g.store(t, inner.pos);
                    try g.drop();
                }
            },
            else => {
                try g.store(t, inner.pos);
                try g.op(.pop);
            },
        }
    }

    fn elementTarget(g: *Gen, n: *Node, how: Bind) Error!Target {
        const inner = switch (n.data) {
            .default => |d| d.target,
            .rest => |r| r,
            else => n,
        };
        if (how == .init and inner.data == .ident) {
            const f = g.lookup(inner.data.ident, null);
            if (f.loc == .dynamic) return g.nameTarget(inner.data.ident, false);
            return .{ .fixed = .{ .name = inner.data.ident, .found = f } };
        }
        return g.target(inner, false);
    }

    /// Pop a value and take it apart.
    fn destructure(g: *Gen, n: *Node, how: Bind) Error!void {
        try g.rt.checkStack();
        try g.line(n.pos);
        switch (n.data) {
            .array_pattern => |els| {
                try g.op(.get_iter);
                const fail = try g.newLabel();
                const done = try g.newLabel();
                try g.jump(.iter_protect, fail);
                try g.pushCtl(.iter);
                for (els) |e| {
                    const x = e orelse {
                        try g.op8(.iter_step, 0);
                        try g.op(.pop);
                        continue;
                    };
                    const t = try g.elementTarget(x, how);
                    try g.op8(if (x.data == .rest) .iter_rest else .iter_step, t.size());
                    try g.bindElement(x, t, how);
                }
                _ = g.ctl.pop();
                try g.op(.iter_unprotect);
                try g.op(.iter_close);
                try g.jump(.jmp, done);
                g.bind(fail);
                try g.op(.iter_close_throw);
                g.bind(done);
            },
            .object_pattern => |o| {
                try g.op(.require_object);
                // With a rest element every key is kept in a local for the final copy.
                var kept: std.ArrayList(u16) = .empty;
                for (o.props) |x| {
                    var key_local: ?u16 = null;
                    if (x.computed or o.rest != null) {
                        try g.propKey(x);
                        try g.op(.to_propkey);
                        const l = try g.newLocal(null);
                        try g.op16(.put_loc, l);
                        try kept.append(g.arena, l);
                        key_local = l;
                    }
                    const t = try g.elementTarget(x.value, how);
                    try g.op8(.pick, t.size());
                    if (key_local) |l| {
                        try g.op16(.get_loc, l);
                        try g.op(.get_elem);
                    } else try g.getStatic(x.key);
                    try g.bindElement(x.value, t, how);
                }
                if (o.rest) |r| {
                    const t = try g.elementTarget(r, how);
                    try g.op8(.pick, t.size());
                    if (kept.items.len > 60000) return g.tooMany("properties");
                    for (kept.items) |l| try g.op16(.get_loc, l);
                    try g.op16(.rest_object, @intCast(kept.items.len));
                    // [src rest]: keep the copy.
                    try g.op(.swap);
                    try g.op(.pop);
                    try g.bindElement(r, t, how);
                }
                try g.op(.pop);
            },
            else => try g.bindValue(n, how),
        }
    }

    /// [object] -> [value] for a literal key.
    fn getStatic(g: *Gen, key: *Node) Error!void {
        const k = try g.staticKey(key);
        try g.op32(.get_field, try g.siteKey(k));
    }

    fn staticKey(g: *Gen, key: *Node) Error!Key {
        return switch (key.data) {
            .string => |s| g.rt.toKeyString(s),
            .number => |x| g.rt.toKey(.{ .number = x }),
            else => unreachable,
        };
    }

    /// Push a property name: the computed expression or the literal.
    fn propKey(g: *Gen, x: ast.Property) Error!void {
        if (x.computed) return g.expr(x.key);
        switch (try g.staticKey(x.key)) {
            .string => |s| try g.constant(.{ .string = s }),
            .index => |i| try g.constant(.num(i)),
            .symbol => unreachable,
        }
    }

    // Expressions -------------------------------------------------------------------------

    fn isAnonymous(n: *Node) bool {
        return switch (n.data) {
            .function => |f| f.name == null,
            .class => |c| c.name == null,
            else => false,
        };
    }

    /// Evaluate, giving an anonymous function or class the name of its target.
    fn named(g: *Gen, n: *Node, name: ?*String) Error!void {
        if (name) |s| if (isAnonymous(n)) switch (n.data) {
            .function => |f| return g.closure(f, s),
            .class => |c| return g.class(c, s, false),
            else => {},
        };
        return g.expr(n);
    }

    fn isSimple(n: *Node) bool {
        return switch (n.data) {
            .number, .string, .null, .true, .false, .function, .regexp, .bigint => true,
            else => false,
        };
    }

    fn expr(g: *Gen, n: *Node) Error!void {
        try g.rt.checkStack();
        switch (n.data) {
            .ident => |name| {
                try g.line(n.pos);
                try g.load(name);
            },
            .number => |x| try g.numberConst(x),
            .string => |s| try g.constant(.{ .string = s }),
            .bigint => |b| try g.constant(.{ .bigint = b }),
            .regexp => |r| {
                try g.regexps.append(g.arena, .{ .source = r.source, .flags = r.flags, .program = r.program });
                try g.op32(.regexp, @intCast(g.regexps.items.len - 1));
            },
            .template => |t| {
                try g.constant(.{ .string = t.cooked[0].? });
                for (t.exprs, 1..) |e, i| {
                    try g.expr(e);
                    try g.op(.to_string);
                    try g.op(.add);
                    const s = t.cooked[i].?;
                    if (s.len != 0) {
                        try g.constant(.{ .string = s });
                        try g.op(.add);
                    }
                }
            },
            .tagged => |t| {
                try g.callee(t.tag);
                const n_chunks = t.quasi.raw.len;
                const cooked = try g.arena.alloc(Value, n_chunks);
                const raw = try g.arena.alloc(Value, n_chunks);
                for (cooked, raw, t.quasi.cooked, t.quasi.raw) |*c, *r, cs, rs| {
                    c.* = if (cs) |s| .{ .string = s } else .undefined;
                    r.* = .{ .string = rs };
                }
                try g.templates.append(g.arena, .{ .cooked = cooked, .raw = raw });
                try g.op32(.template, @intCast(g.templates.items.len - 1));
                for (t.quasi.exprs) |e| try g.expr(e);
                if (t.quasi.exprs.len >= 65535) return g.tooMany("template substitutions");
                try g.line(n.pos);
                try g.op16(.call, @intCast(t.quasi.exprs.len + 1));
            },
            .null => try g.op(.null),
            .true => try g.op(.true),
            .false => try g.op(.false),
            .this => {
                try g.line(n.pos);
                try g.load(try g.atom(".this"));
            },
            .new_target => try g.load(try g.atom(".newtarget")),
            .import_meta => try g.op(.import_meta),
            .array => |els| try g.arrayLiteral(els),
            .object => |props| try g.objectLiteral(props),
            .function => |f| try g.closure(f, null),
            .class => |c| try g.class(c, null, false),
            .unary => |u| try g.unary(n, u.op, u.arg),
            .update => |u| {
                try g.update(u.arg, u.inc, u.prefix);
            },
            .binary => |b| {
                try g.expr(b.left);
                try g.expr(b.right);
                try g.line(n.pos);
                try g.op(b.op);
            },
            .logical => |l| {
                const end = try g.newLabel();
                try g.expr(l.left);
                try g.jump(logicJump(l.op), end);
                try g.expr(l.right);
                g.bind(end);
            },
            .assign => |a| try g.assign(n, a.kind, a.op, a.target, a.value),
            .cond => |c| {
                const other = try g.newLabel();
                const end = try g.newLabel();
                try g.expr(c.cond);
                try g.jump(.jf, other);
                try g.expr(c.then);
                try g.jump(.jmp, end);
                g.bind(other);
                try g.expr(c.other);
                g.bind(end);
            },
            .call => {
                const l = try g.newLabel();
                try g.chain(n, l, false);
                std.debug.assert(l.uses.items.len == 0);
            },
            .new => |c| {
                try g.expr(c.callee);
                try g.op(.dup);
                if (hasSpread(c.args)) {
                    try g.spreadArgs(c.args);
                    try g.line(n.pos);
                    try g.op(.new_spread);
                } else {
                    for (c.args) |a| try g.expr(a);
                    try g.line(n.pos);
                    try g.op16(.new, @intCast(c.args.len));
                }
            },
            .member, .index, .private_member => {
                const l = try g.newLabel();
                try g.chain(n, l, false);
            },
            .private_in => |p| {
                try g.expr(p.right);
                try g.load(p.name);
                try g.line(n.pos);
                try g.op(.has_private);
            },
            .chain => |c| {
                const l = try g.newLabel();
                try g.chain(c, l, false);
                g.bind(l);
            },
            .seq => |list| for (list, 0..) |e, i| {
                if (i + 1 != list.len) try g.effect(e) else try g.expr(e);
            },
            .yield => |y| {
                if (y.delegate) return g.yieldStar(y.arg.?);
                if (y.arg) |a| try g.expr(a) else try g.op(.undef);
                try g.line(n.pos);
                if (g.func.kind.is_async) try g.op(.await);
                try g.yieldValue();
            },
            .await => |a| {
                try g.expr(a);
                try g.line(n.pos);
                try g.op(.await);
            },
            .import_call => |c| {
                try g.expr(c.spec);
                if (c.options) |o| try g.expr(o) else try g.op(.undef);
                try g.line(n.pos);
                try g.op(.import_call);
            },
            .super, .spread, .private_name => return g.rt.throwSyntax(try g.sh.source.view(g.rt), n.pos, "Unexpected token", .{}),
            else => return g.rt.throwSyntax(try g.sh.source.view(g.rt), n.pos, "Invalid expression", .{}),
        }
    }

    fn logicJump(o: ast.AssignOp) Op {
        return switch (o) {
            .@"and" => .and_jmp,
            .@"or" => .or_jmp,
            else => .coalesce_jmp,
        };
    }

    fn update(g: *Gen, arg: *Node, inc: bool, prefix: bool) Error!void {
        var t = try g.target(arg, false);
        try g.loadTarget(&t, arg.pos);
        if (!prefix) {
            try g.op(.to_numeric);
            try g.op(.dup);
            try g.sink(t.size() + 1);
        }
        try g.op(if (inc) .inc else .dec);
        try g.store(t, arg.pos);
        if (!prefix) try g.drop();
    }

    fn assign(g: *Gen, n: *Node, kind: ast.AssignOp, o: Op, tn: *Node, value: *Node) Error!void {
        var t = try g.target(tn, isSimple(value));
        const name: ?*String = if (tn.data == .ident and !tn.paren) tn.data.ident else null;
        switch (kind) {
            .assign => {
                try g.named(value, name);
                try g.store(t, tn.pos);
            },
            .op => {
                try g.loadTarget(&t, tn.pos);
                try g.expr(value);
                try g.line(n.pos);
                try g.op(o);
                try g.store(t, tn.pos);
            },
            else => {
                const short = try g.newLabel();
                try g.loadTarget(&t, tn.pos);
                try g.jump(logicJump(kind), short);
                try g.named(value, name);
                try g.store(t, tn.pos);
                if (t.size() == 0) {
                    g.bind(short);
                } else {
                    const end = try g.newLabel();
                    try g.jump(.jmp, end);
                    g.bind(short);
                    try g.sink(t.size());
                    for (0..t.size()) |_| try g.op(.pop);
                    g.bind(end);
                }
            },
        }
    }

    fn unary(g: *Gen, n: *Node, o: ast.UnaryOp, arg: *Node) Error!void {
        switch (o) {
            .typeof => {
                if (arg.data == .ident) {
                    const f = g.lookup(arg.data.ident, null);
                    switch (f.loc) {
                        .global => {
                            try g.opName(.get_global_typeof, arg.data.ident);
                            return g.op(.typeof);
                        },
                        .dynamic => {
                            try g.opName(.get_name_typeof, arg.data.ident);
                            return g.op(.typeof);
                        },
                        else => {},
                    }
                }
                try g.expr(arg);
                try g.op(.typeof);
            },
            .void => {
                try g.expr(arg);
                try g.op(.pop);
                try g.op(.undef);
            },
            .delete => try g.delete(n, arg),
            else => {
                // Fold negative literals.
                if (o == .neg and arg.data == .number) return g.numberConst(-arg.data.number);
                try g.expr(arg);
                try g.line(n.pos);
                try g.op(switch (o) {
                    .neg => .neg,
                    .plus => .plus,
                    .not => .not,
                    else => .bit_not,
                });
            },
        }
    }

    fn delete(g: *Gen, n: *Node, arg: *Node) Error!void {
        switch (arg.data) {
            .ident => |name| {
                const f = g.lookup(name, null);
                switch (f.loc) {
                    .global, .dynamic => try g.opName(.delete_name, name),
                    else => try g.op(.false),
                }
            },
            .member, .index => try g.deleteMember(n, arg, null),
            .chain => |c| {
                if (c.data != .member and c.data != .index) {
                    try g.expr(arg);
                    try g.op(.pop);
                    return g.op(.true);
                }
                const short = try g.newLabel();
                const end = try g.newLabel();
                try g.deleteMember(n, c, short);
                try g.jump(.jmp, end);
                g.bind(short);
                try g.op(.pop);
                try g.op(.true);
                g.bind(end);
            },
            else => {
                try g.expr(arg);
                try g.op(.pop);
                try g.op(.true);
            },
        }
    }

    fn deleteMember(g: *Gen, n: *Node, m: *Node, short: ?*Label) Error!void {
        const object = if (m.data == .member) m.data.member.object else m.data.index.object;
        const optional = if (m.data == .member) m.data.member.optional else m.data.index.optional;
        if (object.data == .super) {
            // `this` is read (and may be uninitialized) before the reference is refused.
            try g.load(try g.atom(".this"));
            if (m.data == .index) {
                try g.expr(m.data.index.index);
                try g.op(.pop);
            }
            try g.op(.pop);
            try g.throwError(.reference, "Unsupported reference to 'super'");
            // Unreachable, but the stack must balance.
            return g.op(.undef);
        }
        if (short) |l| {
            try g.chain(object, l, false);
            if (optional) try g.jump(.opt_chain, l);
        } else try g.expr(object);
        if (m.data == .member) {
            try g.constant(.{ .string = m.data.member.name });
        } else try g.expr(m.data.index.index);
        try g.line(n.pos);
        try g.op(.delete_elem);
    }

    fn hasSpread(args: []*Node) bool {
        if (args.len > 60000) return true;
        for (args) |a| if (a.data == .spread) return true;
        return false;
    }

    /// Push an array of the argument values.
    fn spreadArgs(g: *Gen, args: []*Node) Error!void {
        try g.op32(.new_array, 0);
        for (args) |a| {
            if (a.data == .spread) {
                try g.expr(a.data.spread);
                try g.op(.arr_spread);
            } else {
                try g.expr(a);
                try g.op(.arr_push);
            }
        }
    }

    /// Push the function and the `this` value of a call.
    fn callee(g: *Gen, n: *Node) Error!void {
        switch (n.data) {
            .ident => |name| {
                try g.line(n.pos);
                if (g.lookup(name, null).loc == .dynamic) return g.opName(.get_name_this, name);
                try g.load(name);
                try g.op(.undef);
            },
            .member, .index, .private_member => {
                const l = try g.newLabel();
                try g.chain(n, l, true);
            },
            .chain => |c| {
                // `(a?.b)()` keeps its `this`; `a?.b()` never gets here.
                const short = try g.newLabel();
                const end = try g.newLabel();
                switch (c.data) {
                    .member, .index, .private_member => try g.chain(c, short, true),
                    else => {
                        try g.chain(c, short, false);
                        try g.op(.undef);
                    },
                }
                try g.jump(.jmp, end);
                g.bind(short);
                try g.op(.undef);
                g.bind(end);
            },
            else => {
                try g.expr(n);
                try g.op(.undef);
            },
        }
    }

    /// A member or call chain. A nullish `?.` base jumps to `short` with undefined in place
    /// of the base. With `keep_this` the result is [function, this].
    fn chain(g: *Gen, n: *Node, short: *Label, keep_this: bool) Error!void {
        try g.rt.checkStack();
        switch (n.data) {
            .member => |m| {
                if (m.object.data == .super) {
                    try g.superBase();
                    try g.constant(.{ .string = m.name });
                    return g.superGet(keep_this);
                }
                try g.chainBase(m.object, short, m.optional);
                try g.line(n.pos);
                try g.op32(if (keep_this) .get_method else .get_field, try g.siteKey(try g.rt.toKeyString(m.name)));
            },
            .index => |m| {
                if (m.object.data == .super) {
                    try g.load(try g.atom(".this"));
                    try g.expr(m.index);
                    try g.load(try g.atom(".home"));
                    try g.op(.home_proto);
                    try g.op(.swap);
                    return g.superGet(keep_this);
                }
                try g.chainBase(m.object, short, m.optional);
                try g.expr(m.index);
                try g.line(n.pos);
                try g.op(if (keep_this) .get_elem_method else .get_elem);
            },
            .private_member => |m| {
                try g.chainBase(m.object, short, m.optional);
                if (keep_this) try g.op(.dup);
                try g.load(m.name);
                try g.line(n.pos);
                try g.op(.get_private);
                if (keep_this) try g.op(.swap);
            },
            .call => |c| {
                if (c.callee.data == .super) return g.superCall(n, c.args);
                const is_eval = c.callee.data == .ident and !c.optional and
                    c.callee.data.ident == g.rt.atom(.eval);
                switch (c.callee.data) {
                    .member, .index, .private_member => {
                        if (c.callee.paren) try g.callee(c.callee) else try g.chain(c.callee, short, true);
                    },
                    .call => {
                        try g.chain(c.callee, short, false);
                        try g.op(.undef);
                    },
                    else => try g.callee(c.callee),
                }
                if (c.optional) try g.jump(.opt_chain_call, short);
                if (hasSpread(c.args)) {
                    try g.spreadArgs(c.args);
                    try g.line(n.pos);
                    if (is_eval) try g.op1616(.eval_spread, 0, try g.evalContext()) else try g.op(.call_spread);
                } else {
                    for (c.args) |a| try g.expr(a);
                    try g.line(n.pos);
                    const argc: u16 = @intCast(c.args.len);
                    if (is_eval) try g.op1616(.eval_call, argc, try g.evalContext()) else try g.op16(.call, argc);
                }
            },
            else => try g.expr(n),
        }
    }

    fn chainBase(g: *Gen, object: *Node, short: *Label, optional: bool) Error!void {
        // Parentheses end a chain, but `.chain` nodes already carry their own label.
        try g.chain(object, short, false);
        if (optional) try g.jump(.opt_chain, short);
    }

    /// [this base key] -> [value], or [function this].
    fn superGet(g: *Gen, keep_this: bool) Error!void {
        if (keep_this) {
            try g.op8(.pick, 2);
            try g.op8(.rotr, 4);
            try g.op(.get_super);
            try g.op(.swap);
        } else try g.op(.get_super);
    }

    fn superCall(g: *Gen, n: *Node, args: []*Node) Error!void {
        const this_name = try g.atom(".this");
        try g.load(try g.atom(".func"));
        try g.op(.super_ctor);
        try g.load(try g.atom(".newtarget"));
        if (hasSpread(args)) {
            try g.spreadArgs(args);
            try g.line(n.pos);
            try g.op(.new_spread);
        } else {
            for (args) |a| try g.expr(a);
            try g.line(n.pos);
            try g.op16(.new, @intCast(args.len));
        }
        const f = g.lookup(this_name, null);
        switch (f.loc) {
            .local => |i| try g.op16(.get_loc, i),
            .env => |e| try g.op1616(.get_env, e.depth, e.slot),
            else => {
                // Inside eval: the binding is found by name.
                try g.opName(.bind_this, this_name);
                return g.initFields();
            },
        }
        try g.op(.check_unbound);
        try g.op(.dup);
        try g.storeLoc(f.loc);
        try g.initFields();
    }

    /// [this] -> [this] after running the active function's field initializers.
    fn initFields(g: *Gen) Error!void {
        try g.load(try g.atom(".func"));
        try g.op(.swap);
        try g.op(.run_fields);
    }

    fn evalContext(g: *Gen) Error!u16 {
        var f = g;
        // Arrow functions pass through to the function that gives them `this`.
        while (f.func.kind.arrow) f = f.parent orelse break;
        const outermost = f.parent == null;
        const k = f.func.kind;
        const outer = g.sh.opts.eval;
        const ctx: bytecode.EvalContext = if (outermost) .{
            .strict = g.func.kind.strict,
            .new_target = outer.new_target,
            .super_prop = outer.super_prop,
            .super_call = outer.super_call,
            .in_field = outer.in_field,
        } else .{
            .strict = g.func.kind.strict,
            .new_target = true,
            .super_prop = k.method or k.class_constructor,
            .super_call = k.derived,
            .in_field = k.class_fields or f.func.is_static_block,
        };
        if (g.evals.items.len >= 65535) return g.tooMany("eval calls");
        try g.evals.append(g.arena, ctx);
        return @intCast(g.evals.items.len - 1);
    }

    fn arrayLiteral(g: *Gen, els: []?*Node) Error!void {
        const chunk = 1024;
        var i: usize = 0;
        while (i < els.len and i < chunk) : (i += 1) {
            const e = els[i] orelse break;
            if (e.data == .spread) break;
            try g.expr(e);
        }
        try g.op32(.new_array, @intCast(i));
        for (els[i..]) |e| {
            const x = e orelse {
                try g.op(.arr_hole);
                continue;
            };
            if (x.data == .spread) {
                try g.expr(x.data.spread);
                try g.line(x.pos);
                try g.op(.arr_spread);
            } else {
                try g.expr(x);
                try g.op(.arr_push);
            }
        }
    }

    fn objectLiteral(g: *Gen, props: []ast.Property) Error!void {
        try g.op(.new_object);
        for (props) |x| switch (x.kind) {
            .spread => {
                try g.expr(x.value);
                try g.op(.copy_data);
            },
            .proto => {
                try g.expr(x.value);
                try g.op(.set_proto_lit);
            },
            .init, .shorthand => {
                if (x.computed) {
                    try g.expr(x.key);
                    try g.op(.to_propkey);
                    if (isAnonymous(x.value)) {
                        try g.computedNamed(x.value);
                    } else try g.expr(x.value);
                    try g.op(.def_elem);
                } else {
                    const k = try g.staticKey(x.key);
                    if (isAnonymous(x.value)) try g.named(x.value, try g.rt.keyToString(k)) else try g.expr(x.value);
                    try g.op32(.def_field, try g.siteKey(k));
                }
            },
            .method, .get, .set => {
                const f = x.value.data.function;
                try g.methodDef(x.key, x.computed, f, x.kind, true);
            },
        };
    }

    /// [key] -> [key value]: an anonymous function or class named after the key.
    fn computedNamed(g: *Gen, n: *Node) Error!void {
        switch (n.data) {
            .class => |c| try g.class(c, null, true),
            .function => |f| {
                try g.closure(f, null);
                try g.op8(.fn_name, 0);
            },
            else => unreachable,
        }
    }

    /// [object] -> [object] with a method, getter or setter defined.
    fn methodDef(g: *Gen, key: *Node, computed: bool, f: *Function, kind: ast.PropKind, enumerable: bool) Error!void {
        const which: u8 = switch (kind) {
            .get => 1,
            .set => 2,
            else => 0,
        };
        if (computed) {
            try g.expr(key);
            try g.op(.to_propkey);
            try g.closure(f, null);
            try g.op8(.fn_name, which);
        } else {
            const k = try g.staticKey(key);
            try g.constant(try g.rt.keyToValue(k));
            try g.closure(f, try g.prefixed(which, try g.rt.keyToString(k)));
        }
        try g.op8(.def_method, which + @as(u8, if (enumerable) 4 else 0));
    }

    fn prefixed(g: *Gen, which: u8, name: *String) Error!*String {
        if (which == 0) return name;
        const p = try string.fromLatin1(g.rt, if (which == 1) "get " else "set ");
        return string.concat(g.rt, p, name);
    }

    fn closure(g: *Gen, f: *Function, name: ?*String) Error!void {
        const code = try function(g.sh, g, f, name orelse f.name orelse g.rt.empty_string);
        try g.codes.append(g.arena, code);
        try g.op32(.closure, @intCast(g.codes.items.len - 1));
    }

    // Classes -----------------------------------------------------------------------------

    /// Push the class. `computed`: the key naming it is on top of the stack and stays there.
    fn class(g: *Gen, c: *ast.Class, name: ?*String, computed: bool) Error!void {
        try g.rt.checkStack();
        const s = c.scope;
        try g.enterScope(c.name_scope);
        if (c.heritage) |h| {
            try g.expr(h);
        } else try g.op(.undef);
        try g.enterScope(s);
        for (s.vars.keys(), s.vars.values()) |k, x| {
            if (x.kind == .internal and k.flat().at(0) == '#') {
                try g.opName(.new_private, k);
                try g.initName(k);
            }
        }
        const cname = name orelse c.name orelse g.rt.empty_string;
        const code = if (c.constructor) |f| blk: {
            f.pos = c.pos;
            f.end = c.end;
            break :blk try function(g.sh, g, f, cname);
        } else try g.defaultConstructor(c, cname);
        try g.codes.append(g.arena, code);
        try g.line(c.pos);
        try g.op832(.define_class, @intFromBool(c.heritage != null), @intCast(g.codes.items.len - 1));
        if (computed) {
            // [key ctor proto]
            try g.op8(.pick, 2);
            try g.op8(.pick, 2);
            try g.op8(.fn_name, 0);
            try g.op(.pop);
            try g.op(.pop);
        }
        // [ctor proto]
        for (c.elements) |e| {
            if (e.kind == .static_block) continue;
            const key = e.key.?;
            if (e.kind == .field) {
                if (e.computed) {
                    try g.expr(key);
                    try g.op(.to_propkey);
                    try g.initName(e.key_var.?);
                }
                continue;
            }
            const f = e.value.?.data.function;
            const kind: ast.PropKind = switch (e.kind) {
                .get => .get,
                .set => .set,
                else => .method,
            };
            if (e.is_static) try g.op(.swap);
            if (key.data == .private_name and !e.computed) {
                try g.op(.dup);
                const which: u8 = if (kind == .get) 1 else if (kind == .set) 2 else 0;
                try g.closure(f, try g.prefixed(which, key.data.private_name));
                try g.op(.set_home);
                try g.initName(e.key_var.?);
            } else try g.methodDef(key, e.computed, f, kind, false);
            if (e.is_static) try g.op(.swap);
        }
        if (c.name) |n| {
            try g.op8(.pick, 1);
            try g.initName(n);
        }
        if (c.fields) |f| {
            // [ctor proto] -> [ctor proto]
            try g.op(.dup);
            try g.closure(f, null);
            try g.op(.set_home);
            try g.op8(.rotl, 3);
            try g.op(.swap);
            try g.op(.set_fields);
            try g.op(.swap);
        }
        try g.op(.pop);
        if (c.statics) |f| {
            try g.op(.dup);
            try g.op(.dup);
            try g.closure(f, null);
            try g.op(.set_home);
            try g.op(.swap);
            try g.op16(.call, 0);
            try g.op(.pop);
        }
        try g.leaveScope(s);
        try g.leaveScope(c.name_scope);
    }

    fn defaultConstructor(g: *Gen, c: *ast.Class, name: *String) Error!*Code {
        const f = try g.arena.create(Function);
        f.* = .{ .pos = c.pos, .end = c.end, .kind = .{ .class_constructor = true, .derived = c.heritage != null, .strict = true } };
        const s = try g.arena.create(Scope);
        s.* = .{ .kind = .function, .parent = c.scope, .func = f };
        f.scope = s;
        f.body_scope = s;
        f.default_ctor = true;
        return function(g.sh, g, f, name);
    }

    /// Body of the function that installs private methods and runs field initializers.
    fn classFields(g: *Gen) Error!void {
        const this_name = try g.atom(".this");
        for (g.func.elements.items) |e| {
            if (e.kind == .field or e.kind == .static_block) continue;
            try g.load(this_name);
            try g.load(e.key.?.data.private_name);
            try g.load(e.key_var.?);
            try g.op8(.def_private, switch (e.kind) {
                .get => 2,
                .set => 3,
                else => 1,
            });
            try g.op(.pop);
        }
        for (g.func.elements.items) |e| switch (e.kind) {
            .field => {
                const key = e.key.?;
                try g.line(key.pos);
                try g.load(this_name);
                if (key.data == .private_name and !e.computed) {
                    try g.load(key.data.private_name);
                    if (e.value) |x| try g.named(x, key.data.private_name) else try g.op(.undef);
                    try g.op8(.def_private, 0);
                } else if (e.computed) {
                    try g.load(e.key_var.?);
                    if (e.value) |x| {
                        if (isAnonymous(x)) try g.computedNamed(x) else try g.expr(x);
                    } else try g.op(.undef);
                    try g.op(.def_elem);
                } else {
                    const k = try g.staticKey(key);
                    if (e.value) |x| try g.named(x, try g.rt.keyToString(k)) else try g.op(.undef);
                    try g.op32(.def_field, try g.siteKey(k));
                }
                try g.op(.pop);
            },
            .static_block => {
                try g.load(try g.atom(".home"));
                try g.closure(e.value.?.data.function, null);
                try g.op(.set_home);
                try g.load(this_name);
                try g.op16(.call, 0);
                try g.op(.pop);
            },
            else => {},
        };
    }

    // Generators --------------------------------------------------------------------------

    fn emitYield(g: *Gen, on_return: *Label, on_throw: ?*Label) Error!void {
        on_return.depth = g.depth;
        try g.ops.append(g.arena, @intFromEnum(Op.yield));
        try g.labelRef(on_return);
        if (on_throw) |l| {
            l.depth = g.depth;
            try g.labelRef(l);
        } else try g.put(u32, bytecode.no_label);
    }

    /// [value] -> [received]
    fn yieldValue(g: *Gen) Error!void {
        const ret = try g.newLabel();
        const next = try g.newLabel();
        try g.emitYield(ret, null);
        try g.jump(.jmp, next);
        g.bind(ret);
        if (g.func.kind.is_async) try g.op(.await);
        try g.returnValue();
        g.bind(next);
    }

    fn yieldStar(g: *Gen, arg: *Node) Error!void {
        const is_async = g.func.kind.is_async;
        try g.expr(arg);
        try g.line(arg.pos);
        try g.op(if (is_async) .get_async_iter else .get_iter);
        try g.op(.undef);
        // [iter next done received]
        const loop = try g.newLabel();
        const check = try g.newLabel();
        const finished = try g.newLabel();
        const on_return = try g.newLabel();
        const on_throw = try g.newLabel();
        const no_throw = try g.newLabel();
        const no_return = try g.newLabel();
        const returned = try g.newLabel();
        const do_return = try g.newLabel();
        const end = try g.newLabel();
        g.bind(loop);
        try g.op(.iter_send);
        if (is_async) try g.op(.await);
        g.bind(check);
        // [iter next done result]
        try g.op(.check_iter_result);
        try g.jump(.iter_done_jmp, finished);
        if (is_async) try g.op(.iter_value);
        try g.emitYield(on_return, on_throw);
        try g.jump(.jmp, loop);

        g.bind(on_throw);
        try g.jump(.iter_call_throw, no_throw);
        if (is_async) try g.op(.await);
        try g.jump(.jmp, check);
        g.bind(no_throw);
        try g.op(.pop);
        if (is_async) try g.asyncClose() else try g.op(.iter_close);
        try g.throwError(.type, "The iterator does not provide a 'throw' method");
        // Unreachable; rebalance for the code that follows.

        g.bind(on_return);
        if (is_async) {
            // The value given to return() is awaited; a rejection counts as a throw.
            const rejected = try g.newLabel();
            const t = try g.newLocal(null);
            try g.op16(.put_loc, t);
            try g.jump(.push_handler, rejected);
            try g.op16(.get_loc, t);
            try g.op(.await);
            try g.op16(.put_loc, t);
            try g.op(.pop_handler);
            try g.op16(.get_loc, t);
            const cont = try g.newLabel();
            try g.jump(.jmp, cont);
            g.bind(rejected);
            try g.jump(.jmp, on_throw);
            g.bind(cont);
        }
        try g.jump(.iter_call_return, no_return);
        if (is_async) try g.op(.await);
        try g.op(.check_iter_result);
        try g.jump(.iter_done_jmp, returned);
        if (is_async) try g.op(.iter_value);
        try g.emitYield(on_return, on_throw);
        try g.jump(.jmp, loop);
        g.bind(no_return);
        if (is_async) try g.op(.await);
        try g.jump(.jmp, do_return);
        g.bind(returned);
        g.bind(do_return);
        try g.dropUnder(3);
        try g.returnValue();

        g.bind(finished);
        try g.dropUnder(3);
        g.bind(end);
    }

    /// [x1..xn value] -> [value]
    fn dropUnder(g: *Gen, n: u8) Error!void {
        try g.op8(.rotr, n + 1);
        for (0..n) |_| try g.op(.pop);
    }

    /// [iter next done] -> []: close an async iterator after a normal or return completion.
    fn asyncClose(g: *Gen) Error!void {
        const skip = try g.newLabel();
        try g.op8(.aiter_return, 0);
        try g.jump(.jf, skip);
        try g.op(.await);
        try g.op(.check_iter_result);
        g.bind(skip);
        for (0..4) |_| try g.op(.pop);
    }

    /// [iter next done exception] -> throw: closing ignores its own errors.
    fn asyncCloseThrow(g: *Gen) Error!void {
        const exc = try g.newLocal(null);
        const tmp = try g.newLocal(null);
        const skip = try g.newLabel();
        const ignore = try g.newLabel();
        const rethrow = try g.newLabel();
        try g.op16(.put_loc, exc);
        try g.op8(.aiter_return, 1);
        try g.jump(.jf, skip);
        try g.op16(.put_loc, tmp);
        try g.jump(.push_handler, ignore);
        try g.op16(.get_loc, tmp);
        try g.op(.await);
        try g.op(.pop);
        try g.op(.pop_handler);
        try g.op(.undef);
        try g.jump(.jmp, rethrow);
        g.bind(ignore);
        g.bind(skip);
        g.bind(rethrow);
        for (0..4) |_| try g.op(.pop);
        try g.op16(.get_loc, exc);
        try g.op(.throw);
    }

    // Leaving constructs ------------------------------------------------------------------

    /// Emit the clean-up for leaving control entry `c`. The entry stays on the list: other
    /// paths still run inside it.
    fn unwind(g: *Gen, e: Entry) Error!void {
        switch (e.c) {
            .break_to, .continue_to, .env => {},
            else => if (g.depth > e.depth) try g.op32(.cut, e.depth),
        }
        switch (e.c) {
            .break_to, .continue_to => {},
            .env => try g.op(.pop_env),
            .stack => |n| for (0..n) |_| try g.op(.pop),
            .handler => try g.op(.pop_handler),
            .finally => |l| {
                try g.op(.pop_handler);
                try g.op(.undef);
                try g.jump(.gosub, l);
                try g.op(.pop);
            },
            .iter => {
                try g.op(.iter_unprotect);
                try g.op(.iter_close);
            },
            .async_iter => {
                try g.op(.iter_unprotect);
                try g.asyncClose();
            },
        }
    }

    /// [value] -> return it, running every enclosing clean-up first.
    fn returnValue(g: *Gen) Error!void {
        const items = g.ctl.items;
        var plain = true;
        for (items) |e| switch (e.c) {
            .break_to, .continue_to, .env => {},
            else => plain = false,
        };
        const depth = g.depth;
        defer g.depth = depth -| 1;
        if (!plain) {
            while (g.ret_locals.items.len <= g.finally_depth) try g.ret_locals.append(g.arena, try g.newLocal(null));
            const l = g.ret_locals.items[g.finally_depth];
            try g.op16(.put_loc, l);
            const saved = try g.arena.dupe(Entry, items);
            var i = saved.len;
            while (i > 0) {
                i -= 1;
                // While a clean-up runs, only the constructs outside it are active.
                g.ctl.shrinkRetainingCapacity(i);
                try g.unwind(saved[i]);
            }
            g.ctl.clearRetainingCapacity();
            try g.ctl.appendSlice(g.arena, saved);
            try g.op16(.get_loc, l);
        }
        if (g.func.kind.derived) {
            const l = try g.newLabel();
            try g.jump(.ctor_result, l);
            try g.op(.ret_value);
            g.bind(l);
            try g.op(.leave_realm);
            // The environment may already be popped; `.this` is then found by depth from here.
            try g.loadThisAfterUnwind(plain);
        }
        try g.op(.ret_value);
    }

    /// `.this` of a derived constructor once `returnValue` has popped every environment
    /// (or none, when it had nothing to clean up).
    fn loadThisAfterUnwind(g: *Gen, plain: bool) Error!void {
        const name = try g.atom(".this");
        if (plain) return g.load(name);
        const x = g.func.scope.vars.getPtr(name).?;
        switch (x.loc) {
            .local => |i| try g.op16(.get_loc_check, i),
            // The function's own environment was popped too: read it through the frame.
            .env => |slot| try g.op16(.get_this_env, slot),
            else => unreachable,
        }
    }

    fn jumpOut(g: *Gen, is_break: bool, name: ?*String) Error!void {
        const saved = try g.arena.dupe(Entry, g.ctl.items);
        const depth = g.depth;
        defer g.depth = depth;
        var i = saved.len;
        const dest: *Label = while (i > 0) {
            i -= 1;
            switch (saved[i].c) {
                .break_to => |b| if (is_break) {
                    if (name) |n| {
                        if (std.mem.indexOfScalar(*String, b.names, n) != null) break b.label;
                    } else if (!b.plain) break b.label;
                },
                .continue_to => |c| if (!is_break) {
                    if (name) |n| {
                        if (std.mem.indexOfScalar(*String, c.names, n) != null) break c.label;
                    } else break c.label;
                },
                else => {},
            }
            g.ctl.shrinkRetainingCapacity(i);
            try g.unwind(saved[i]);
        } else unreachable; // The parser checked every label.
        g.ctl.clearRetainingCapacity();
        try g.ctl.appendSlice(g.arena, saved);
        try g.jump(.jmp, dest);
    }

    // Statements --------------------------------------------------------------------------

    fn setCompletion(g: *Gen) Error!void {
        if (g.completion) |l| {
            try g.op(.undef);
            try g.op16(.put_loc, l);
        }
    }

    fn statements(g: *Gen, list: []*Node) Error!void {
        for (list) |n| try g.statement(n);
    }

    fn takeLabels(g: *Gen) Error![]const *String {
        const l = try g.arena.dupe(*String, g.pending_labels.items);
        g.pending_labels.clearRetainingCapacity();
        return l;
    }

    fn statement(g: *Gen, n: *Node) Error!void {
        try g.rt.checkStack();
        try g.line(n.pos);
        switch (n.data) {
            .@"for", .for_in, .for_of, .@"while", .do_while, .labeled => {},
            else => g.pending_labels.clearRetainingCapacity(),
        }
        switch (n.data) {
            .expr => |e| {
                if (g.completion) |l| {
                    try g.expr(e);
                    try g.op16(.put_loc, l);
                } else try g.effect(e);
            },
            .empty, .debugger => {},
            .block => |b| {
                try g.enterScope(b.scope);
                try g.instantiateFunctions(b.scope);
                try g.statements(b.body);
                try g.leaveScope(b.scope);
            },
            .var_decl => |d| for (d.decls) |x| try g.declarator(d.kind, x),
            .function_decl => |d| if (d.annexb) try g.annexB(d.func.name.?),
            .class_decl => |c| {
                try g.class(c, null, false);
                try g.initName(c.name.?);
            },
            .export_default => |e| {
                try g.named(e, g.rt.atom(.default));
                try g.initName(g.rt.atom(.@"*default*"));
            },
            .@"return" => |e| {
                if (e) |x| try g.expr(x) else try g.op(.undef);
                if (g.func.kind.is_async and g.func.kind.generator and e != null) try g.op(.await);
                try g.returnValue();
            },
            .throw => |e| {
                try g.expr(e);
                try g.line(n.pos);
                try g.op(.throw);
            },
            .@"if" => |s| {
                const other = try g.newLabel();
                const end = try g.newLabel();
                try g.expr(s.cond);
                try g.setCompletion();
                try g.jump(.jf, other);
                try g.statement(s.then);
                if (s.other) |o| {
                    try g.jump(.jmp, end);
                    g.bind(other);
                    try g.statement(o);
                    g.bind(end);
                } else g.bind(other);
            },
            .@"while" => |s| {
                const names = try g.takeLabels();
                const cont = try g.newLabel();
                const end = try g.newLabel();
                try g.setCompletion();
                try g.pushLoop(names, cont, end);
                g.bind(cont);
                try g.expr(s.cond);
                try g.jump(.jf, end);
                try g.statement(s.body);
                try g.jump(.jmp, cont);
                g.bind(end);
                g.popCtl(2);
            },
            .do_while => |s| {
                const names = try g.takeLabels();
                const top = try g.newLabel();
                const cont = try g.newLabel();
                const end = try g.newLabel();
                try g.setCompletion();
                try g.pushLoop(names, cont, end);
                g.bind(top);
                try g.statement(s.body);
                g.bind(cont);
                try g.expr(s.cond);
                try g.jump(.jt, top);
                g.bind(end);
                g.popCtl(2);
            },
            .@"for" => |s| {
                const names = try g.takeLabels();
                const top = try g.newLabel();
                const cont = try g.newLabel();
                const end = try g.newLabel();
                try g.enterScope(s.scope);
                if (s.init) |i| switch (i.data) {
                    .expr => |e| {
                        try g.effect(e);
                    },
                    else => try g.statement(i),
                };
                try g.setCompletion();
                // `const` bindings cannot change, so only `let` needs a copy per iteration.
                const copies = s.scope.has_env;
                if (copies) try g.op(.copy_env);
                try g.pushLoop(names, cont, end);
                g.bind(top);
                if (s.cond) |c| {
                    try g.expr(c);
                    try g.jump(.jf, end);
                }
                try g.statement(s.body);
                g.bind(cont);
                if (copies) try g.op(.copy_env);
                if (s.update) |u| {
                    try g.effect(u);
                }
                try g.jump(.jmp, top);
                g.bind(end);
                g.popCtl(2);
                try g.leaveScope(s.scope);
            },
            .for_in => |s| try g.forIn(s.scope, s.left, s.right, s.body),
            .for_of => |s| try g.forOf(s.scope, s.left, s.right, s.body, s.is_await),
            .@"break" => |name| try g.jumpOut(true, name),
            .@"continue" => |name| try g.jumpOut(false, name),
            .labeled => |l| {
                const end = try g.newLabel();
                try g.pending_labels.append(g.arena, l.label);
                const names = try g.arena.dupe(*String, &.{l.label});
                try g.pushCtl(.{ .break_to = .{ .label = end, .names = names, .plain = true } });
                try g.statement(l.body);
                g.popCtl(1);
                g.bind(end);
                g.pending_labels.clearRetainingCapacity();
            },
            .@"try" => |s| try g.tryStatement(s.block, s.param, s.catch_scope, s.handler, s.finalizer),
            .@"switch" => |s| {
                const disc = try g.newLocal(null);
                const end = try g.newLabel();
                try g.expr(s.disc);
                try g.op16(.put_loc, disc);
                try g.setCompletion();
                try g.enterScope(s.scope);
                try g.instantiateFunctions(s.scope);
                try g.pushCtl(.{ .break_to = .{ .label = end, .names = &.{}, .plain = false } });
                const labels = try g.arena.alloc(*Label, s.cases.len);
                var default: *Label = end;
                for (s.cases, labels) |c, *l| {
                    l.* = try g.newLabel();
                    if (c.test_expr) |t| {
                        try g.op16(.get_loc, disc);
                        try g.expr(t);
                        try g.op(.seq);
                        try g.jump(.jt, l.*);
                    } else default = l.*;
                }
                try g.jump(.jmp, default);
                for (s.cases, labels) |c, l| {
                    g.bind(l);
                    try g.statements(c.body);
                }
                g.bind(end);
                g.popCtl(1);
                try g.leaveScope(s.scope);
            },
            .with => |s| {
                try g.expr(s.object);
                try g.setCompletion();
                try g.op(.with_env);
                try g.pushCtl(.env);
                g.scope = s.scope;
                try g.statement(s.body);
                g.scope = s.scope.parent.?;
                g.popCtl(1);
                try g.op(.pop_env);
            },
            else => return g.rt.throwSyntax(try g.sh.source.view(g.rt), n.pos, "Unexpected statement", .{}),
        }
    }

    fn pushLoop(g: *Gen, names: []const *String, cont: *Label, end: *Label) Error!void {
        try g.pushCtl(.{ .break_to = .{ .label = end, .names = names, .plain = false } });
        try g.pushCtl(.{ .continue_to = .{ .label = cont, .names = names } });
    }

    fn popCtl(g: *Gen, n: usize) void {
        g.ctl.shrinkRetainingCapacity(g.ctl.items.len - n);
    }

    /// Copy a block function into the variable Annex B gives it.
    fn annexB(g: *Gen, name: *String) Error!void {
        try g.load(name);
        // Bindings between the block and the variable scope (only simple catch parameters can
        // be there) are skipped.
        var s = g.scope;
        while (!s.isVarScope()) s = s.parent.?;
        const vs = s;
        if (vs.kind == .program or (vs.kind == .eval and !vs.func.kind.strict)) return g.opName(.annexb_global, name);
        var depth: u16 = 0;
        s = g.scope;
        while (s != vs) : (s = s.parent.?) {
            if (s.has_env or s.kind == .with) depth += 1;
        }
        switch (vs.vars.getPtr(name).?.loc) {
            .env => |slot| try g.op1616(.put_env, depth, slot),
            .local => |i| try g.op16(.put_loc, i),
            .arg => |i| try g.op16(.put_arg, i),
            .none => unreachable,
        }
    }

    fn declarator(g: *Gen, kind: ast.VarDeclKind, d: ast.Declarator) Error!void {
        if (kind == .@"var") {
            const e = d.init orelse return;
            if (d.target.data == .ident) {
                const name = d.target.data.ident;
                const t = try g.nameTarget(name, isSimple(e));
                try g.named(e, name);
                try g.store(t, d.target.pos);
                return g.op(.pop);
            }
            try g.expr(e);
            return g.destructure(d.target, .assign);
        }
        if (d.init) |e| {
            try g.named(e, if (d.target.data == .ident) d.target.data.ident else null);
        } else try g.op(.undef);
        try g.line(d.target.pos);
        try g.bindValue(d.target, .init);
    }

    /// Bind the value on top for one iteration of for-in or for-of.
    fn bindLoop(g: *Gen, left: *Node) Error!void {
        switch (left.data) {
            .var_decl => |d| try g.bindValue(d.decls[0].target, if (d.kind == .@"var") .assign else .init),
            else => try g.bindValue(left, .assign),
        }
    }

    /// The iterated expression, evaluated with the loop bindings uninitialized.
    fn loopHead(g: *Gen, scope: *Scope, left: *Node, right: *Node) Error!void {
        if (left.data == .var_decl) {
            const d = left.data.var_decl;
            if (d.kind == .@"var" and d.decls[0].init != null) try g.declarator(.@"var", d.decls[0]);
        }
        if (scope.vars.count() == 0) return g.expr(right);
        try g.enterScope(scope);
        try g.expr(right);
        try g.leaveScope(scope);
    }

    fn forIn(g: *Gen, scope: *Scope, left: *Node, right: *Node, loop_body: *Node) Error!void {
        const names = try g.takeLabels();
        const cont = try g.newLabel();
        const end = try g.newLabel();
        const done = try g.newLabel();
        try g.loopHead(scope, left, right);
        try g.setCompletion();
        try g.op(.for_in_start);
        try g.pushCtl(.{ .break_to = .{ .label = end, .names = names, .plain = false } });
        try g.pushCtl(.{ .stack = 1 });
        try g.pushCtl(.{ .continue_to = .{ .label = cont, .names = names } });
        g.bind(cont);
        try g.jump(.for_in_next, done);
        try g.enterScope(scope);
        try g.bindLoop(left);
        try g.statement(loop_body);
        try g.leaveScope(scope);
        try g.jump(.jmp, cont);
        g.bind(done);
        try g.op(.pop);
        g.popCtl(3);
        g.bind(end);
    }

    fn forOf(g: *Gen, scope: *Scope, left: *Node, right: *Node, loop_body: *Node, is_await: bool) Error!void {
        const names = try g.takeLabels();
        const cont = try g.newLabel();
        const end = try g.newLabel();
        const done = try g.newLabel();
        const fail = try g.newLabel();
        try g.loopHead(scope, left, right);
        try g.setCompletion();
        try g.op(if (is_await) .get_async_iter else .get_iter);
        try g.jump(.iter_protect, fail);
        try g.pushCtl(.{ .break_to = .{ .label = end, .names = names, .plain = false } });
        try g.pushCtl(if (is_await) .async_iter else .iter);
        try g.pushCtl(.{ .continue_to = .{ .label = cont, .names = names } });
        g.bind(cont);
        if (is_await) {
            try g.op(.aiter_next);
            try g.op(.await);
            try g.jump(.aiter_unwrap, done);
        } else try g.jump(.for_of_step, done);
        try g.enterScope(scope);
        try g.bindLoop(left);
        try g.statement(loop_body);
        try g.leaveScope(scope);
        try g.jump(.jmp, cont);
        g.popCtl(3);
        g.bind(fail);
        if (is_await) try g.asyncCloseThrow() else try g.op(.iter_close_throw);
        g.bind(done);
        try g.op(.iter_unprotect);
        for (0..3) |_| try g.op(.pop);
        g.bind(end);
    }

    fn tryStatement(g: *Gen, block: *Node, param: ?*Node, scope: ?*Scope, handler: ?*Node, finalizer: ?*Node) Error!void {
        const after = try g.newLabel();
        const sub = try g.newLabel();
        const fin_throw = try g.newLabel();
        try g.setCompletion();
        if (finalizer != null) {
            try g.jump(.push_handler, fin_throw);
            try g.pushCtl(.{ .finally = sub });
        }
        if (handler) |h| {
            const on_throw = try g.newLabel();
            const joined = try g.newLabel();
            try g.jump(.push_handler, on_throw);
            try g.pushCtl(.handler);
            try g.statement(block);
            g.popCtl(1);
            try g.op(.pop_handler);
            try g.jump(.jmp, joined);
            g.bind(on_throw);
            try g.setCompletion();
            const s = scope.?;
            try g.enterScope(s);
            if (param) |x| try g.bindValue(x, .init) else try g.op(.pop);
            try g.statement(h);
            try g.leaveScope(s);
            g.bind(joined);
        } else try g.statement(block);
        const f = finalizer orelse return;
        g.popCtl(1);
        try g.op(.pop_handler);
        try g.op(.undef);
        try g.jump(.gosub, sub);
        try g.op(.pop);
        try g.jump(.jmp, after);
        g.bind(fin_throw);
        try g.jump(.gosub, sub);
        try g.op(.throw);
        // [x return-address]
        g.bind(sub);
        try g.pushCtl(.{ .stack = 2 });
        g.finally_depth += 1;
        var saved: ?u16 = null;
        if (g.completion) |l| {
            saved = try g.newLocal(null);
            try g.op16(.get_loc, l);
            try g.op16(.put_loc, saved.?);
        }
        try g.setCompletion();
        try g.statement(f);
        if (g.completion) |l| {
            try g.op16(.get_loc, saved.?);
            try g.op16(.put_loc, l);
        }
        g.finally_depth -= 1;
        g.popCtl(1);
        try g.op(.ret);
        g.bind(after);
    }

    // Functions ---------------------------------------------------------------------------

    fn storeInternal(g: *Gen, comptime name: []const u8, o: Op) Error!void {
        const a = try g.atom(name);
        if (g.scope.vars.get(a) == null) return;
        try g.op(o);
        try g.initName(a);
    }

    fn body(g: *Gen) Error!void {
        const f = g.func;
        const s = f.scope;
        const is_program = g.parent == null;
        if (f.kind.is_async and !f.kind.generator and s.kind != .module) try g.op(.async_start);
        if (f.default_ctor) return g.defaultCtorBody();

        // Plain parameters that nothing captures stay where the caller put them.
        if (f.kind.simple_params) for (f.params, 0..) |n, i| {
            const x = s.vars.getPtr(n.data.ident).?;
            if (!x.captured) x.loc = .{ .arg = @intCast(i) };
        };
        try g.enterScope(s);
        if (!f.kind.derived) try g.storeInternal(".this", .push_this);
        try g.storeInternal(".newtarget", .push_new_target);
        try g.storeInternal(".func", .push_func);
        try g.storeInternal(".home", .push_home);
        if (f.self_name) |n| if (s.vars.get(n)) |x| if (x.kind == .fn_name) {
            try g.op(.push_func);
            const loc = s.vars.getPtr(n).?.loc;
            try g.storeLoc(switch (loc) {
                .local => |i| .{ .local = i },
                .env => |i| .{ .env = .{ .depth = 0, .slot = i } },
                else => unreachable,
            });
        };
        if (f.kind.class_constructor and !f.kind.derived) {
            try g.op(.push_func);
            try g.op(.push_this);
            try g.op(.run_fields);
            try g.op(.pop);
        }
        if (f.kind.simple_params) {
            for (f.params, 0..) |n, i| {
                const x = s.vars.getPtr(n.data.ident).?;
                if (x.loc == .arg) continue;
                try g.op16(.get_arg, @intCast(i));
                try g.op1616(.put_env, 0, x.loc.env);
            }
        }
        if (f.uses_arguments) {
            const mapped = f.kind.simple_params and !f.kind.strict;
            try g.op8(.make_args, @intFromBool(mapped));
            try g.initName(g.rt.atom(.arguments));
        }
        if (!f.kind.simple_params) for (f.params, 0..) |n, i| {
            if (n.data == .rest) {
                try g.op16(.rest, @intCast(i));
                try g.bindValue(n.data.rest, .init);
            } else {
                try g.op16(.get_arg, @intCast(i));
                try g.bindElement(n, try g.paramTarget(n), .init);
            }
        };
        if (f.body_scope != s) {
            const b = f.body_scope;
            try g.enterScope(b);
            for (b.vars.keys(), b.vars.values()) |name, x| {
                if (x.lexical or x.kind == .internal) continue;
                if (!s.vars.contains(name)) continue;
                const outer = g.lookup(name, b);
                switch (outer.loc) {
                    .arg => |i| try g.op16(.get_arg, i),
                    .local => |i| try g.op16(.get_loc, i),
                    .env => |e| try g.op1616(.get_env, e.depth, e.slot),
                    else => unreachable,
                }
                try g.initName(name);
            }
        }
        const bs = f.body_scope;
        if (is_program and (bs.kind == .program or bs.kind == .eval)) {
            try g.programPrologue(bs);
        } else {
            for (bs.functions.items) |n| {
                try g.closure(n.data.function_decl.func, null);
                try g.initName(declName(bs, n.data.function_decl.func));
            }
        }
        if (f.kind.generator or s.kind == .module) try g.op(.initial_yield);
        if (f.kind.class_fields) try g.classFields();
        if (f.expr_body) |e| {
            try g.expr(e);
            try g.returnValue();
        } else {
            try g.statements(f.body);
            if (g.completion) |l| try g.op16(.get_loc, l) else try g.op(.undef);
            try g.returnValue();
        }
    }

    fn paramTarget(g: *Gen, n: *Node) Error!Target {
        const inner = if (n.data == .default) n.data.default.target else n;
        if (inner.data == .ident) return .{ .fixed = .{ .name = inner.data.ident, .found = g.lookup(inner.data.ident, null) } };
        return .{ .pattern = inner };
    }

    /// Scripts and sloppy eval: check and create the names they introduce, then functions.
    fn programPrologue(g: *Gen, s: *Scope) Error!void {
        g.completion = try g.newLocal(null);
        const sloppy_eval = s.kind == .eval and !g.func.kind.strict;
        if (s.kind == .program or sloppy_eval) {
            try g.op(if (s.kind == .program) .decl_globals else .decl_eval);
            // The last function of each name wins.
            var seen: std.AutoHashMapUnmanaged(*String, void) = .empty;
            var chosen: std.ArrayList(*Function) = .empty;
            var i = s.functions.items.len;
            while (i > 0) {
                i -= 1;
                const d = s.functions.items[i].data.function_decl.func;
                if ((try seen.getOrPut(g.arena, d.name.?)).found_existing) continue;
                try chosen.append(g.arena, d);
            }
            while (chosen.pop()) |d| {
                try g.closure(d, null);
                try g.opName(if (s.kind == .program) .def_global_fn else .def_eval_fn, d.name.?);
            }
        } else for (s.functions.items) |n| {
            try g.closure(n.data.function_decl.func, null);
            try g.initName(n.data.function_decl.func.name.?);
        }
    }

    fn defaultCtorBody(g: *Gen) Error!void {
        try g.op(.push_func);
        if (g.func.kind.derived) {
            // constructor(...args) { super(...args); } without touching Array iteration.
            try g.op(.dup);
            try g.op(.super_ctor);
            try g.op(.push_new_target);
            try g.op16(.rest, 0);
            try g.op(.new_spread);
            try g.op(.run_fields);
        } else {
            try g.op(.push_this);
            try g.op(.run_fields);
            try g.op(.pop);
            try g.op(.undef);
        }
        try g.op(.ret_value);
    }

    fn decls(g: *Gen, s: *Scope, code: *Code) Error!void {
        const gpa = g.rt.gpa;
        if (s.kind != .program and !(s.kind == .eval and !g.func.kind.strict)) return;
        var lex: std.ArrayList(bytecode.Decls.Lex) = .empty;
        var vars: std.ArrayList(*String) = .empty;
        var funcs: std.AutoArrayHashMapUnmanaged(*String, void) = .empty;
        var annexb: std.AutoArrayHashMapUnmanaged(*String, void) = .empty;
        for (s.functions.items) |n| {
            try funcs.put(g.arena, n.data.function_decl.func.name.?, {});
        }
        for (g.func.annexb.items) |n| {
            const d = n.data.function_decl;
            if (d.annexb) try annexb.put(g.arena, d.func.name.?, {});
        }
        for (s.vars.keys(), s.vars.values()) |name, x| {
            if (x.kind == .internal or x.is_function) continue;
            if (x.lexical) {
                if (s.kind == .program) try lex.append(g.arena, .{ .name = name, .constant = x.kind == .constant });
            } else {
                // A name only Annex B declares is created conditionally.
                const conditional = annexb.contains(name) and !s.hoisted.contains(name);
                if (!conditional) try vars.append(g.arena, name);
            }
        }
        code.decls.lexical = try gpa.dupe(bytecode.Decls.Lex, lex.items);
        code.decls.vars = try gpa.dupe(*String, vars.items);
        code.decls.functions = try gpa.dupe(*String, funcs.keys());
        code.decls.annexb = try gpa.dupe(*String, annexb.keys());
    }

    fn function(sh: *Shared, parent: ?*Gen, f: *Function, name: *String) Error!*Code {
        const rt = sh.rt;
        try rt.checkStack();
        var g: Gen = .{ .sh = sh, .rt = rt, .arena = sh.arena, .parent = parent, .func = f, .scope = f.scope };
        if (f.params.len > 65535) return g.tooMany("parameters");
        try g.body();
        const gpa = rt.gpa;
        const code = try rt.heap.create(Code, .code, .{
            .cell = undefined,
            .realm = rt.realm,
            .kind = f.kind,
            .name = name,
            .source = sh.source,
            .src_start = f.pos,
            .src_end = f.end,
            .nparams = @intCast(f.params.len),
            .length = f.length,
            .nlocals = @intCast(g.locals.items.len),
            .module = sh.opts.module,
            .origin = sh.origin,
            .importer = sh.importer,
        });
        code.ops = try gpa.dupe(u8, g.ops.items);
        code.consts = try gpa.dupe(Value, g.consts.items);
        code.keys = try gpa.dupe(Key, g.keys.items);
        const caches = try gpa.alloc(@import("cache.zig").Cache, g.keys.items.len);
        @memset(caches, .{});
        code.caches = caches;
        code.codes = try gpa.dupe(*Code, g.codes.items);
        code.evals = try gpa.dupe(bytecode.EvalContext, g.evals.items);
        code.lines = try gpa.dupe(bytecode.Line, g.lines.items);
        code.local_names = try gpa.dupe(?*String, g.locals.items);
        const scopes = try gpa.alloc(bytecode.ScopeInfo, g.scopes.items.len);
        for (scopes) |*s| s.* = .{};
        code.scopes = scopes;
        for (scopes, g.scopes.items) |*d, s| {
            d.* = s;
            d.vars = &.{};
            d.undef_slots = &.{};
            d.vars = try gpa.dupe(bytecode.ScopeInfo.Var, s.vars);
            d.undef_slots = try gpa.dupe(u16, s.undef_slots);
        }
        const templates = try gpa.alloc(bytecode.Template, g.templates.items.len);
        for (templates) |*t| t.* = .{ .cooked = &.{}, .raw = &.{} };
        code.templates = templates;
        for (templates, g.templates.items) |*d, s| {
            d.cooked = try gpa.dupe(Value, s.cooked);
            d.raw = try gpa.dupe(Value, s.raw);
        }
        code.regexps = try gpa.dupe(bytecode.RegExpLiteral, g.regexps.items);
        for (code.regexps) |r| r.program.retain();
        if (f.uses_arguments and f.kind.simple_params and !f.kind.strict) {
            code.arg_slots = try gpa.alloc(?u16, f.params.len);
            for (code.arg_slots, f.params, 0..) |*slot, n, i| {
                slot.* = f.scope.vars.get(n.data.ident).?.loc.env;
                // With duplicate names only the last parameter is mapped.
                for (f.params[i + 1 ..]) |later| if (later.data.ident == n.data.ident) {
                    slot.* = null;
                };
                try rt.tick(f.params.len - i);
            }
        }
        if (parent == null) try g.decls(f.scope, code);
        code.max_stack = bytecode.verify(gpa, code.ops) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadBytecode => return rt.throwInternal("compiler produced inconsistent bytecode", .{}),
        };
        return code;
    }
};

pub const ErrorKind = enum(u8) { type, reference, syntax, range };
