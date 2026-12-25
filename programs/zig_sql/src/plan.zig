//! What the binder produces and the executor runs: expressions with every name resolved, and
//! queries with an access path chosen for every table. Plans are immutable and live in the
//! prepared statement's arena; running state is elsewhere (exec.zig).

const std = @import("std");
const ast = @import("ast.zig");
const value = @import("value.zig");
const schema = @import("schema.zig");
const func = @import("func.zig");
const Value = value.Value;
const Affinity = value.Affinity;
const Collation = value.Collation;

/// A bound expression.
pub const X = struct {
    op: Op,
    aff: Affinity = .none,
    coll: Collation = .binary,
    coll_rank: enum(u8) { none, column, explicit } = .none,
    /// Tables of its own SELECT it reads (bit = place in FROM), subqueries included.
    refs: u64 = 0,
    /// Must be evaluated for every row: random() and the like.
    vol: bool = false,

    /// The plain column of its own SELECT this is, if it is one.
    pub fn localCol(x: *const X) ?Col {
        return if (x.op == .col and x.op.col.depth == 0) x.op.col else null;
    }
};

/// `depth` SELECTs out, table `src` of its FROM, column `col` (the column count = the rowid).
pub const Col = struct { depth: u16, src: u16, col: u16 };

pub const Cmp = struct { op: ast.CompareOp, l: *X, r: *X, aff: Affinity, coll: Collation };

pub const Op = union(enum) {
    lit: Value,
    param: u32,
    col: Col,
    /// Result `n` of the enclosing SELECT's aggregates.
    agg: struct { depth: u16, n: u16 },
    unary: struct { op: ast.UnaryOp, e: *X },
    binary: struct { op: ast.BinaryOp, l: *X, r: *X },
    cmp: Cmp,
    and_: [2]*X,
    or_: [2]*X,
    is_null: struct { e: *X, not: bool },
    /// e IS [NOT] TRUE|FALSE
    is_bool: struct { e: *X, want: bool, not: bool },
    between: struct { e: *X, lo: *X, hi: *X, not: bool, lo_aff: Affinity, hi_aff: Affinity, lo_coll: Collation, hi_coll: Collation },
    in_list: struct { e: *X, list: []*X, not: bool, aff: Affinity, coll: Collation },
    in_query: struct { e: *X, q: *Query, not: bool, aff: Affinity, coll: Collation },
    like: struct { glob: bool, e: *X, pattern: *X, escape: ?*X, not: bool },
    case: struct { base: ?*X, whens: []When, else_: ?*X },
    cast: struct { e: *X, to: Affinity },
    call: struct { id: func.Id, args: []*X, coll: Collation },
    exists: *Query,
    scalar: *Query,
};

pub const When = struct {
    when: *X,
    then: *X,
    /// For the comparison with the base.
    aff: Affinity,
    coll: Collation,
};

pub const AggKind = enum { count, sum, total, avg, min, max, group_concat };

pub const AggCall = struct {
    kind: AggKind,
    /// None for count(*).
    arg: ?*X,
    /// group_concat's separator.
    sep: ?*X = null,
    distinct: bool,
    filter: ?*X,
    coll: Collation,
};

pub const Grouping = struct {
    keys: []*X,
    calls: []AggCall,
    having: ?*X,
    /// The lone min() or max(): columns outside aggregates come from the row that held it.
    row_of: ?u16,
    /// Some column is read outside the aggregates.
    bare: bool,
};

pub const Bound = struct { x: *X, inclusive: bool };

/// How one table is read.
pub const Access = union(enum) {
    /// Every row, in rowid order.
    scan: struct { reverse: bool = false },
    rowid_eq: *X,
    rowid_in: []*X,
    rowid_range: struct { lo: ?Bound, hi: ?Bound, reverse: bool = false },
    index: IndexAccess,
    /// Equality on columns no index covers: a hash table built when first needed.
    hash: struct { own: []*X, probe: []*X, affs: []Affinity, colls: []Collation },
};

pub const IndexAccess = struct {
    index: *schema.Index,
    /// Values for the first columns of the index.
    eq: []Probe,
    /// Values for the column after those: any of them.
    in: ?[]*X = null,
    in_aff: Affinity = .none,
    lo: ?Bound = null,
    hi: ?Bound = null,
    range_aff: Affinity = .none,
    reverse: bool = false,
};

pub const Probe = struct {
    x: *X,
    aff: Affinity,
    /// IS and IS NULL find NULLs; = never does.
    nulls: bool,
};

pub const Source = struct {
    name: []const u8,
    kind: union(enum) {
        table: *schema.Table,
        query: *Query,
        /// sqlite_schema: the catalog as a table.
        catalog,
    },
    ncols: u16,
    /// Columns up to here are read (the rowid is always at hand).
    needed: u16 = 0,
    names: []const []const u8,
};

pub const Loop = struct {
    src: u16,
    access: Access,
    /// LEFT JOIN: a row of NULLs when nothing satisfies `on`.
    left: bool,
    on: []*X,
    /// Conditions of the hash table's own rows, applied while it is built.
    build: []*X = &.{},
    /// WHERE conditions decided once this table's row is known.
    where: []*X,
    /// Rows expected per pass, for EXPLAIN and for tests.
    rows: f64,
};

pub const Select = struct {
    id: u32,
    sources: []Source,
    loops: []Loop,
    /// Conditions that read no table: checked once, before anything is opened.
    pre: []*X,
    group: ?Grouping,
    /// Visible columns, then hidden ones for ORDER BY.
    result: []*X,
    visible: usize,
    distinct: bool,
    /// Reads columns of an enclosing SELECT.
    correlated: bool = false,
};

pub const Core = struct {
    op: ast.Compound,
    body: union(enum) { select: *Select, values: struct { id: u32, rows: [][]*X } },
};

pub const SortKey = struct { col: u16, desc: bool, nulls_first: bool, coll: Collation };

pub const Query = struct {
    id: u32,
    names: [][]const u8,
    /// Affinities of the columns when the query stands in FROM.
    affs: []Affinity,
    /// Affinity of the first column when the query stands in an expression.
    value_aff: Affinity = .none,
    colls: []Collation,
    /// Columns whose collation is settled: the leftmost SELECT that has one decides.
    ranked: []bool = &.{},
    /// Reads columns of an enclosing SELECT: must run again for each of its rows.
    correlated: bool,
    vol: bool,
    cores: []Core,
    order: []SortKey,
    /// The rows already come out in `order`.
    presorted: bool = false,
    limit: ?*X,
    offset: ?*X,

    pub fn ncols(q: *const Query) usize {
        return q.names.len;
    }
};

pub const Assignment = struct { col: u16, x: *X };

pub const Insert = struct {
    table: *schema.Table,
    source: ?*Query,
    /// For each table column, the source column that feeds it.
    from: []?u16,
    /// Source column that feeds the rowid directly (INSERT INTO t(rowid, ...)).
    rowid_from: ?u16,
    defaults: []?*X,
    checks: []Check,
    conflict: ?ast.Conflict,
    upsert: ?Upsert,
};

pub const Upsert = struct {
    /// Null: any conflict. Otherwise the index, or the rowid.
    target: union(enum) { any, rowid, index: *schema.Index },
    set: ?[]Assignment,
    where: ?*X,
};

pub const Check = struct { x: *X, name: []const u8 };

pub const Update = struct {
    table: *schema.Table,
    /// Finds the rowids.
    query: *Query,
    set: []Assignment,
    /// OR REPLACE puts these where NOT NULL forbids the new NULL.
    defaults: []?*X,
    checks: []Check,
    conflict: ?ast.Conflict,
};

pub const Delete = struct { table: *schema.Table, query: *Query };

pub const Plan = union(enum) {
    query: *Query,
    insert: *Insert,
    update: *Update,
    delete: *Delete,
    /// Statements that are run from their syntax tree.
    other: *ast.Statement,
    explain: []ExplainRow,
};

pub const ExplainRow = struct { id: i64, parent: i64, detail: []const u8 };
