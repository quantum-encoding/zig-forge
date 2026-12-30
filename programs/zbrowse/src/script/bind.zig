//! How a native type becomes something a script can hold: interface tables, wrapping, and the
//! conversions of Web IDL that the bindings share.

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const js = @import("zig_js");
pub const Runtime = js.Runtime;
pub const Object = js.Object;
pub const Value = js.Value;
pub const Call = js.Call;
pub const Error = js.Error;
pub const Key = js.Key;
const World = @import("world.zig").World;
const Listener = @import("events.zig").Listener;

/// Every interface, by its name in the standards.
pub const Id = enum {
    EventTarget,
    Node,
    Attr,
    CharacterData,
    Text,
    CDATASection,
    ProcessingInstruction,
    Comment,
    DocumentType,
    DocumentFragment,
    Document,
    HTMLDocument,
    Element,
    HTMLElement,
    HTMLUnknownElement,
    SVGElement,
    SVGGraphicsElement,
    SVGSVGElement,
    SVGAnimatedString,
    SVGAElement,
    SVGCircleElement,
    SVGDefsElement,
    SVGEllipseElement,
    SVGForeignObjectElement,
    SVGGElement,
    SVGImageElement,
    SVGLineElement,
    SVGPathElement,
    SVGPolygonElement,
    SVGPolylineElement,
    SVGRectElement,
    SVGTextElement,
    SVGTSpanElement,
    SVGUseElement,
    SVGClipPathElement,
    SVGDescElement,
    SVGFilterElement,
    SVGLinearGradientElement,
    SVGMarkerElement,
    SVGMaskElement,
    SVGPatternElement,
    SVGRadialGradientElement,
    SVGStopElement,
    SVGStyleElement,
    SVGSymbolElement,
    SVGTitleElement,
    MathMLElement,
    HTMLAnchorElement,
    HTMLAreaElement,
    HTMLAudioElement,
    HTMLBRElement,
    HTMLBaseElement,
    HTMLBodyElement,
    HTMLButtonElement,
    HTMLCanvasElement,
    HTMLDListElement,
    HTMLDataElement,
    HTMLDataListElement,
    HTMLDetailsElement,
    HTMLDialogElement,
    HTMLDirectoryElement,
    HTMLDivElement,
    HTMLEmbedElement,
    HTMLFieldSetElement,
    HTMLFontElement,
    HTMLFormElement,
    HTMLFrameElement,
    HTMLFrameSetElement,
    HTMLHRElement,
    HTMLHeadElement,
    HTMLHeadingElement,
    HTMLHtmlElement,
    HTMLIFrameElement,
    HTMLImageElement,
    HTMLInputElement,
    HTMLLIElement,
    HTMLLabelElement,
    HTMLLegendElement,
    HTMLLinkElement,
    HTMLMapElement,
    HTMLMarqueeElement,
    HTMLMediaElement,
    HTMLMenuElement,
    HTMLMetaElement,
    HTMLMeterElement,
    HTMLModElement,
    HTMLOListElement,
    HTMLObjectElement,
    HTMLOptGroupElement,
    HTMLOptionElement,
    HTMLOutputElement,
    HTMLParagraphElement,
    HTMLPictureElement,
    HTMLPreElement,
    HTMLProgressElement,
    HTMLQuoteElement,
    HTMLScriptElement,
    HTMLSelectElement,
    HTMLSlotElement,
    ShadowRoot,
    ElementInternals,
    CustomStateSet,
    HTMLSourceElement,
    HTMLSpanElement,
    HTMLStyleElement,
    HTMLTableCaptionElement,
    HTMLTableCellElement,
    HTMLTableColElement,
    HTMLTableElement,
    HTMLTableRowElement,
    HTMLTableSectionElement,
    HTMLTemplateElement,
    HTMLTextAreaElement,
    HTMLTimeElement,
    HTMLTitleElement,
    HTMLTrackElement,
    HTMLUListElement,
    HTMLVideoElement,
    DOMImplementation,
    NodeList,
    RadioNodeList,
    ValidityState,
    HTMLCollection,
    HTMLFormControlsCollection,
    HTMLOptionsCollection,
    DOMTokenList,
    NamedNodeMap,
    DOMStringMap,
    TreeWalker,
    IdleDeadline,
    NodeIterator,
    Range,
    NodeFilter,
    CSSStyleDeclaration,
    CSSStyleSheet,
    CSSRuleList,
    CSSRule,
    CSSStyleRule,
    StyleSheetList,
    DOMRectReadOnly,
    DOMRect,
    DOMRectList,
    Window,
    Location,
    History,
    Navigator,
    Screen,
    VisualViewport,
    Performance,
    MediaQueryList,
    Selection,
    Event,
    CustomEvent,
    UIEvent,
    MouseEvent,
    PointerEvent,
    WheelEvent,
    KeyboardEvent,
    InputEvent,
    CompositionEvent,
    FocusEvent,
    MessageEvent,
    ErrorEvent,
    PromiseRejectionEvent,
    PopStateEvent,
    HashChangeEvent,
    PageTransitionEvent,
    ProgressEvent,
    SubmitEvent,
    ToggleEvent,
    FormDataEvent,
    MediaQueryListEvent,
    TransitionEvent,
    AnimationEvent,
    AnimationPlaybackEvent,
    AbortController,
    AbortSignal,
    MutationObserver,
    MutationRecord,
    IntersectionObserver,
    IntersectionObserverEntry,
    ResizeObserver,
    ResizeObserverEntry,
    ResizeObserverSize,
    MessageChannel,
    MessagePort,
    BroadcastChannel,
    Animation,
    DOMException,
    URL,
    URLSearchParams,
    TextEncoder,
    TextDecoder,
    Crypto,
    Headers,
    Request,
    Response,
    FormData,
    Blob,
    File,
    XMLHttpRequestEventTarget,
    XMLHttpRequestUpload,
    XMLHttpRequest,
    FileReader,
    FileList,
    DataTransfer,
    DataTransferItemList,
    DataTransferItem,
    DragEvent,
    BeforeUnloadEvent,
    CustomElementRegistry,
    ReadableStream,
    ReadableStreamDefaultReader,
    ReadableStreamDefaultController,
    DOMParser,
    XMLSerializer,
};

pub const Attribute = struct {
    name: []const u8,
    get: js.NativeFn,
    set: ?js.NativeFn = null,
    magic: u32 = 0,
    /// Null: the same as `magic`.
    set_magic: ?u32 = null,
    /// Of the window only: scripts cannot put another in its place.
    unforgeable: bool = false,
};

pub const Method = struct {
    name: []const u8,
    f: js.NativeFn,
    len: u32 = 0,
    magic: u32 = 0,
};

pub const Interface = struct {
    id: Id,
    parent: ?Id = null,
    /// Null: `new` is refused.
    construct: ?js.NativeFn = null,
    construct_magic: u32 = 0,
    len: u32 = 0,
    attributes: []const Attribute = &.{},
    methods: []const Method = &.{},
    statics: []const Method = &.{},
    constants: []const struct { []const u8, f64 } = &.{},
    /// Iterates like an array.
    list: enum { no, iterable, full } = .no,
};

pub fn keyOf(rt: *Runtime, name: []const u8) Error!Key {
    return js.setup.keyOf(rt, name);
}

/// The property called `s`, which may be any text. Rooted.
pub fn nameKey(rt: *Runtime, s: []const u8) Error!Key {
    const k = try rt.toKeyString((try string(rt, s)).string);
    if (k == .string) try rt.heap.root(&k.string.cell);
    return k;
}

/// Whether what stands for `k` in a list of named things is hidden, since the list or its prototypes
/// have a property of that name already. A prototype that is a proxy runs a script here.
pub fn isHidden(rt: *Runtime, o: *Object, k: Key) Error!bool {
    if (o.shape.lookup(k) != null) return true;
    return if (o.proto) |p| try p.has(rt, k) else false;
}

const visible: js.Attr = .all;
const accessor: js.Attr = .{ .enumerable = true, .configurable = true };

pub fn putMethod(rt: *Runtime, o: *Object, m: Method) Error!void {
    const mark = rt.heap.mark();
    defer rt.heap.release(mark);
    const special = std.mem.startsWith(u8, m.name, "@@");
    const f = try js.function.newNative(rt, m.f, if (special) m.name[2..] else m.name, m.len, m.magic, &.{});
    try o.put(rt, try keyOf(rt, m.name), .{ .object = f }, if (special) .hidden else visible);
}

/// Members marked `LegacyUnforgeable`: on the object itself and there for good.
pub fn putOwn(rt: *Runtime, o: *Object, attributes: []const Attribute, methods: []const Method) Error!void {
    for (attributes) |a| try putAttributeAs(rt, o, a, .{ .enumerable = true });
    for (methods) |m| {
        const f = try js.function.newNative(rt, m.f, m.name, m.len, m.magic, &.{});
        try rt.heap.root(&f.cell);
        try o.put(rt, try keyOf(rt, m.name), .{ .object = f }, .{ .enumerable = true });
    }
}

pub fn putAttribute(rt: *Runtime, o: *Object, a: Attribute) Error!void {
    return putAttributeAs(rt, o, a, accessor);
}

fn putAttributeAs(rt: *Runtime, o: *Object, a: Attribute, how: js.Attr) Error!void {
    const mark = rt.heap.mark();
    defer rt.heap.release(mark);
    var buf: [80]u8 = undefined;
    const g = try js.function.newNative(rt, a.get, std.fmt.bufPrint(&buf, "get {s}", .{a.name}) catch a.name, 0, a.magic, &.{});
    const s = if (a.set) |f| try js.function.newNative(rt, f, std.fmt.bufPrint(&buf, "set {s}", .{a.name}) catch a.name, 1, a.set_magic orelse a.magic, &.{}) else null;
    try o.putAccessor(rt, try keyOf(rt, a.name), g, s, how);
}

fn illegal(rt: *Runtime, _: *const Call) Error!Value {
    return rt.throwType("Illegal constructor", .{});
}

/// Build the prototype and constructor of each interface. Parents stand before children.
pub fn install(w: *World, comptime table: []const Interface) Error!void {
    const rt = w.rt;
    const global = rt.realm.global;
    for (table) |*i| {
        const mark = rt.heap.mark();
        defer rt.heap.release(mark);
        const up = if (i.parent) |p| w.protos.get(p).? else rt.realm.get(if (i.id == .DOMException) .error_prototype else .object_prototype);
        const p = try Object.create(rt, up, .ordinary);
        w.protos.set(i.id, p);
        const name = @tagName(i.id);
        const c = try js.function.newNative(rt, i.construct orelse illegal, name, i.len, i.construct_magic, &.{});
        c.flags.constructor = true;
        w.constructors.set(i.id, c);
        if (i.parent) |x| c.proto = w.constructors.get(x).?;
        try c.put(rt, rt.key(.prototype), .{ .object = p }, .none);
        try p.put(rt, rt.key(.constructor), .{ .object = c }, .hidden);
        try p.put(rt, rt.sym(.toStringTag), .{ .string = try rt.intern(.{ .latin1 = name }) }, .config);
        for (i.constants) |k| for ([_]*Object{ c, p }) |o| try o.put(rt, try keyOf(rt, k[0]), .{ .number = k[1] }, .{ .enumerable = true });
        // What a page's scripts find global are properties of the window itself.
        const at = if (i.id == .Window) global else p;
        for (i.attributes) |a| try putAttributeAs(rt, at, a, if (a.unforgeable) .{ .enumerable = true } else accessor);
        for (i.methods) |m| try putMethod(rt, at, m);
        for (i.statics) |m| try putMethod(rt, c, m);
        if (i.list != .no) {
            const ap = rt.realm.get(.array_prototype);
            const values = try ap.get(rt, try keyOf(rt, "values"));
            try p.put(rt, rt.sym(.iterator), values, .hidden);
            if (i.list == .full) for ([_][]const u8{ "values", "keys", "entries", "forEach" }) |n|
                try p.put(rt, try keyOf(rt, n), try ap.get(rt, try keyOf(rt, n)), visible);
        }
        try global.put(rt, try keyOf(rt, name), .{ .object = c }, .hidden);
    }
}

// ---- wrapping -----------------------------------------------------------------------------------------

/// What every event target has.
pub const Base = struct {
    object: *Object = undefined,
    listeners: std.ArrayList(Listener) = .empty,

    pub fn trace(b: *Base, h: *js.Heap) void {
        for (b.listeners.items) |*l| l.trace(h);
    }
};

/// Every host object of a page is made by `make`, so its class is always the first part of this.
const Tagged = struct { class: js.HostClass, base: ?usize };

/// The event target in a host object, if it is one.
pub fn baseIn(o: *Object) ?*Base {
    if (o.data != .host) return null;
    const t: *const Tagged = @fieldParentPtr("class", o.data.host.tag);
    const at: [*]u8 = @ptrCast(o.data.host.ptr.?);
    return @ptrCast(@alignCast(at + (t.base orelse return null)));
}

/// The host class of `T`, which has a field `world` and may have `base`, `trace`, `deinit` and
/// `exotic`.
pub fn Class(comptime T: type) type {
    return struct {
        pub const tagged: Tagged = .{
            .class = .{
                .name = @typeName(T),
                .trace = traceIt,
                .finalize = finalize,
                .exotic = if (@hasDecl(T, "exotic")) &T.exotic else null,
            },
            .base = if (@hasField(T, "base")) @offsetOf(T, "base") else null,
        };
        pub const tag = &tagged.class;
        /// For the objects of the type that know others by name.
        pub const naming: Tagged = .{
            .class = .{ .name = tagged.class.name, .trace = traceIt, .finalize = finalize, .exotic = if (@hasDecl(T, "naming")) &T.naming else null },
            .base = tagged.base,
        };
        fn traceIt(p: ?*anyopaque, h: *js.Heap) void {
            const t: *T = @ptrCast(@alignCast(p.?));
            if (@hasField(T, "base")) t.base.trace(h);
            if (@hasDecl(T, "trace")) t.trace(h);
        }
        fn finalize(p: ?*anyopaque) void {
            const t: *T = @ptrCast(@alignCast(p.?));
            const a = t.world.a;
            if (@hasField(T, "base")) t.base.listeners.deinit(a);
            if (@hasDecl(T, "deinit")) t.deinit();
            a.destroy(t);
        }
    };
}

/// Allocate a `T` and its object, which is rooted. JavaScript values in `init` must be too. When
/// this fails, `init` has been given back.
pub fn make(comptime T: type, w: *World, proto: *Object, init: T) Error!*T {
    const p = w.a.create(T) catch |e| {
        var copy = init;
        if (@hasDecl(T, "deinit")) copy.deinit();
        return e;
    };
    p.* = init;
    p.world = w;
    const o = Object.create(w.rt, proto, .{ .host = .{ .ptr = p, .tag = Class(T).tag } }) catch |e| {
        Class(T).tag.finalize.?(p);
        return e;
    };
    if (@hasField(T, "base")) p.base.object = o;
    if (@hasField(T, "object")) p.object = o;
    return p;
}

pub fn makeAs(comptime T: type, w: *World, id: Id, init: T) Error!*T {
    return make(T, w, w.protos.get(id).?, init);
}

pub fn cast(comptime T: type, v: Value) ?*T {
    if (v != .object or v.object.data != .host) return null;
    const h = v.object.data.host;
    return if (h.tag == Class(T).tag or @hasDecl(T, "naming") and h.tag == &Class(T).naming.class) @ptrCast(@alignCast(h.ptr.?)) else null;
}

/// The native side of `this`.
pub fn self(comptime T: type, rt: *Runtime, c: *const Call) Error!*T {
    return cast(T, c.this) orelse rt.throwType("Illegal invocation", .{});
}

/// The prototype for `new`: the one of the class being constructed, so that classes extend ours.
pub fn protoFor(w: *World, c: *const Call, id: Id) Error!*Object {
    const nt = c.new_target orelse return w.rt.throwType("Failed to construct '{t}': Please use the 'new' operator", .{id});
    const p = try nt.get(w.rt, w.rt.key(.prototype));
    return if (p == .object) p.object else w.protos.get(id).?;
}

// ---- conversions ----------------------------------------------------------------------------------------

/// UTF-8 of a script's string; borrowed when it is ASCII, as most are.
pub const Text = struct {
    s: []const u8,
    owned: ?[]u8 = null,
    a: Allocator,

    pub fn deinit(t: Text) void {
        if (t.owned) |b| t.a.free(b);
    }
};

/// ToString, then UTF-8. The string stays rooted for as long as the call.
pub fn text(rt: *Runtime, v: Value) Error!Text {
    const s = try rt.toStr(v);
    try rt.heap.root(&s.cell);
    const view = try s.view(rt);
    try rt.tick(view.len() / 8);
    if (view == .latin1 and isAscii(view.latin1)) return .{ .s = view.latin1, .a = rt.gpa };
    const b = try js.string.toUtf8(rt.gpa, view);
    return .{ .s = b, .owned = b, .a = rt.gpa };
}

/// Null and undefined give null.
pub fn optionalText(rt: *Runtime, v: Value) Error!?Text {
    return if (v.isNullish()) null else try text(rt, v);
}

/// `[LegacyNullToEmptyString]`.
pub fn textOrEmpty(rt: *Runtime, v: Value) Error!Text {
    return if (v == .null) .{ .s = "", .a = rt.gpa } else text(rt, v);
}

pub fn isAscii(s: []const u8) bool {
    for (s) |c| if (c >= 0x80) return false;
    return true;
}

pub fn string(rt: *Runtime, s: []const u8) Error!Value {
    return .{ .string = try js.string.fromUtf8(rt, s) };
}

/// For names that come again and again.
pub fn name_(rt: *Runtime, s: []const u8) Error!Value {
    if (s.len > 64 or !isAscii(s)) return string(rt, s);
    return .{ .string = try rt.intern(.{ .latin1 = s }) };
}

pub fn boolean(b: bool) Value {
    return .{ .bool = b };
}

pub fn number(x: anytype) Value {
    return .num(switch (@typeInfo(@TypeOf(x))) {
        .float => @as(f64, x),
        else => x,
    });
}

/// A finite number, or an exception.
pub fn finite(rt: *Runtime, v: Value) Error!f64 {
    const x = try rt.toNumber(v);
    if (!std.math.isFinite(x)) return rt.throwType("The provided double value is non-finite", .{});
    return x;
}

/// Whole number of a `long`, saturating where the standard wraps for absurd values.
pub fn long(rt: *Runtime, v: Value) Error!i32 {
    return rt.toInt32(v);
}

/// A member of a dictionary; `undefined` for a missing dictionary too.
pub fn member(rt: *Runtime, dict: Value, name: []const u8) Error!Value {
    if (dict != .object) return .undefined;
    return dict.object.get(rt, try keyOf(rt, name));
}

pub fn flag(rt: *Runtime, dict: Value, name: []const u8) Error!bool {
    return rt.toBoolean(try member(rt, dict, name));
}

pub fn need(rt: *Runtime, c: *const Call, n: usize) Error!void {
    if (c.args.len < n) return rt.throwType("{d} argument{s} required, but only {d} present", .{ n, if (n == 1) "" else "s", c.args.len });
}

pub fn ofRuntime(rt: *Runtime) *World {
    return @ptrCast(@alignCast(rt.host.ctx.?));
}

/// A `FrozenArray`. Rooted.
pub fn frozen(rt: *Runtime, items: []const Value) Error!Value {
    const o: Value = .{ .object = try rt.newArray(items) };
    try rt.rootValue(o);
    return rt.call(.{ .object = ofRuntime(rt).object_freeze.? }, .undefined, &.{o});
}

/// The values of an iterable or array, rooted for as long as the call.
pub fn sequence(rt: *Runtime, v: Value, out: *std.ArrayList(Value)) Error!void {
    if (v != .object) return rt.throwType("The provided value cannot be converted to a sequence", .{});
    const f = try v.object.getMethod(rt, rt.sym(.iterator)) orelse return rt.throwType("The object must have a callable @@iterator property", .{});
    const it = try rt.call(.{ .object = f }, v, &.{});
    if (it != .object) return rt.throwType("Result of the Symbol.iterator method is not an object", .{});
    try rt.rootValue(it);
    const next = try it.object.get(rt, rt.key(.next));
    try rt.rootValue(next);
    while (true) {
        const r = try rt.call(next, it, &.{});
        if (r != .object) return rt.throwType("Iterator result is not an object", .{});
        if (rt.toBoolean(try r.object.get(rt, rt.key(.done)))) return;
        const x = try r.object.get(rt, rt.key(.value));
        try rt.rootValue(x);
        try out.append(rt.gpa, x);
    }
}
