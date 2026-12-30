//! A global environment and its intrinsic objects.
const std = @import("std");
const heap = @import("heap.zig");
const v = @import("value.zig");
const obj = @import("object.zig");
const builtins = @import("builtins/setup.zig");
const Runtime = @import("runtime.zig").Runtime;
const String = @import("string.zig").String;
const Object = obj.Object;
const Value = v.Value;
const Error = v.Error;

pub const Lexical = struct { value: Value, constant: bool };

pub const Realm = struct {
    /// Intrinsics the engine refers to; the rest are reachable only through these.
    pub const Slot = enum {
        object_prototype,
        function_prototype,
        array_prototype,
        string_prototype,
        number_prototype,
        boolean_prototype,
        symbol_prototype,
        bigint_prototype,
        error_prototype,
        type_error_prototype,
        range_error_prototype,
        reference_error_prototype,
        syntax_error_prototype,
        eval_error_prototype,
        uri_error_prototype,
        aggregate_error_prototype,
        iterator_prototype,
        iterator,
        iterator_helper_prototype,
        iterator_wrap_prototype,
        async_iterator_prototype,
        array_iterator_prototype,
        map_iterator_prototype,
        set_iterator_prototype,
        string_iterator_prototype,
        regexp_iterator_prototype,
        async_from_sync_prototype,
        generator_function_prototype,
        generator_prototype,
        async_function_prototype,
        async_generator_function_prototype,
        async_generator_prototype,
        promise_prototype,
        promise,
        regexp_prototype,
        regexp,
        date_prototype,
        map_prototype,
        set_prototype,
        weak_map_prototype,
        weak_set_prototype,
        weak_ref_prototype,
        fin_reg_prototype,
        array_buffer_prototype,
        array_buffer,
        shared_array_buffer_prototype,
        shared_array_buffer,
        typed_array_prototype,
        typed_array,
        data_view_prototype,
        array,
        array_values,
        eval,
        throw_type_error,
        intl_collator_prototype,
        intl_date_time_format_prototype,
        intl_display_names_prototype,
        intl_list_format_prototype,
        intl_locale_prototype,
        intl_locale,
        intl_number_format_prototype,
        intl_plural_rules_prototype,
        intl_relative_time_format_prototype,
        intl_segmenter_prototype,
        intl_segments_prototype,
        intl_segment_iterator_prototype,
    };

    cell: heap.Cell,
    slots: std.EnumArray(Slot, ?*Object) = .initFill(null),
    /// Constructor and prototype of each typed array kind.
    typed: [11][2]?*Object = @splat(.{ null, null }),
    global: *Object,
    /// What `this` is at the top level; the same object unless a host says otherwise.
    global_this: *Object,
    /// Top-level `let`, `const` and `class`.
    lex: std.AutoHashMapUnmanaged(*String, Lexical) = .empty,
    /// New whenever `lex` gains a binding, for inline caches.
    lex_id: u64 = 0,

    pub fn create(rt: *Runtime) Error!*Realm {
        const op = try Object.create(rt, null, .ordinary);
        op.flags.immutable_proto = true;
        const g = try Object.create(rt, op, .ordinary);
        const r = try rt.heap.create(Realm, .realm, .{ .cell = undefined, .global = g, .global_this = g });
        r.slots.set(.object_prototype, op);
        try builtins.install(rt, r);
        return r;
    }

    pub fn get(r: *const Realm, s: Slot) *Object {
        return r.slots.get(s).?;
    }

    pub fn trace(r: *Realm, h: *heap.Heap) void {
        for (r.slots.values) |o| if (o) |x| h.visit(&x.cell);
        for (r.typed) |pair| for (pair) |o| if (o) |x| h.visit(&x.cell);
        h.visit(&r.global.cell);
        h.visit(&r.global_this.cell);
        var it = r.lex.iterator();
        while (it.next()) |e| {
            h.visit(&e.key_ptr.*.cell);
            h.visitValue(e.value_ptr.value);
        }
    }

    pub fn deinit(r: *Realm, gpa: std.mem.Allocator) void {
        r.lex.deinit(gpa);
    }
};
