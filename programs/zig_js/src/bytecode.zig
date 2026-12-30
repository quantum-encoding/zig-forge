//! The instruction set, compiled functions, and the verifier.
//!
//! Instructions are one opcode byte and little-endian operands for a stack machine. The
//! verifier walks every path of a function once after compilation, checks that each
//! instruction always sees the same stack depth, and so yields the exact frame size; a
//! compiler defect is reported there instead of corrupting a frame.
const std = @import("std");
const heap = @import("heap.zig");
const v = @import("value.zig");
const Value = v.Value;
const Key = v.Key;
const String = @import("string.zig").String;
const Object = @import("object.zig").Object;
const Realm = @import("realm.zig").Realm;
const Module = @import("module.zig").Module;
const regexp = @import("regexp.zig");
const Cache = @import("cache.zig").Cache;

/// Operand layout.
pub const Fmt = enum {
    none,
    u8,
    u16,
    u32,
    /// Jump target.
    label,
    u16_u16,
    u8_u32,
    label_label,

    pub fn size(f: Fmt) u32 {
        return switch (f) {
            .none => 0,
            .u8 => 1,
            .u16 => 2,
            .u32, .label, .u16_u16 => 4,
            .u8_u32 => 5,
            .label_label => 8,
        };
    }
};

pub const Op = enum(u8) {
    // Constants
    constant,
    int,
    undef,
    null,
    true,
    false,
    empty,
    // Stack
    pop,
    dup,
    swap,
    rotl,
    rotr,
    pick,
    // Variables
    get_arg,
    put_arg,
    get_loc,
    get_loc_check,
    put_loc,
    put_loc_check,
    get_env,
    get_env_check,
    put_env,
    put_env_check,
    get_import,
    get_global,
    get_global_typeof,
    put_global,
    init_lex,
    get_name,
    get_name_typeof,
    get_name_this,
    resolve_name,
    get_ref,
    put_ref,
    delete_name,
    throw_const,
    push_env,
    pop_env,
    copy_env,
    with_env,
    // Properties
    get_field,
    get_method,
    set_field,
    get_elem,
    get_elem_method,
    set_elem,
    to_key,
    to_propkey,
    delete_elem,
    in,
    instanceof,
    home_proto,
    get_super,
    set_super,
    get_private,
    set_private,
    has_private,
    /// Operand: 0 field, 1 method, 2 getter, 3 setter.
    def_private,
    new_private,
    // Literals
    new_array,
    arr_push,
    arr_hole,
    arr_spread,
    new_object,
    def_field,
    def_elem,
    /// Operand: 0 method, 1 getter, 2 setter; +4 enumerable.
    def_method,
    set_proto_lit,
    copy_data,
    rest_object,
    /// Name the function on top after the key under it. Operand: 0 none, 1 "get", 2 "set".
    fn_name,
    regexp,
    template,
    closure,
    define_class,
    set_fields,
    /// [func this] -> [this]: install private methods and run field initializers.
    run_fields,
    set_home,
    /// eval code: bind the `this` of the enclosing derived constructor. [this] -> [this]
    bind_this,
    /// `this` from the function's own environment after it was popped.
    get_this_env,
    /// Throw unless the value popped is an uninitialized binding (second `super()`).
    check_unbound,
    // Operators
    add,
    sub,
    mul,
    div,
    mod,
    exp,
    bit_and,
    bit_or,
    bit_xor,
    shl,
    sar,
    shr,
    eq,
    ne,
    seq,
    sne,
    lt,
    le,
    gt,
    ge,
    neg,
    plus,
    not,
    bit_not,
    typeof,
    inc,
    dec,
    to_numeric,
    to_string,
    // Control
    jmp,
    jt,
    jf,
    or_jmp,
    and_jmp,
    coalesce_jmp,
    default_jmp,
    opt_chain,
    opt_chain_call,
    call,
    call_spread,
    new,
    new_spread,
    super_ctor,
    eval_call,
    eval_spread,
    ret_value,
    /// Derived constructors: keep an object, jump on undefined (popped), else throw.
    ctor_result,
    throw,
    throw_error,
    push_handler,
    pop_handler,
    gosub,
    ret,
    require_object,
    check_iter_result,
    // Iteration
    for_in_start,
    for_in_next,
    get_iter,
    get_async_iter,
    /// Put an exception handler under the iterator record; the handler keeps the record.
    iter_protect,
    iter_unprotect,
    /// Operand: values above the iterator record.
    iter_step,
    for_of_step,
    iter_rest,
    iter_close,
    iter_close_throw,
    aiter_next,
    aiter_unwrap,
    aiter_return,
    iter_send,
    iter_done_jmp,
    iter_call_return,
    iter_call_throw,
    iter_value,
    // Generators and async
    initial_yield,
    async_start,
    yield,
    await,
    // Function prologue
    push_this,
    push_new_target,
    push_func,
    push_home,
    make_args,
    rest,
    // Programs
    decl_globals,
    def_global_fn,
    decl_eval,
    def_eval_fn,
    annexb_global,
    import_call,
    import_meta,
    /// Drop operands above the given depth: a generator resumed with `return` in the middle
    /// of an expression.
    cut,
    /// Errors from here on belong to the caller's realm.
    leave_realm,
    nop,

    pub fn fmt(op: Op) Fmt {
        return switch (op) {
            .constant, .int, .bind_this, .get_global, .get_global_typeof, .put_global, .init_lex, .get_name, .get_name_typeof, .get_name_this, .resolve_name, .get_ref, .put_ref, .delete_name, .throw_const, .push_env, .get_field, .get_method, .set_field, .new_private, .new_array, .def_field, .regexp, .template, .closure, .def_global_fn, .def_eval_fn, .annexb_global, .cut => .u32,
            .rotl, .rotr, .pick, .def_private, .def_method, .fn_name, .make_args, .iter_step, .iter_rest, .aiter_return => .u8,
            .get_arg, .put_arg, .get_loc, .get_loc_check, .put_loc, .put_loc_check, .get_import, .rest_object, .call, .new, .rest, .get_this_env => .u16,
            .get_env, .get_env_check, .put_env, .put_env_check, .eval_call, .eval_spread => .u16_u16,
            .define_class, .throw_error => .u8_u32,
            .jmp, .jt, .jf, .or_jmp, .and_jmp, .coalesce_jmp, .default_jmp, .opt_chain, .opt_chain_call, .ctor_result, .push_handler, .iter_protect, .gosub, .for_in_next, .for_of_step, .aiter_unwrap, .iter_done_jmp, .iter_call_return, .iter_call_throw => .label,
            .yield => .label_label,
            else => .none,
        };
    }

    /// Stack effect when falling through: values popped, values pushed. `n` is the count
    /// operand of the variable-size instructions.
    pub fn effect(op: Op, n: u32) [2]u32 {
        return switch (op) {
            .constant, .int, .undef, .null, .true, .false, .empty => .{ 0, 1 },
            .pop => .{ 1, 0 },
            .dup => .{ 1, 2 },
            .swap => .{ 2, 2 },
            .rotl, .rotr => .{ n, n },
            .pick => .{ n + 1, n + 2 },
            .get_arg, .get_loc, .get_loc_check, .get_env, .get_env_check, .get_import, .get_global, .get_global_typeof, .get_name, .get_name_typeof => .{ 0, 1 },
            .put_arg, .put_loc, .put_loc_check, .put_env, .put_env_check, .put_global, .init_lex => .{ 1, 0 },
            .get_name_this => .{ 0, 2 },
            .resolve_name => .{ 0, 1 },
            .get_ref => .{ 1, 2 },
            .put_ref => .{ 2, 1 },
            .delete_name => .{ 0, 1 },
            .throw_const, .push_env, .pop_env, .copy_env => .{ 0, 0 },
            .with_env => .{ 1, 0 },
            .get_field => .{ 1, 1 },
            .get_method => .{ 1, 2 },
            .set_field => .{ 2, 1 },
            .get_elem => .{ 2, 1 },
            .get_elem_method => .{ 2, 2 },
            .set_elem => .{ 3, 1 },
            .to_key => .{ 2, 2 },
            .to_propkey => .{ 1, 1 },
            .delete_elem, .in, .instanceof, .get_private, .has_private => .{ 2, 1 },
            .home_proto => .{ 1, 1 },
            .get_super => .{ 3, 1 },
            .set_super => .{ 4, 1 },
            .set_private => .{ 3, 1 },
            .def_private => .{ 3, 1 },
            .new_private => .{ 0, 1 },
            .new_array => .{ n, 1 },
            .arr_push, .arr_spread => .{ 2, 1 },
            .arr_hole => .{ 1, 1 },
            .new_object => .{ 0, 1 },
            .def_field, .set_proto_lit, .copy_data, .set_fields => .{ 2, 1 },
            .def_elem, .def_method => .{ 3, 1 },
            .rest_object => .{ n + 1, 2 },
            .fn_name => .{ 2, 2 },
            .regexp, .template, .closure => .{ 0, 1 },
            .define_class => .{ 1, 2 },
            .run_fields, .set_home => .{ 2, 1 },
            .check_unbound => .{ 1, 0 },
            .bind_this => .{ 1, 1 },
            .get_this_env => .{ 0, 1 },
            .iter_protect => .{ 3, 5 },
            .iter_unprotect => .{ 5, 3 },
            .add, .sub, .mul, .div, .mod, .exp, .bit_and, .bit_or, .bit_xor, .shl, .sar, .shr, .eq, .ne, .seq, .sne, .lt, .le, .gt, .ge => .{ 2, 1 },
            .neg, .plus, .not, .bit_not, .typeof, .inc, .dec, .to_numeric, .to_string => .{ 1, 1 },
            .jmp => .{ 0, 0 },
            .jt, .jf => .{ 1, 0 },
            .or_jmp, .and_jmp, .coalesce_jmp, .default_jmp => .{ 1, 0 },
            .opt_chain => .{ 1, 1 },
            .opt_chain_call => .{ 2, 2 },
            .call => .{ n + 2, 1 },
            .call_spread => .{ 3, 1 },
            .new => .{ n + 2, 1 },
            .new_spread => .{ 3, 1 },
            .super_ctor => .{ 1, 1 },
            .eval_call => .{ n + 2, 1 },
            .eval_spread => .{ 3, 1 },
            .ret_value, .throw => .{ 1, 0 },
            .ctor_result => .{ 1, 1 },
            .throw_error => .{ 0, 0 },
            .push_handler => .{ 0, 2 },
            .pop_handler => .{ 2, 0 },
            .gosub => .{ 0, 0 },
            .ret => .{ 1, 0 },
            .require_object, .check_iter_result => .{ 1, 1 },
            .for_in_start => .{ 1, 1 },
            .for_in_next => .{ 1, 2 },
            .get_iter, .get_async_iter => .{ 1, 3 },
            .iter_step, .iter_rest => .{ n + 3, n + 4 },
            .for_of_step, .aiter_next => .{ 3, 4 },
            .iter_close => .{ 3, 0 },
            .iter_close_throw => .{ 4, 0 },
            .aiter_unwrap => .{ 4, 4 },
            .aiter_return => .{ 3, 5 },
            .iter_send => .{ 4, 4 },
            .iter_done_jmp => .{ 1, 1 },
            .iter_call_return, .iter_call_throw => .{ 4, 4 },
            .iter_value => .{ 1, 1 },
            .initial_yield, .async_start => .{ 0, 0 },
            .yield, .await => .{ 1, 1 },
            .push_this, .push_new_target, .push_func, .push_home, .make_args, .rest => .{ 0, 1 },
            .decl_globals, .decl_eval => .{ 0, 0 },
            .def_global_fn, .def_eval_fn => .{ 1, 0 },
            .annexb_global => .{ 1, 0 },
            .import_call => .{ 2, 1 },
            .import_meta => .{ 0, 1 },
            .nop, .leave_realm, .cut => .{ 0, 0 },
        };
    }

    /// Stack depth at the target of a jump taken at depth `d`.
    pub fn jumpDepth(op: Op, d: u32) u32 {
        return switch (op) {
            .jt, .jf, .opt_chain_call, .ctor_result, .aiter_unwrap => d -| 1,
            // The handler sees the exception; the subroutine its return address.
            .push_handler, .iter_protect, .gosub => d + 1,
            else => d,
        };
    }
};

pub const VarKind = enum {
    /// `var`, parameters, functions: assignable, never in a dead zone.
    variable,
    let,
    constant,
    /// Assignment is ignored in sloppy code: the name of a function expression.
    fn_name,
    import,
    /// `catch (e)` with a plain name, which a same-named `var` may shadow.
    catch_param,
    /// Compiler-made: `this`, private names, class temporaries. Never found by script names.
    internal,
};

pub const ScopeInfo = struct {
    pub const Var = struct { name: *String, kind: VarKind, slot: u16, lexical: bool = false };
    vars: []Var = &.{},
    nslots: u16 = 0,
    /// Where a sloppy direct eval declares its `var`s: function, module, or strict eval.
    is_var_scope: bool = false,
    /// Parameters with expressions: an eval among them may not redeclare what is bound here.
    params: bool = false,
    /// Direct eval may add variables here.
    dynamic: bool = false,
    /// Slots that start undefined rather than uninitialized.
    undef_slots: []u16 = &.{},
};

/// What a direct eval call site allows inside its code.
pub const EvalContext = packed struct {
    strict: bool = false,
    new_target: bool = false,
    super_prop: bool = false,
    super_call: bool = false,
    /// In a class field initializer, where `arguments` is an early error.
    in_field: bool = false,
};

pub const Template = struct {
    /// Cooked strings (undefined for invalid escapes in tagged templates), then raw ones.
    cooked: []Value,
    raw: []Value,
    object: ?*Object = null,
};

pub const RegExpLiteral = struct { source: *String, flags: *String, program: *regexp.Program };

/// Names a script or eval introduces outside itself.
pub const Decls = struct {
    pub const Lex = struct { name: *String, constant: bool };
    lexical: []Lex = &.{},
    vars: []*String = &.{},
    functions: []*String = &.{},
    /// Annex B.3.3 candidates: block functions that also become variables if nothing conflicts.
    annexb: []*String = &.{},
};

pub const Line = struct { pc: u32, pos: u32 };

pub const Kind = packed struct {
    arrow: bool = false,
    generator: bool = false,
    is_async: bool = false,
    strict: bool = false,
    /// Methods, getters and setters: no `prototype`, not a constructor.
    method: bool = false,
    class_constructor: bool = false,
    derived: bool = false,
    /// Default class constructor that forwards its arguments to the parent.
    class_fields: bool = false,
    simple_params: bool = true,
};

pub const Code = struct {
    cell: heap.Cell,
    realm: *Realm,
    kind: Kind,
    ops: []u8 = &.{},
    consts: []Value = &.{},
    keys: []Key = &.{},
    /// One for each key: every property instruction has a key entry of its own.
    caches: []Cache = &.{},
    codes: []*Code = &.{},
    scopes: []ScopeInfo = &.{},
    templates: []Template = &.{},
    regexps: []RegExpLiteral = &.{},
    evals: []EvalContext = &.{},
    lines: []Line = &.{},
    local_names: []?*String = &.{},
    decls: Decls = .{},
    name: *String,
    source: *String,
    src_start: u32 = 0,
    src_end: u32 = 0,
    nparams: u16 = 0,
    /// The function's `length`.
    length: u16 = 0,
    nlocals: u16 = 0,
    max_stack: u32 = 0,
    module: ?*Module = null,
    /// Of text run by `eval` or made by `Function`: the script or module that did it, whose address
    /// `import()` goes by. Null for a script's own code.
    origin: ?*String = null,
    importer: ?*Module = null,
    /// Mapped `arguments`: environment slot of each parameter.
    arg_slots: []?u16 = &.{},

    pub fn readU16(c: *const Code, pc: u32) u16 {
        return std.mem.readInt(u16, c.ops[pc..][0..2], .little);
    }
    pub fn readU32(c: *const Code, pc: u32) u32 {
        return std.mem.readInt(u32, c.ops[pc..][0..4], .little);
    }

    /// Source offset of the instruction at `pc`.
    pub fn position(c: *const Code, pc: u32) u32 {
        var lo: usize = 0;
        var hi: usize = c.lines.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (c.lines[mid].pc <= pc) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) c.src_start else c.lines[lo - 1].pos;
    }

    pub fn trace(c: *Code, h: *heap.Heap) void {
        h.visit(&c.realm.cell);
        h.visit(&c.name.cell);
        h.visit(&c.source.cell);
        if (c.module) |m| h.visit(&m.cell);
        if (c.origin) |s| h.visit(&s.cell);
        if (c.importer) |m| h.visit(&m.cell);
        for (c.consts) |x| h.visitValue(x);
        for (c.keys) |k| switch (k) {
            .string => |s| h.visit(&s.cell),
            .symbol => |s| h.visit(&s.cell),
            .index => {},
        };
        for (c.caches) |*x| x.trace(h);
        for (c.codes) |x| h.visit(&x.cell);
        for (c.scopes) |s| for (s.vars) |x| h.visit(&x.name.cell);
        for (c.templates) |t| {
            for (t.cooked) |x| h.visitValue(x);
            for (t.raw) |x| h.visitValue(x);
            if (t.object) |o| h.visit(&o.cell);
        }
        for (c.regexps) |r| {
            h.visit(&r.source.cell);
            h.visit(&r.flags.cell);
            for (r.program.group_names) |g| if (g) |s| h.visit(&s.cell);
        }
        for (c.local_names) |n| if (n) |s| h.visit(&s.cell);
        for (c.decls.lexical) |x| h.visit(&x.name.cell);
        for (c.decls.vars) |x| h.visit(&x.cell);
        for (c.decls.functions) |x| h.visit(&x.cell);
        for (c.decls.annexb) |x| h.visit(&x.cell);
    }

    pub fn deinit(c: *Code, gpa: std.mem.Allocator) void {
        gpa.free(c.ops);
        gpa.free(c.consts);
        gpa.free(c.caches);
        gpa.free(c.keys);
        gpa.free(c.codes);
        for (c.scopes) |s| {
            gpa.free(s.vars);
            gpa.free(s.undef_slots);
        }
        gpa.free(c.scopes);
        for (c.templates) |t| {
            gpa.free(t.cooked);
            gpa.free(t.raw);
        }
        gpa.free(c.templates);
        for (c.regexps) |r| r.program.release(gpa);
        gpa.free(c.regexps);
        gpa.free(c.evals);
        gpa.free(c.lines);
        gpa.free(c.local_names);
        gpa.free(c.arg_slots);
        gpa.free(c.decls.lexical);
        gpa.free(c.decls.vars);
        gpa.free(c.decls.functions);
        gpa.free(c.decls.annexb);
    }
};

pub const VerifyError = error{ OutOfMemory, BadBytecode };

/// Maximum operand stack depth of `ops`, or `BadBytecode` when some path is inconsistent.
pub fn verify(gpa: std.mem.Allocator, ops: []const u8) VerifyError!u32 {
    const unseen = std.math.maxInt(u32);
    const depths = try gpa.alloc(u32, ops.len);
    defer gpa.free(depths);
    @memset(depths, unseen);
    var work: std.ArrayList(u32) = .empty;
    defer work.deinit(gpa);
    var max: u32 = 0;

    const S = struct {
        depths: []u32,
        work: *std.ArrayList(u32),
        gpa: std.mem.Allocator,
        fn flow(s: @This(), pc: usize, depth: u32) VerifyError!void {
            if (pc >= s.depths.len) return error.BadBytecode;
            if (s.depths[pc] == unseen) {
                s.depths[pc] = depth;
                try s.work.append(s.gpa, @intCast(pc));
            } else if (s.depths[pc] != depth) return error.BadBytecode;
        }
    };
    const s: S = .{ .depths = depths, .work = &work, .gpa = gpa };
    try s.flow(0, 0);
    while (work.pop()) |start| {
        const op = std.enums.fromInt(Op, ops[start]) orelse return error.BadBytecode;
        const f = op.fmt();
        const next = start + 1 + f.size();
        if (next > ops.len) return error.BadBytecode;
        const operand = ops[start + 1 .. next];
        const n: u32 = switch (f) {
            .u8, .u8_u32 => operand[0],
            .u16, .u16_u16 => std.mem.readInt(u16, operand[0..2], .little),
            .u32, .label, .label_label => std.mem.readInt(u32, operand[0..4], .little),
            .none => 0,
        };
        const d = depths[start];
        const e = op.effect(n);
        if (d < e[0]) return error.BadBytecode;
        if (op == .cut and d < n) return error.BadBytecode;
        const out = if (op == .cut) n else d - e[0] + e[1];
        max = @max(max, out + 2);
        switch (op) {
            .ret_value, .throw, .throw_error, .ret, .iter_close_throw, .throw_const => continue,
            .jmp => {
                try s.flow(n, out);
                continue;
            },
            .yield => {
                try s.flow(n, d);
                const t = std.mem.readInt(u32, operand[4..8], .little);
                if (t != no_label) try s.flow(t, d);
            },
            else => if (f == .label) try s.flow(n, op.jumpDepth(d)),
        }
        try s.flow(next, out);
    }
    return max;
}

pub const no_label = std.math.maxInt(u32);
