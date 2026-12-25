//! The syntax tree. Every node and string lives in the arena of the statement that was
//! parsed; `span`s index its source text.

const value = @import("value.zig");
pub const Value = value.Value;

pub const Span = struct { start: u32 = 0, end: u32 = 0 };

pub const BinaryOp = enum { add, sub, mul, div, rem, concat, bit_and, bit_or, shl, shr };
pub const CompareOp = enum { eq, ne, lt, le, gt, ge, is, is_not };
pub const UnaryOp = enum { neg, pos, bit_not, not };

pub const Expr = struct {
    node: Node,
    span: Span = .{},
    /// Levels below this node, so that recursion over the tree is bounded.
    height: u32 = 1,

    pub const Node = union(enum) {
        literal: Value,
        /// TRUE and FALSE: 1 and 0, except after IS.
        boolean: bool,
        param: u32,
        column: Column,
        unary: struct { op: UnaryOp, e: *Expr },
        binary: struct { op: BinaryOp, l: *Expr, r: *Expr },
        compare: struct { op: CompareOp, l: *Expr, r: *Expr },
        and_: Pair,
        or_: Pair,
        is_null: struct { e: *Expr, not: bool },
        collate: struct { e: *Expr, name: []const u8 },
        cast: struct { e: *Expr, type_name: []const u8 },
        between: struct { e: *Expr, lo: *Expr, hi: *Expr, not: bool },
        in_list: struct { e: *Expr, list: []*Expr, not: bool },
        in_select: struct { e: *Expr, select: *Select, not: bool },
        like: struct { glob: bool, e: *Expr, pattern: *Expr, escape: ?*Expr, not: bool },
        case: struct { base: ?*Expr, whens: []When, else_: ?*Expr },
        call: Call,
        exists: *Select,
        subquery: *Select,
    };
    pub const Pair = struct { l: *Expr, r: *Expr };
};

pub const Column = struct { schema: ?[]const u8 = null, table: ?[]const u8 = null, name: []const u8 };
pub const When = struct { when: *Expr, then: *Expr };
pub const Call = struct {
    name: []const u8,
    args: []*Expr,
    star: bool = false,
    distinct: bool = false,
    order_by: []OrderTerm = &.{},
    filter: ?*Expr = null,
};

pub const OrderTerm = struct { e: *Expr, desc: bool = false, nulls_first: ?bool = null };

pub const Select = struct {
    with: []Cte = &.{},
    cores: []Core,
    order_by: []OrderTerm = &.{},
    limit: ?*Expr = null,
    offset: ?*Expr = null,
    span: Span = .{},
};

pub const Cte = struct { name: []const u8, columns: ?[][]const u8, select: *Select };

pub const Compound = enum { first, union_, union_all, intersect, except };

pub const Core = struct {
    op: Compound = .first,
    body: union(enum) { select: Simple, values: [][]*Expr },
};

pub const Simple = struct {
    distinct: bool = false,
    columns: []ResultColumn,
    from: []FromItem = &.{},
    where: ?*Expr = null,
    group_by: []*Expr = &.{},
    having: ?*Expr = null,
};

pub const ResultColumn = union(enum) {
    star,
    table_star: []const u8,
    expr: struct { e: *Expr, alias: ?[]const u8 },
};

pub const JoinKind = enum { inner, left };

pub const FromItem = struct {
    join: JoinKind = .inner,
    natural: bool = false,
    source: union(enum) {
        table: struct { schema: ?[]const u8, name: []const u8 },
        select: *Select,
    },
    alias: ?[]const u8 = null,
    on: ?*Expr = null,
    using: [][]const u8 = &.{},
};

pub const Conflict = enum { abort, rollback, fail, ignore, replace };

pub const FkAction = enum { no_action, restrict, set_null, set_default, cascade };

pub const ForeignKey = struct {
    columns: [][]const u8,
    parent: []const u8,
    /// Empty: the parent's primary key.
    parent_columns: [][]const u8 = &.{},
    on_delete: FkAction = .no_action,
    on_update: FkAction = .no_action,
    deferred: bool = false,
};

pub const IndexedColumn = struct { name: []const u8, collation: ?[]const u8 = null, desc: bool = false };

pub const KeyConstraint = struct { columns: []IndexedColumn, conflict: ?Conflict = null };

pub const ColumnDef = struct {
    name: []const u8,
    type_name: []const u8 = "",
    primary_key: ?struct { desc: bool, conflict: ?Conflict, autoincrement: bool } = null,
    unique: ?struct { conflict: ?Conflict } = null,
    not_null: ?struct { conflict: ?Conflict } = null,
    default: ?*Expr = null,
    collation: ?[]const u8 = null,
};

/// `text`: the condition as written, for the error message.
pub const Check = struct { name: ?[]const u8, e: *Expr, text: []const u8 };

pub const CreateTable = struct {
    name: []const u8,
    /// Where the name starts in the source: the catalog keeps the text from there on.
    name_at: u32 = 0,
    if_not_exists: bool = false,
    columns: []ColumnDef = &.{},
    /// PRIMARY KEY and UNIQUE table constraints in source order.
    primary_key: ?KeyConstraint = null,
    uniques: []KeyConstraint = &.{},
    checks: []Check = &.{},
    foreign_keys: []ForeignKey = &.{},
    without_rowid: bool = false,
    as_select: ?*Select = null,
};

pub const CreateIndex = struct {
    name: []const u8,
    name_at: u32,
    table: []const u8,
    unique: bool,
    if_not_exists: bool,
    columns: []IndexedColumn,
};

pub const CreateView = struct {
    name: []const u8,
    name_at: u32,
    if_not_exists: bool,
    columns: ?[][]const u8,
    select: *Select,
};

pub const ObjectKind = enum { table, index, view };

pub const Assignment = struct { column: []const u8, e: *Expr };

pub const Upsert = struct {
    /// Null: any uniqueness conflict.
    target: ?[]IndexedColumn,
    /// Null: DO NOTHING.
    set: ?[]Assignment,
    where: ?*Expr,
};

pub const Insert = struct {
    table: []const u8,
    alias: ?[]const u8 = null,
    columns: ?[][]const u8,
    conflict: Conflict = .abort,
    /// Whether `conflict` was written (it then overrides the constraints' own clauses).
    conflict_given: bool = false,
    /// Null: DEFAULT VALUES.
    source: ?*Select,
    upsert: ?Upsert = null,
};

pub const Update = struct {
    table: []const u8,
    alias: ?[]const u8,
    conflict: Conflict = .abort,
    conflict_given: bool = false,
    set: []Assignment,
    where: ?*Expr,
};

pub const Delete = struct { table: []const u8, alias: ?[]const u8, where: ?*Expr };

pub const Pragma = struct { name: []const u8, arg: ?[]const u8 };

pub const Statement = union(enum) {
    select: *Select,
    insert: *Insert,
    update: *Update,
    delete: *Delete,
    create_table: *CreateTable,
    create_index: *CreateIndex,
    create_view: *CreateView,
    drop: struct { kind: ObjectKind, name: []const u8, if_exists: bool },
    begin: enum { deferred, immediate },
    commit,
    rollback,
    savepoint: []const u8,
    release: []const u8,
    rollback_to: []const u8,
    /// Null: every index.
    reindex: ?[]const u8,
    analyze,
    vacuum,
    pragma: Pragma,
    explain: *Statement,
};
