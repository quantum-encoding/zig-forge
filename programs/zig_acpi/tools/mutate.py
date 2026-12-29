#!/usr/bin/env python3
"""Break one rule at a time and see which test notices.

    python3 -I tools/mutate.py [-j N] ZIG [id ...]   # from programs/zig_acpi

Works on a copy in $TMPDIR (with its build cache, left there), so the tree is never
touched. Each mutation replaces one snippet
that must occur exactly once, runs the suite named with it (`zig build test-<suite>`), and must
turn at least one test red. A mutation that does not compile is an error of this list, not a
catch. Prints the table for MUTATIONS.md; exit 1 if any survived or did not compile.
"""
import os, re, shutil, signal, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
M = [
    # id, what is broken, file, find, replace, suite
    ("checksum", "a table with a wrong checksum is taken", "table.zig", "if (sum != 0) return error.BadChecksum;", "", "load"),
    ("signature", "any table is taken for bytecode", "table.zig", "} else return error.NotBytecode;", "}", "load"),
    ("table-short", "a table may be shorter than its header", "table.zig", "if (len < HEADER) return error.BadLength;", "if (len < 9) return error.BadLength;", "load"),
    ("table-long", "a table may be longer than its bytes", "table.zig", "if (len > bytes.len) return error.Truncated;", "if (len > bytes.len + 1) return error.Truncated;", "load"),
    ("read-end", "a number may lie past the end", "code.zig", "if (n > r.end - r.at) return error.Truncated;", "if (n > r.code.len - r.at) return error.Truncated;", "hostile load"),
    ("package-end", "a length may reach past what it lies in", "code.zig", "if (n > r.end - start) return error.Truncated;", "", "hostile"),
    ("package-back", "a length may end before itself", "code.zig", "if (start + n < r.at) return error.BadLength;", "", "hostile"),
    ("search-up", "a plain name is not looked for upwards", "namespace.zig", "if (name.isSimple()) {", "if (name.isSimple() and from.parent == null) {", "load"),
    ("search-path", "a name with a path is looked for upwards", "code.zig", "return !n.from_root and n.up == 0 and n.count() == 1;", "return !n.from_root and n.count() == 1;", "load"),
    ("twice", "a name may be given twice", "namespace.zig", "if (s.child(parent, name) != null) return error.Exists;", "", "load"),
    ("limit-names", "names without end", "namespace.zig", "if (s.count >= s.limit) return error.TooMany;", "", "hostile"),
    ("limit-depth", "one more than the depth is allowed", "interpreter.zig", "if (i.frames.items.len >= i.limits.depth) return error.TooDeep;", "if (i.frames.items.len > i.limits.depth) return error.TooDeep;", "hostile"),
    ("limit-steps", "four times the steps are allowed", "interpreter.zig", "if (i.steps +| i.space.looked / 16 > i.limits.steps) {", "if (i.steps +| i.space.looked / 16 > 4 *| i.limits.steps) {", "hostile"),
    ("limit-search", "searching costs nothing", "interpreter.zig", "i.steps +| i.space.looked / 16 >", "i.steps >", "hostile"),
    ("limit-buffer", "a big buffer costs nothing", "interpreter.zig", "const len = @max(from.len, @as(usize, @intCast(says)));\n                i.steps += len / 64;", "const len = @max(from.len, @as(usize, @intCast(says)));", "load run hostile"),
    ("limit-package", "a big package costs nothing", "interpreter.zig", "i.steps += says / 4;", "", "load run hostile"),
    ("limit-memory", "memory without end", "memory.zig", "return new <= old or new - old <= m.limit - m.used;", "return new <= old or m.limit != 1;", "hostile"),
    ("width-any", "any table says how wide numbers are", "interpreter.zig", "if (std.mem.eql(u8, &t.signature, \"DSDT\")) i.wide", "i.wide", "load"),
    ("width-cut", "numbers of 32 bits are not cut", "interpreter.zig", "return convert.cut(x, i.wide);", "return convert.cut(x, i.wide or x != 0);", "load"),
    ("else-taken", "the Else of a taken If runs, too", "interpreter.zig", ".taken => try i.passElse(),", ".taken => {},", "load"),
    ("part-outside", "a part may lie outside its buffer", "interpreter.zig", "if (len == 0 or at > all or len > all - at) return error.OutOfRange;", "if (len > all +| at) return error.OutOfRange;", "load"),
    ("extra-elements", "elements past the end of a package are kept", "interpreter.zig", "if (n < items.len) items[n] = v else i.drop(v);", "if (n < items.len) items[n] = v;", "load run hostile"),
    ("leave-out", "after a broken term nothing is loaded", "interpreter.zig", "next = if (p.sized) i.r.end else p.outer_end;", "next = p.outer_end;", "load run hostile"),
    ("own-value", "a name shares its value with where it came from", "interpreter.zig", "const own = try i.copyOf(p.value(1));", "const own = p.value(1).share();", "load run hostile"),
    ("touch-none", "regions are read when nothing may be touched", "field.zig", "if (a.touch == .nothing) return error.NotAllowed;", "", "run"),
    ("touch-reads", "regions are written when they may only be read", "field.zig", "if (a.touch != .all) return error.NotAllowed;", "", "run"),
    ("table-written", "a table can be written through a region", "field.zig", "if (region.object == .region and region.object.region.table != null) return error.Refused;", "", "run"),
    ("region-end", "an access may lie past its region", "field.zig", "if (at > r.length or bytes > r.length - at) return error.OutsideRegion;", "", "load run hostile"),
    ("preserve", "the neighbours of a field are overwritten", "field.zig", "0 => std.mem.writeInt(u64, &raw, try one(a, .read, f, at / 8, n, 0), .little),", "0 => {},", "run"),
    ("access-steps", "accesses cost nothing", "field.zig", "if (a.steps.* > a.most) return error.TooLong;", "", "load run hostile"),
    ("serialized", "a method may take locks in any order", "interpreter.zig", "if (m.level < i.sync) return error.BadLock;", "", "run"),
    ("not-held", "a lock that nobody has is given back", "interpreter.zig", "if (m.held == 0) return error.NotHeld;", "if (m.held == 0) return i.finish(null);", "run"),
    ("sleep-limit", "sleeping has no limit", "interpreter.zig", "if (i.waited > i.limits.wait_ns) return error.TooLong;", "", "run"),
    ("wait-forever", "a wait without an end sleeps", "interpreter.zig", "if (ms == 0xFFFF) return error.WaitsForever;", "", "run"),
    ("made-names", "a method's names stay when it ends", "interpreter.zig", "if (!n.gone) i.space.remove(n);", "", "run"),
    ("held-after", "a lock stays taken after an evaluation", "interpreter.zig", "if (n.object == .mutex) n.object.mutex.held = 0;", "", "run"),
    ("circular", "references are followed without end", "interpreter.zig", "for (0..32) |_| {\n            const v = switch (r) {", "while (true) {\n            const v = switch (r) {", "load run hostile"),
    ("by-zero", "a division by zero gives zero", "interpreter.zig", "if (b == 0) return error.DivideByZero;\n                try i.storeAt", "if (b == 0) return i.number(0);\n                try i.storeAt", "run"),
    ("element-operand", "an element's reference is no operand", "interpreter.zig", "try i.operands(p);\n", "", "run"),
    ("argument-device", "a device that was handed over is written to", "interpreter.zig", ".data, .field, .method => return i.storeNode(n, v, if (how == .copy) .copy else .direct),", ".data, .field, .method, .event, .device => return i.storeNode(n, v, if (how == .copy) .copy else .direct),", "run"),
    ("end-tag", "an end tag may be cut off", "convert.zig", "return if (list.len - at < 2) error.BadResource else at;", "return at;", "run"),
    ("absent-init", "an absent device is started", "start.zig", "if (!status.present) return s.next(status.working);", "if (!status.present and !status.working) return s.next(false);", "run"),
    ("regions-first", "_REG is called for kinds that nobody serves", "start.zig", "x.object.region.space == wanted) return method;", "x.object.region.space != 255 -% (wanted -% wanted)) return method;", "load run hostile"),
    ("list-end", "a list may end without its end tag", "resource.zig", "if (rest.len == 0) return error.BadResource;", "if (rest.len == 0) return null;", "resource"),
    ("item-long", "an item may reach past its list", "resource.zig", "if (len > rest.len) return error.BadResource;", "if (len > rest.len) return null;", "resource"),
    ("serial-short", "a serial bus's item may be shorter than its fields", "resource.zig", "if (d.len < 12) return error.BadResource;", "", "resource"),
    ("serial-kind", "every serial bus is taken for I2C", "resource.zig", "if (d[5] != 1) return .{ .other = d[0] };", "", "resource"),
    ("serial-data", "the bus's own part may be too short, or longer than the item", "resource.zig", "if (word(d, 10) < 6 or name > d.len) return error.BadResource;", "", "resource"),
    ("gpio-short", "a pin's item may be shorter than its fields", "resource.zig", "if (d.len < 23) return error.BadResource;", "", "resource"),
    ("gpio-kind", "pins that do not interrupt are taken for those that do", "resource.zig", "if (d[4] != 0) return .{ .other = d[0] };", "", "resource"),
    ("gpio-order", "the list of pins may lie anywhere", "resource.zig", "if (pins < 23 or name < pins or name > d.len or (name - pins) % 2 != 0) return error.BadResource;", "", "resource"),
    ("gpio-odd", "half a pin", "resource.zig", " or (name - pins) % 2 != 0) return", ") return", "resource"),
    ("gpio-inside", "the pins may lie in the item's own fields", "resource.zig", "if (pins < 23 or name < pins", "if (name < pins", "resource"),
    ("interrupt-count", "more interrupts than the item has", "resource.zig", "if (d.len < 5 or d.len < 5 + 4 * @as(usize, d[4])) return error.BadResource;", "if (d.len < 5) return error.BadResource;", "resource"),
    ("name-end", "a controller's name may have no end", "resource.zig", "orelse return error.BadResource];\n", "orelse d.len];\n", "resource"),
    ("shadow-write", "a write reaches the machine", "shadow.zig", "        s.tell(.kept, at, value);\n", "        s.tell(.kept, at, value);\n        if (s.machine.write) |f| try f(s.machine.ctx, at, value);\n", "resource"),
    ("shadow-forgets", "what was written is not read back", "shadow.zig", "for (0..at.bytes) |k| s.kept.putAssumeCapacity(key(at, k), @truncate(value >> @intCast(8 * k)));", "", "resource"),
    ("shadow-part", "a read that is partly written is the machine's alone", "shadow.zig", "x = x & ~(@as(u64, 0xFF) << shift) | @as(u64, b) << shift;", "if (mine == at.bytes) x |= @as(u64, b) << shift;", "resource"),
    ("shadow-device", "PCI devices share what is written", "shadow.zig", ".region = if (at.space == 2) at.region else null", ".region = null", "resource"),
    ("shadow-region", "memory is another one in each region", "shadow.zig", ".region = if (at.space == 2) at.region else null", ".region = at.region", "resource"),
    ("shadow-register", "a device's register is read", "shadow.zig", "0 => s.plain(s.machine.ctx, at.address, at.bytes),", "0 => s.plain(s.machine.ctx, at.address, at.bytes) or true,", "resource"),
    ("shadow-port", "ports are read", "shadow.zig", "            else => false,\n", "            else => true,\n", "resource"),
    ("shadow-pci", "PCI configuration is read past its end", "shadow.zig", "2 => end <= 4096,", "2 => end <= 8192,", "resource"),
    ("shadow-wrap", "an address may go round", "shadow.zig", "std.math.add(u64, at.address, at.bytes) catch return false;", "at.address +% at.bytes;", "resource"),
    ("shadow-full", "writes are kept without end", "shadow.zig", "if (s.kept.count() + at.bytes > s.most) return error.Refused;", "", "resource"),
    ("shadow-silent", "a refused read is not told", "shadow.zig", "errdefer s.tell(.refused_read, at, 0);", "", "resource"),
    ("shadow-silent-write", "a refused write is not told", "shadow.zig", "errdefer s.tell(.refused_write, at, value);", "", "resource"),
]


def main():
    # A terminal that goes, or a kill, ends the suites too: they have sessions of their own.
    for s in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(s, lambda *_: sys.exit(1))
    args = sys.argv[1:]
    if args[0] == "-j":  # N workers, each with a copy and a cache of its own
        n, zig = int(args[1]), args[2]
        names = args[3:] or [m[0] for m in M]
        print("| mutation | file | result | tests red |\n|---|---|---|---|", flush=True)
        workers = [subprocess.Popen([sys.executable, "-I", os.path.abspath(__file__), zig] + names[i::n], stdout=subprocess.PIPE, text=True) for i in range(n) if names[i::n]]
        try:
            rows = [w.communicate()[0].splitlines()[2:] for w in workers]
        finally:
            for w in workers:
                if w.poll() is None:
                    w.terminate()
        print("\n".join(sorted(sum(rows, []), key=lambda r: names.index(r.split("`")[1]))))
        sys.exit(max(w.returncode for w in workers))
    zig, only = os.path.abspath(args[0]), set(args[1:])
    work = tempfile.mkdtemp(prefix="zacpi-mut-")
    copy = work + "/p"
    shutil.copytree(HERE, copy, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
    bad = 0
    print("| mutation | file | result | tests red |\n|---|---|---|---|")
    for name, what, file, find, replace, suite in M:
        if only and name not in only:
            continue
        path = "%s/src/%s" % (copy, file)
        text = open(path).read()
        if text.count(find) != 1:
            bad += 1
            print("| `%s`: %s | `src/%s` | **snippet found %d times** | |" % (name, what, file, text.count(find)), flush=True)
            continue
        open(path, "w").write(text.replace(find, replace))
        try:
            r = subprocess.Popen([zig, "build", *("test-" + x for x in suite.split()), "-j2", "--cache-dir", work + "/cache"], cwd=copy, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
            out, code = r.communicate(timeout=600)[0], r.returncode
        except subprocess.TimeoutExpired:
            # The test program, too, not only the build that started it.
            os.killpg(r.pid, signal.SIGKILL)
            r.wait()
            out, code = "error: 'hang.test.(the suite did not end)' failed", 1
        except BaseException:
            os.killpg(r.pid, signal.SIGKILL)
            raise
        finally:
            open(path, "w").write(text)
        if re.search(r"DiskQuota|NoSpaceLeft|quota exceeded", out):
            sys.exit("out of disk space in %s; results from here on would mean nothing" % work)
        red = sorted(set(re.findall(r"error: '[\w.]*?\.test\.(.*?)' (?:failed|leaked|terminated|crashed|logged)", out)))
        if not red and code and re.search(r"panic|terminated|signal|crash", out):
            red = ["(the suite crashed)"]
        if code and not red:
            result = "**does not compile**"
            sys.stderr.write(out[:1500] + "\n")
        else:
            result = "red" if red else "**survived**"
        bad += not result == "red"
        shown = "; ".join(red[:3]) + ("; and %d more" % (len(red) - 3) if len(red) > 3 else "")
        print("| `%s`: %s | `src/%s` | %s | %d: %s |" % (name, what, file, result, len(red), shown), flush=True)
    sys.exit(1 if bad else 0)


main()
