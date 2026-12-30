#!/usr/bin/env python3
"""Break one rule at a time and check that a test notices.

    python3 -I tools/mutate.py <zig> <test262 dir> [--jobs N] [name ...]

Each mutation edits one snippet in a copy of the program, runs `zig build test`, then (if that
stays green) the test262 files named with it. N mutants run at a time. Prints a Markdown table
for MUTATIONS.md; exits 1 if a mutation survives or does not compile.
"""
import concurrent.futures, os, platform, queue, resource, shutil, signal, subprocess, sys, tempfile

here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
os.chdir(here)
zig, t262, only = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2]), sys.argv[3:]
jobs = 1
if only[:1] == ["--jobs"]:
    jobs, only = int(only[1]), only[2:]

def limits():
    # A mutant may remove the engine's own limits; the operating system's still hold.
    resource.setrlimit(resource.RLIMIT_AS, (12 << 30, 12 << 30))
    os.setsid()


def run(cmd, seconds, cwd):
    """(exit status, output); a mutant that never ends is killed with its children."""
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", preexec_fn=limits, cwd=cwd)
    try:
        out, _ = p.communicate(timeout=seconds)
        return p.returncode, out
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        return None, p.communicate()[0]
    except BaseException:
        os.killpg(p.pid, signal.SIGKILL)
        raise


# name, file, old text, new text, what it breaks, test262 prefixes
M = [
    ("fuel", "src/runtime.zig", "            if (left.* < need) {", "            if (false and left.* < need) {", "the instruction budget never runs out", []),
    ("memory-limit", "src/heap.zig", "        if (len > h.limit or h.bytes > h.limit - len) return null;", "        if (h.bytes > 2 << 30) return null;", "the memory limit is 2 GiB whatever the host asked for", []),
    ("native-stack", "src/runtime.zig", "        if (@frameAddress() < rt.native_limit) return rt.stackOverflow();", "        _ = rt;", "native recursion is unchecked", []),
    ("frames", "src/vm.zig", "rt.nframes == rt.frames.len or rt.stack.len - rt.sp < need", "rt.stack.len - rt.sp < need", "no limit on nested calls", []),
    ("sp-restore", "src/vm.zig", "            errdefer rt.sp = sp;\n            try pushCall(rt, f, this, args);", "            errdefer rt.sp = sp - 1;\n            try pushCall(rt, f, this, args);", "a throwing nested call corrupts the stack", ["built-ins/Array/prototype/map/"]),
    ("cut", "src/vm.zig", "            .cut => rt.sp = f.base + f.locals + f.code.nlocals + f.code.readU32(arg),", "            .cut => {},", "operands survive a generator return", []),
    ("temps", "src/heap.zig", "        for (h.temps.items) |c| h.visit(c);\n", "", "values only native code holds are collected", []),
    ("weak-value", "src/trace.zig", "            if (m.data.weak_map.map.get(c)) |x| h.visitValue(x);", "            _ = m.data.weak_map.map.get(c);", "WeakMap values die while their key lives", ["built-ins/WeakMap/"]),
    ("tdz", "src/compiler.zig", "(use.captured or use.pos < x.init_pos or s.kind == .switch_block)) x.needs_tdz = true;", "(false and use.captured)) x.needs_tdz = true;", "uninitialized bindings read as undefined", ["language/statements/let/"]),
    ("redeclare", "src/parser.zig", "                    if (!both_functions) return p.redeclared(name, pos);", "                    _ = both_functions;", "let may be declared twice", ["language/block-scope/syntax/redeclaration/"]),
    ("strict-directive", "src/parser.zig", "                p.lx.strict = true;\n            }\n        }\n        f.kind.strict", "            }\n        }\n        f.kind.strict", "'use strict' in a function is ignored for its parameters", ["language/function-code/", "language/statements/function/"]),
    ("proxy-get", "src/builtins/proxy.zig", "!try rt.sameValue(r, c.value)) return broken(rt, \"get\", k);", "false) return broken(rt, \"get\", k);", "proxy get invariant unchecked", ["built-ins/Proxy/get/"]),
    ("iter-close", "src/vm.zig", "                if (!done) try closeIterator(rt, top(rt, 2).object);", "                _ = done;", "break does not close an iterator", ["language/statements/for-of/"]),
    ("private-brand", "src/vm.zig", "    if (cur != null) return twice(rt, s);", "", "private fields can be added twice", ["language/statements/class/elements/"]),
    ("regexp-empty", "src/regexp.zig", "                    if (pos == m.regs[c.pos_reg] and m.regs[c.reg] > c.min) break :blk false;", "                    _ = c;", "empty loop iterations repeat", []),
    ("regexp-atomic", "src/regexp.zig", "if (e == .restore) {\n                            m.stack.items[w] = e;", "if (e == .restore or w >= mark) {\n                            m.stack.items[w] = e;", "lookahead can be re-entered by backtracking", []),
    ("number-round", "src/number.zig", "        const up = d.digits[k] >= '5';", "        const up = d.digits[k] > '5';", "toFixed rounds halves down", ["built-ins/Number/prototype/toFixed/"]),
    ("array-length", "src/object.zig", "                    if (!o.flags.length_writable) return false;", "", "elements can pass a read-only length", ["built-ins/Array/length/", "built-ins/Object/defineProperty/"]),
    ("verify", "src/bytecode.zig", "            } else if (s.depths[pc] != depth) return error.BadBytecode;", "            }", "the verifier accepts inconsistent stack depths", []),
    ("job-order", "src/runtime.zig", "        const j = rt.jobs.items[rt.jobs_head];", "        std.mem.swap(Job, &rt.jobs.items[rt.jobs_head], &rt.jobs.items[rt.jobs.items.len - 1]);\n        const j = rt.jobs.items[rt.jobs_head];", "promise jobs run last-in first-out", ["built-ins/Promise/"]),

    # The audit's own set (AUDIT.md): containment first, then language rules that containment leans on.
    ("host-construct", "src/vm.zig", "            if (r != .object) return rt.throwType(\"Constructor returned {f}, not an object\", .{rt.fmtValue(r)});\n", "", "a host constructor may return a primitive", []),
    ("arg-room", "src/vm.zig", "    if (rt.stack.len - rt.sp < args.len + 2) return rt.stackOverflow();\n", "", "a long argument list overruns the value stack", []),
    ("resume-room", "src/vm.zig", " or rt.stack.len - rt.sp < co.stack.len + code.max_stack + 8) return", ") return", "resuming a generator near the end of the value stack overruns it", []),
    ("result-root", "src/vm.zig", "    rt.heap.release(m);\n    try rt.rootValue(r);\n    return r;\n}\n\nfn pushCall", "    rt.heap.release(m);\n    return r;\n}\n\nfn pushCall", "a native result is unrooted", []),
    ("fill-check", "src/builtins/binary.zig", "    const now = typed.length(t) orelse return detachedError(rt);\n    const b = bytesOf(t);", "    const now = typed.length(t) orelse n;\n    const b = bytesOf(t);", "fill writes to a buffer detached while converting", ["built-ins/TypedArray/prototype/fill/"]),
    ("copy-check", "src/builtins/binary.zig", "    const now = typed.length(o.data.typed_array) orelse return detachedError(rt);\n    count = @min(count, now -| src, now -| to);", "    const now = typed.length(o.data.typed_array) orelse n;\n    count = @min(count, now -| src, now -| to);", "copyWithin copies in a buffer detached while converting", ["built-ins/TypedArray/prototype/copyWithin/"]),
    ("atomic-check", "src/builtins/binary.zig", "    const n = typed.length(a.t) orelse return detachedError(rt);\n    if (a.i >= n) return rt.throwRange(\"Invalid atomic access index\", .{});\n", "", "Atomics write to a buffer detached while converting", ["built-ins/Atomics/"]),
    ("element-check", "src/builtins/typed_array.zig", "    const raw = try toRaw(rt, t.kind, x);\n    if (!validIndex(t, i)) return;\n", "    if (!validIndex(t, i)) return;\n    const raw = try toRaw(rt, t.kind, x);\n", "an element is stored without a check after converting", ["built-ins/TypedArrayConstructors/internals/Set/"]),
    ("view-bound", "src/builtins/binary.zig", "    if (i + kind.size() > d.len.?) return", "    if (i > d.len.?) return", "DataView reads past its end", ["built-ins/DataView/prototype/getFloat64/"]),
    ("view-detach", "src/builtins/binary.zig", "    if (b.detached) return detachedError(rt);\n    if (i + kind.size()", "    if (i + kind.size()", "DataView ignores a detached buffer", ["built-ins/DataView/prototype/setUint8/"]),
    ("view-order", "src/builtins/binary.zig", "    const proto = try function.prototypeFor(rt, nt, .data_view_prototype);\n    if (b.detached) return detachedError(rt);", "    const proto = try function.prototypeFor(rt, nt, .data_view_prototype);", "a DataView is made over a buffer detached by the prototype getter", ["built-ins/DataView/"]),
    ("typed-bound", "src/builtins/binary.zig", "off + n * kind.size() > b.len) return", "n * kind.size() > b.len) return", "a typed array may start past the room it needs", ["built-ins/TypedArrayConstructors/ctors/"]),
    ("slice-small", "src/builtins/binary.zig", "    if (d.len < n) return rt.throwType(\"Species constructor returned a too small ArrayBuffer\", .{});\n", "", "ArrayBuffer slice writes past a small species result", ["built-ins/ArrayBuffer/prototype/slice/"]),
    ("species-small", "src/builtins/binary.zig", "    if (min) |n| if (lengthNow(r) < n) return", "    if (min) |n| if (n > 1 << 40) return", "a typed array species result may be too small", ["built-ins/TypedArray/prototype/slice/", "built-ins/TypedArray/prototype/map/"]),
    ("species-kind", "src/builtins/binary.zig", "    if (r.data.typed_array.kind.isBig() != kind.isBig()) return", "    if (false) return", "BigInt and Number elements mix through species", ["built-ins/TypedArray/prototype/"]),
    ("remap-limit", "src/heap.zig", "        if (new > mem.len and (new - mem.len > h.limit or h.bytes > h.limit - (new - mem.len))) return null;", "", "growing in place escapes the memory limit", []),
    ("alloc-charge", "src/heap.zig", "        trace.runtimeOf(h).charge(len / 32);\n", "", "allocation is free of charge", []),
    ("collect-charge", "src/heap.zig", "        if (!h.stress) trace.runtimeOf(h).charge(h.visited);\n", "", "collection is free of charge", []),
    ("debt", "src/runtime.zig", "            rt.debt +|= n - rt.fuel;\n", "", "work charged past the current slice is forgotten", []),
    ("interrupt", "src/runtime.zig", "        if (rt.host.interrupt) |f| if (f(rt.host.ctx)) return error.Terminated;\n", "", "the host cannot interrupt", []),
    ("weak-ref", "src/trace.zig", "                o.data.weak_ref = null;\n", "", "WeakRef keeps a dead cell", []),
    ("detach-shape", "src/heap.zig", "        while (s) |c| : (s = c.next) if (!c.marked) trace.detachShape(c);\n", "        while (s) |c| : (s = c.next) {}\n", "a shape table keeps a dead transition", []),
    ("rope-trace", "src/trace.zig", "                h.visit(&r[1].cell);\n", "", "the right half of a rope is not marked", []),
    ("proxy-root", "src/builtins/proxy.zig", "    if (cur) |c| try rt.rootValue(c.value);\n", "", "a target's value is unrooted while the descriptor is read", []),
    ("proxy-revoke", "src/builtins/proxy.zig", "    try rt.heap.root(&h.cell);\n    try rt.heap.root(&t.cell);\n", "", "revoking inside a trap frees target and handler", []),
    ("proxy-define", "src/builtins/proxy.zig", "    if (fixed and c.attr.configurable) return broken(rt, \"defineProperty\", k);\n", "", "a proxy may claim a non-configurable property", ["built-ins/Proxy/defineProperty/"]),
    ("proxy-keys", "src/builtins/proxy.zig", ".found_existing)\n            return rt.throwType(\"'ownKeys' on proxy: trap returned duplicate entries\", .{});", ".found_existing) {}", "ownKeys may repeat a key", ["built-ins/Proxy/ownKeys/"]),
    ("proxy-has", "src/builtins/proxy.zig", "|c| if (!c.attr.configurable or !try t.target.isExtensible(rt)) return broken(rt, \"has\", k);", "|c| if (!c.attr.configurable) return broken(rt, \"has\", k);", "a proxy hides a property of a non-extensible target", ["built-ins/Proxy/has/"]),
    ("json-depth", "src/builtins/json.zig", "    fn value(p: *Parser) Error!Value {\n        try p.rt.checkStack();\n", "    fn value(p: *Parser) Error!Value {\n", "JSON.parse recursion is unchecked", []),
    ("json-out-depth", "src/builtins/json.zig", "        const rt = w.rt;\n        try rt.checkStack();\n", "        const rt = w.rt;\n", "JSON.stringify recursion is unchecked", []),
    ("regexp-depth", "src/regexp.zig", "    fn disjunction(p: *Parser) CompileError!*Node {\n        try p.rt.checkStack();\n", "    fn disjunction(p: *Parser) CompileError!*Node {\n", "pattern nesting is unchecked", []),
    ("regexp-tick", "src/regexp.zig", "        while (true) {\n            try m.rt.tick(1);\n            const ok = switch", "        while (true) {\n            const ok = switch", "matching is free of charge", []),
    ("string-max", "src/string.zig", "    const n = @as(usize, a.len) + b.len;\n    if (n > max_len) return rt.throwRange(\"Invalid string length\", .{});\n", "    const n = @as(usize, a.len) + b.len;\n", "concatenation passes the string length limit", []),
    ("bigint-cap", "src/bigint.zig", "    if (c.bitCountAbs() > max_bits) return", "    if (false) return", "a result may pass the size limit", []),
    ("bigint-exp", "src/bigint.zig", "            if (@as(u64, n) * (base_bits -| 1) > max_bits) return", "            if (false) return", "exponentiation works before it checks the size", []),
    ("bigint-shl", "src/bigint.zig", "n == null or n.? > max_bits) return", "n == null) return", "a shift works before it checks the size", []),
    ("map-first", "src/object.zig", "        while (m.first < m.entries.items.len and !m.entries.items[m.first].live) m.first += 1;\n", "", "a Map used as a queue is scanned from its start", []),
    ("map-clear", "src/object.zig", "        m.index.clearAndFree(rt.gpa);\n        m.first = 0;", "        m.index.clearAndFree(rt.gpa);", "a cleared Map hides new entries", ["built-ins/Map/prototype/"]),
    ("ops-end", "src/bytecode.zig", "        if (next > ops.len) return error.BadBytecode;\n", "        if (next > ops.len + 8) return error.BadBytecode;\n", "the verifier accepts an operand past the end", []),
    ("underflow", "src/bytecode.zig", "        if (d < e[0]) return error.BadBytecode;\n", "        if (d < e[0]) continue;\n", "the verifier accepts an operand stack underflow", []),
    ("promise-once", "src/builtins/promise.zig", "    if (flag.data.boolean) return .undefined;\n", "", "resolving functions work twice", ["built-ins/Promise/"]),
    ("promise-self", "src/builtins/promise.zig", "    if (x.object == o) {", "    if (false) {", "a promise resolved with itself waits for itself", ["built-ins/Promise/"]),
    ("compatible-value", "src/object.zig", "                if (d.value) |x| if (!sameValueFlat(x, c.value)) return false;\n", "", "a frozen value can be redefined", ["built-ins/Object/defineProperty/"]),
    ("import-limit", "src/compiler.zig", "                    if (imports == 65535) return g.tooMany(\"imports\");\n", "", "import slots wrap around", []),
    ("reference-brand", "src/builtins/generator.zig", "    if (c.this != .object or c.this.object.data != .sync_iter) return", "    if (c.this != .object) return", "a sync iterator step trusts its receiver", []),
    ("call-locals", "src/vm.zig", "    try rt.tick((pad + code.nlocals) / 8);\n", "", "a call clears its variables for free", []),
    ("scope-walk", "src/vm.zig", "    try rt.tick(depth / far);\n", "    try rt.tick(0 * depth);\n", "walking out of nested scopes is free", []),
    ("table-marks", "src/churn.zig", "    map.rehash(ctx);\n", "    _ = &ctx;\n", "tables keep the marks of removed entries", []),
    ("bound-level", "src/vm.zig", "try rt.tick(1 + b.args.len", "try rt.tick(b.args.len", "a bound function without arguments is called for free", []),

    # Inline caches (cache.zig) and the fast loop.
    ("cache-add", "src/shape.zig", "            // An inline cache may rest on the property being absent.\n            s.touch(rt);\n", "", "a dictionary gains a property and keeps its id", []),
    ("cache-edit", "src/object.zig", "                        o.shape.entry(i).attr = attr;\n                        o.shape.touch(rt);\n", "                        o.shape.entry(i).attr = attr;\n", "attributes change and the shape keeps its id", []),
    ("cache-class", "src/cache.zig", "            .array, .string, .typed_array => .indexed,\n            .proxy, .namespace => .@\"opaque\",\n", "            .array, .string, .typed_array => .indexed,\n", "a proxy shares its shape with ordinary objects", []),
    ("cache-length", "src/cache.zig", "s == rt.atom(.length) or s.len == 0", "s.len == 0 and rt.nframes == 0", "a cached length answers for an array", []),
    ("cache-proto", "src/cache.zig", "                if (p.shape.id != c.ids[1]) return null;\n                return p.slots.items[c.slot];", "                return p.slots.items[c.slot];", "a prototype's shape is not checked", []),
    ("cache-readonly", "src/cache.zig", "if (kind == .own and !attr.writable) .own_read_only else kind", "kind", "a store uses the cache of a read-only property's read", []),
    ("cache-extensible", "src/cache.zig", "                if (!o.flags.extensible) return false;\n", "", "a cached store extends a non-extensible object", []),
    ("cache-define", "src/cache.zig", "c.kind != .define or !o.flags.extensible)", "c.kind != .define)", "a cached class field is added to a non-extensible object", []),
    ("cache-chain", "src/cache.zig", "                    if (q.shape.id != id) return false;\n", "", "a cached store misses a new setter on a prototype", []),
    ("cache-end", "src/cache.zig", "                } else if (p != null) return false;\n                return c.append", "                }\n                return c.append", "a cached store ignores the rest of a long prototype chain", []),
    ("cache-lex", "src/scope.zig", "        r.lex_id = rt.next_shape_id;\n", "", "a new top-level let is not noticed", []),
    ("cache-const", "src/cache.zig", "(writing and b.constant)", "false", "a cached store writes a constant", []),
    ("cache-trace", "src/bytecode.zig", "        for (c.caches) |*x| x.trace(h);\n", "", "a cached shape is collected", []),
    ("fast-frames", "src/fast.zig", "rt.nframes == rt.frames.len or stack.len - sp < more", "stack.len - sp < more", "fast calls ignore the frame limit", []),
    ("fast-locals", "src/fast.zig", "            const units = 1 + more / 8;", "            const units = 1;", "fast calls clear their variables for free", []),
    ("fast-scope", "src/fast.zig", "            if (depth >= vm.far) return;\n            const x", "            const x", "fast reads walk out of nested scopes for free", []),
    ("fast-room", "src/fast.zig", "rt.nframes == rt.frames.len or stack.len - sp < more + to.max_stack + 8", "rt.nframes == rt.frames.len", "fast calls ignore the end of the value stack", []),
    ("fast-hole", "src/fast.zig", "            return if (x == .empty) null else x;", "            return x;", "an array hole reaches the script", ["built-ins/Array/prototype/"]),
    ("fast-class", "src/fast.zig", "            if (to.kind.class_constructor) return;\n", "", "a class constructor is called without new", ["language/statements/class/"]),
    ("fast-tdz", "src/fast.zig", "op == .get_env_check and x == .empty", "op == .get_env_check and x == .empty and sp == 0", "an uninitialized binding reaches the script", ["language/statements/let/"]),
    # The shortcuts around objects a script could have changed.
    ("append-proto", "src/object.zig", "            if (q.elements.items.len != 0 or q.sparse != null) return false;\n", "", "push ignores setters on Array.prototype", []),
    ("append-exotic", "src/object.zig", "            if (q.data != .array and cache.Class.of(q.data) != .plain) return false;\n", "", "push ignores a proxy on the prototype chain", []),
    ("append-length", "src/object.zig", "if (!f.extensible or !f.length_writable or i", "if (!f.extensible or i", "push ignores a read-only length", []),
    ("append-extensible", "src/object.zig", "if (!f.extensible or !f.length_writable or i", "if (!f.length_writable or i", "push extends a non-extensible array", []),
    ("define-extensible", "src/object.zig", "o.sparse == null and o.flags.extensible) {\n            const i", "o.sparse == null) {\n            const i", "a non-extensible array from a species constructor grows", []),
    ("iter-next", "src/vm.zig", "                if (f.f != array.iteratorNext) break :direct;\n", "", "for-of ignores a replaced next", []),
    ("iter-raw", "src/vm.zig", "                if (co.signal == .yield and co.raw) return unwrapStep(rt, rec, x);\n", "", "yield* results reach the loop unopened", []),
    ("iter-kind", "src/vm.zig", "(f.magic & 1 == 0) != m.is_map", "m.is_map != m.is_map", "a Set iterator accepts a Map iterator's next", []),
    ("exec-replaced", "src/builtins/regexp.zig", " and f.object.data.native.f == exec and", " and", "a replaced exec is not called", []),
    ("exec-flags", "src/builtins/regexp.zig", "p.flags.global != global or ", "global != global or ", "a changed flags property is ignored", []),
    ("exec-lastindex", "src/builtins/regexp.zig", "o.slots.items[last] != .number", "last > o.slots.items.len", "lastIndex is not converted", []),
    ("instance-own", "src/convert.zig", " and own.object.data.native.f == function.hasInstance", "", "a native Symbol.hasInstance is not called", []),
    ("host-cache", "src/cache.zig", "if (h.tag.exotic == null) .plain else .@\"opaque\"", "if (h.tag.exotic == null) .plain else .plain", "a property only the host knows of is read from a cache", []),
    ("host-roots", "src/runtime.zig", "        if (rt.host.roots) |f| f(rt.host.ctx, h);\n", "", "what the host holds is collected", []),
    ("host-marked", "src/heap.zig", "        if (rt.host.marked) |f| f(rt.host.ctx, h);\n", "        _ = rt;\n", "the host never hears what dies", []),
    ("host-trace", "src/object.zig", "            .host => |x| if (x.tag.trace) |f| f(x.ptr, h),", "            .host => {},", "what a host object keeps alive is collected", []),
    ("host-set", "src/object.zig", "            if (try f(rt, start, key, value)) |ok| return ok;\n", "            if (try f(rt, start, key, value)) |ok| if (ok) return ok;\n", "a refused write goes to an ordinary property", []),
    ("host-delete", "src/object.zig", "                } else if (try x.get_own(rt, o, key) != null) return false;\n            },\n            else => {},\n        }\n        const p = (try o.getOwnNoProxy(rt, key)) orelse return true;", "                }\n            },\n            else => {},\n        }\n        const p = (try o.getOwnNoProxy(rt, key)) orelse return true;", "a fixed property of the host can be deleted", []),
    ("host-meta", "src/module.zig", "    if (rt.host.import_meta) |f| try f(rt.host.ctx, rt, m, o);\n", "", "import.meta stays empty", []),
]


SKIP = shutil.ignore_patterns(".zig-cache", "zig-out")
top = tempfile.mkdtemp(prefix="mutate")
trees = queue.Queue()


def build(tree, step, seconds):
    # A directory of its own for each worker: the local cache lives in it.
    # Zig's own backend is faster, but build.zig refuses it on aarch64.
    fast = ["-Dllvm=false"] if platform.machine() in ("x86_64", "AMD64") else []
    return run([zig, "build", step, "-j2"] + fast, seconds, tree)


def judge(m):
    name, path, old, new, what, tests = m
    tree = trees.get()
    path_in_tree = os.path.join(tree, path)
    src = open(os.path.join(here, path)).read()
    try:
        if src.count(old) != 1:
            return "**snippet found %d times**" % src.count(old), ""
        open(path_in_tree, "w").write(src.replace(old, new))
        # Compile first, so a hang can only be the mutant's tests.
        rc, log = build(tree, "worker", 600)
        if rc != 0:
            return "**did not compile**", (log.split("error: ") + [""])[1].split("\n")[0]
        rc, log = build(tree, "test", 900)
        if rc is None:
            return "red", "unit: a test never ended"
        if rc:
            reds = sorted({l.split("'")[1].replace("hostile_tests.", "").replace("tests.", "").replace("test.", "") for l in log.splitlines() if l.startswith("error: '")})
            return "red", "unit: " + ("; ".join(reds) or "test process crashed")
        if tests:
            rc, log = run([sys.executable, "-I", "tools/test262.py", t262, "zig-out/bin/test262-worker"] + tests + ["--jobs", "2"], 1200, tree)
            fails = int(log.split("fail ")[1].split()[0]) if "fail " in log else -1
            if fails < 0:
                return "**no test262 summary**", log[-80:].replace("\n", " ")
            if fails:
                return "red", "test262: %d files under %s" % (fails, ", ".join(tests))
        return "**survived**", ""
    finally:
        open(path_in_tree, "w").write(src)
        # Every mutant adds a few hundred megabytes of builds.
        shutil.rmtree(os.path.join(tree, ".zig-cache"), ignore_errors=True)
        trees.put(tree)


for i in range(jobs):
    shutil.copytree(here, os.path.join(top, str(i)), ignore=SKIP)
    trees.put(os.path.join(top, str(i)))
todo = [m for m in M if not only or m[0] in only]
bad = 0
print("| mutation | file | result | noticed by |\n|---|---|---|---|")
with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
    for m, (result, by) in zip(todo, pool.map(judge, todo)):
        bad += result != "red"
        print("| `%s`: %s | `%s` | %s | %s |" % (m[0], m[4], m[1], result, by), flush=True)
print("\n%d mutations, %d red" % (len(todo), len(todo) - bad))
sys.exit(1 if bad else 0)
