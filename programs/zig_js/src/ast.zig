//! Syntax tree and scope tree, both owned by the parser's arena.
const std = @import("std");
const String = @import("string.zig").String;
const BigInt = @import("bigint.zig").BigInt;
const bytecode = @import("bytecode.zig");
const regexp = @import("regexp.zig");

pub const Var = struct {
    kind: bytecode.VarKind,
    /// `let`, `const`, `class`, imports and block functions; what `var` may not redeclare.
    lexical: bool = false,
    is_function: bool = false,
    is_param: bool = false,
    /// Refs before this offset may see the binding uninitialized.
    init_pos: u32 = 0,
    captured: bool = false,
    needs_tdz: bool = false,
    loc: Loc = .none,

    pub const Loc = union(enum) { none, arg: u16, local: u16, env: u16 };
};

pub const Ref = struct { name: *String, pos: u32 };

pub const Scope = struct {
    pub const Kind = enum { program, eval, module, function, body, block, switch_block, catch_clause, class, with };
    kind: Kind,
    parent: ?*Scope,
    func: *Function,
    vars: std.AutoArrayHashMapUnmanaged(*String, Var) = .empty,
    /// Names of `var`s hoisted through this block; a later `let` of the name conflicts.
    hoisted: std.AutoHashMapUnmanaged(*String, void) = .empty,
    refs: std.ArrayList(Ref) = .empty,
    children: std.ArrayList(*Scope) = .empty,
    functions: std.ArrayList(*Node) = .empty,
    /// The block of a `catch`, whose `let`s may not redeclare the parameter.
    catch_body: bool = false,
    /// This scope or one inside the same function contains a direct eval.
    has_eval: bool = false,
    /// A sloppy direct eval may add variables to this `var` scope.
    dynamic: bool = false,
    // Code generation:
    has_env: bool = false,
    nslots: u16 = 0,
    info_index: u32 = 0,

    pub fn isVarScope(s: *const Scope) bool {
        return switch (s.kind) {
            .program, .eval, .module, .function, .body => true,
            else => false,
        };
    }
};

pub const Function = struct {
    kind: bytecode.Kind = .{},
    /// `get`/`set` accessors and class element initializers; only for early errors.
    getter: bool = false,
    setter: bool = false,
    name: ?*String = null,
    /// A function expression's own name, bound inside it.
    self_name: ?*String = null,
    params: []*Node = &.{},
    body: []*Node = &.{},
    /// Concise arrow body.
    expr_body: ?*Node = null,
    scope: *Scope = undefined,
    body_scope: *Scope = undefined,
    pos: u32 = 0,
    end: u32 = 0,
    length: u16 = 0,
    uses_arguments: bool = false,
    has_param_exprs: bool = false,
    /// The class element functions `Class.fields` and `Class.statics` run these.
    elements: std.ArrayList(ClassElement) = .empty,
    is_static_block: bool = false,
    /// Synthesized constructor of a class without one.
    default_ctor: bool = false,
    annexb: std.ArrayList(*Node) = .empty,
};

pub const PropKind = enum { init, method, get, set, spread, shorthand, proto };

pub const Property = struct {
    kind: PropKind,
    /// Computed key, or a string/number/identifier/private node.
    key: *Node,
    computed: bool = false,
    value: *Node,
};

pub const ClassElement = struct {
    pub const Kind = enum { method, get, set, field, static_block };
    kind: Kind,
    is_static: bool,
    computed: bool = false,
    key: ?*Node = null,
    /// Method function, field initializer (may be null) or static block.
    value: ?*Node = null,
    /// Fields with computed keys keep the key here between definition and construction.
    key_var: ?*String = null,
};

pub const Class = struct {
    name: ?*String,
    heritage: ?*Node,
    constructor: ?*Function,
    elements: []ClassElement,
    scope: *Scope,
    /// Holds the class's own name, visible to `extends`; `scope` inside it holds the private
    /// names, which are not.
    name_scope: *Scope,
    /// Function that runs instance field initializers and installs private methods.
    fields: ?*Function = null,
    /// Function that runs static field initializers and static blocks in order.
    statics: ?*Function = null,
    pos: u32,
    end: u32,
};

pub const Declarator = struct { target: *Node, init: ?*Node };

pub const TemplateLit = struct { cooked: []?*String, raw: []*String, exprs: []*Node };

pub const Case = struct { test_expr: ?*Node, body: []*Node };

pub const VarDeclKind = enum { @"var", let, @"const" };

pub const UnaryOp = enum { neg, plus, not, bit_not, typeof, void, delete };
pub const AssignOp = enum { assign, op, @"and", @"or", nullish };

pub const Data = union(enum) {
    // Expressions
    ident: *String,
    private_name: *String,
    number: f64,
    string: *String,
    bigint: *BigInt,
    regexp: struct { source: *String, flags: *String, program: *regexp.Program },
    template: *TemplateLit,
    tagged: struct { tag: *Node, quasi: *TemplateLit },
    null,
    true,
    false,
    this,
    super,
    new_target,
    import_meta,
    array: []?*Node,
    object: []Property,
    function: *Function,
    class: *Class,
    unary: struct { op: UnaryOp, arg: *Node },
    update: struct { inc: bool, prefix: bool, arg: *Node },
    binary: struct { op: bytecode.Op, left: *Node, right: *Node },
    logical: struct { op: AssignOp, left: *Node, right: *Node },
    assign: struct { kind: AssignOp, op: bytecode.Op, target: *Node, value: *Node },
    cond: struct { cond: *Node, then: *Node, other: *Node },
    call: struct { callee: *Node, args: []*Node, optional: bool },
    new: struct { callee: *Node, args: []*Node },
    member: struct { object: *Node, name: *String, optional: bool },
    index: struct { object: *Node, index: *Node, optional: bool },
    private_member: struct { object: *Node, name: *String, optional: bool },
    private_in: struct { name: *String, right: *Node },
    /// Marks where a `?.` short-circuit lands.
    chain: *Node,
    seq: []*Node,
    spread: *Node,
    yield: struct { arg: ?*Node, delegate: bool },
    await: *Node,
    import_call: struct { spec: *Node, options: ?*Node },
    // Patterns
    array_pattern: []?*Node,
    object_pattern: struct { props: []Property, rest: ?*Node },
    default: struct { target: *Node, value: *Node },
    rest: *Node,
    // Statements
    expr: *Node,
    empty,
    debugger,
    block: struct { scope: *Scope, body: []*Node },
    var_decl: struct { kind: VarDeclKind, decls: []Declarator },
    function_decl: struct { func: *Function, annexb: bool },
    class_decl: *Class,
    @"return": ?*Node,
    @"if": struct { cond: *Node, then: *Node, other: ?*Node },
    @"for": struct { scope: *Scope, init: ?*Node, cond: ?*Node, update: ?*Node, body: *Node },
    for_in: struct { scope: *Scope, left: *Node, right: *Node, body: *Node },
    for_of: struct { scope: *Scope, left: *Node, right: *Node, body: *Node, is_await: bool },
    @"while": struct { cond: *Node, body: *Node },
    do_while: struct { cond: *Node, body: *Node },
    @"break": ?*String,
    @"continue": ?*String,
    throw: *Node,
    @"try": struct { block: *Node, param: ?*Node, catch_scope: ?*Scope, handler: ?*Node, finalizer: ?*Node },
    @"switch": struct { scope: *Scope, disc: *Node, cases: []Case },
    labeled: struct { label: *String, body: *Node },
    with: struct { scope: *Scope, object: *Node, body: *Node },
    export_default: *Node,
};

pub const Node = struct {
    pos: u32,
    end: u32,
    paren: bool = false,
    data: Data,
};

pub const ImportEntry = struct { request: u32, name: ?*String, local: *String };
pub const ExportEntry = struct {
    /// Null for `export * from`.
    name: ?*String,
    local: ?*String = null,
    request: ?u32 = null,
    /// Name in the requested module; null for a namespace or star export.
    import_name: ?*String = null,
    pos: u32 = 0,
};

/// A module that this one names, and its `type` attribute if it has one.
pub const Request = struct { spec: *String, kind: ?*String = null };

pub const Program = struct {
    func: *Function,
    requests: std.ArrayList(Request) = .empty,
    imports: std.ArrayList(ImportEntry) = .empty,
    exports: std.ArrayList(ExportEntry) = .empty,
    has_tla: bool = false,
    /// An import has an attribute other than `type`.
    unknown_attribute: bool = false,
};
