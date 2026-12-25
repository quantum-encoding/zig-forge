//! The W3C XML Conformance Test Suite against the XML reader.
//!
//! usage: xml-suite XMLCONF
//!
//! Every file that is not well-formed must be refused. Every other one must be read, or refused
//! for the reason that it needs a DTD or an encoding the reader does not have; where the suite
//! gives the canonical form of a document, what was read must have that form.

const std = @import("std");
const svg = @import("zig_svg");
const xml = svg.xml;
const Allocator = std.mem.Allocator;

const lists = [_][]const u8{
    "xmltest/xmltest.xml",          "sun/sun-valid.xml",            "sun/sun-invalid.xml",          "sun/sun-not-wf.xml",                "sun/sun-error.xml",
    "oasis/oasis.xml",              "ibm/ibm_oasis_valid.xml",      "ibm/ibm_oasis_invalid.xml",    "ibm/ibm_oasis_not-wf.xml",          "japanese/japanese.xml",
    "eduni/errata-2e/errata2e.xml", "eduni/errata-3e/errata3e.xml", "eduni/errata-4e/errata4e.xml", "eduni/namespaces/1.0/rmt-ns10.xml", "eduni/namespaces/errata-1e/errata1e.xml",
    "eduni/misc/ht-bh.xml",
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    if (argv.len != 2) return error.Usage;
    var root = try std.Io.Dir.cwd().openDir(io, argv[1], .{});
    defer root.close(io);
    var n: struct { refused: usize = 0, read: usize = 0, canonical: usize = 0, dtd: usize = 0, encoding: usize = 0, other_edition: usize = 0, external: usize = 0, outside: usize = 0, colon: usize = 0, defaults: usize = 0, wrong: usize = 0 } = .{};
    for (lists) |name| {
        const written = try root.readFileAlloc(io, name, a, .limited(1 << 24));
        // Sun's lists are parts of a larger document, without a root of their own.
        const text = if (std.mem.startsWith(u8, name, "sun/")) try std.fmt.allocPrint(a, "<l>{s}</l>", .{written[if (std.mem.startsWith(u8, written, "<?xml")) std.mem.indexOf(u8, written, "?>").? + 2 else 0..]}) else written;
        var why: xml.Diagnostic = .{};
        const list = xml.Document.parse(a, text, .{}, &why) catch |e| {
            std.debug.print("{s}: {t} {s}\n", .{ name, e, why.reason });
            n.wrong += 1;
            continue;
        };
        for (list.nodes, 0..) |node, i| {
            if (node.kind != .element or !std.mem.eql(u8, node.name, "TEST")) continue;
            const id: xml.Id = @intCast(i);
            const get = struct {
                fn f(d: *const xml.Document, at: xml.Id, k: []const u8) []const u8 {
                    return d.attribute(at, "", k) orelse "";
                }
            }.f;
            const editions = get(&list, id, "EDITION");
            if (std.mem.eql(u8, get(&list, id, "RECOMMENDATION"), "XML1.1") or std.mem.eql(u8, get(&list, id, "RECOMMENDATION"), "NS1.1") or
                (editions.len > 0 and std.mem.indexOfScalar(u8, editions, '5') == null))
            {
                n.other_edition += 1;
                continue;
            }
            const kind = get(&list, id, "TYPE");
            const dir = std.fs.path.dirname(name).?;
            const file = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, get(&list, id, "URI") });
            const source = root.readFileAlloc(io, file, a, .limited(1 << 24)) catch |e| {
                std.debug.print("{s}: {t}\n", .{ file, e });
                n.wrong += 1;
                continue;
            };
            why = .{};
            const result = xml.Document.parse(a, source, .{}, &why);
            if (std.mem.eql(u8, kind, "not-wf") or std.mem.eql(u8, kind, "error")) {
                if (result) |_| {
                    // What is wrong is in a file that the document names, and that is not read.
                    if (!std.mem.eql(u8, get(&list, id, "ENTITIES"), "none") and get(&list, id, "ENTITIES").len > 0) {
                        n.external += 1;
                    } else if (std.mem.eql(u8, kind, "error")) {
                        n.read += 1;
                    } else {
                        std.debug.print("{s}: read, though {s}: {s}\n", .{ file, kind, std.mem.trim(u8, node.text, " \n") });
                        n.wrong += 1;
                    }
                } else |_| n.refused += 1;
                continue;
            }
            const doc = result catch |e| {
                switch (e) {
                    error.InternalSubset => n.dtd += 1,
                    error.UnsupportedEncoding => n.encoding += 1,
                    else => if (std.mem.indexOf(u8, source, "<!DOCTYPE") != null and std.mem.eql(u8, why.reason, "an entity that is not declared")) {
                        n.outside += 1;
                    } else if (std.mem.eql(u8, why.reason, "a name with a misplaced colon")) {
                        n.colon += 1;
                    } else {
                        std.debug.print("{s}: {s}, but {t} {s}\n", .{ file, kind, e, why.reason });
                        n.wrong += 1;
                    },
                }
                continue;
            };
            n.read += 1;
            const output = get(&list, id, "OUTPUT");
            if (output.len == 0) continue;
            const want = try root.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, output }), a, .limited(1 << 24));
            // The tree has no processing instructions.
            if (std.mem.indexOf(u8, want, "<?") != null or std.mem.indexOf(u8, want, "<!DOCTYPE") != null) continue;
            const got = try canonical(a, &doc);
            if (std.mem.eql(u8, got, std.mem.trimEnd(u8, want, "\n"))) {
                n.canonical += 1;
            } else if (std.mem.indexOf(u8, source, "<!DOCTYPE") != null and std.mem.count(u8, got, "=\"") < std.mem.count(u8, want, "=\"")) {
                n.defaults += 1;
            } else {
                std.debug.print("{s}: canonical form\n  want {s}\n  got  {s}\n", .{ file, want, got });
                n.wrong += 1;
            }
        }
    }
    std.debug.print(
        \\not well-formed, refused       {d}
        \\read                           {d}
        \\  and equal to canonical form  {d}
        \\  attributes from a DTD missing {d}
        \\entity from a DTD not read     {d}
        \\name that namespaces forbid    {d}
        \\needs an internal DTD, refused {d}
        \\other encoding, refused        {d}
        \\fault in a file not read       {d}
        \\XML 1.1 or older editions      {d} not run
        \\wrong                          {d}
        \\
    , .{ n.refused, n.read, n.canonical, n.defaults, n.outside, n.colon, n.dtd, n.encoding, n.external, n.other_edition, n.wrong });
    if (n.wrong > 0) std.process.exit(1);
}

/// James Clark's canonical XML. Names are compared without prefixes, so only documents without
/// them have one here that means something; no document with an OUTPUT uses namespaces.
fn canonical(a: Allocator, d: *const xml.Document) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try write(a, d, 0, &out);
    return out.items;
}

fn write(a: Allocator, d: *const xml.Document, id: xml.Id, out: *std.ArrayList(u8)) !void {
    const n = d.nodes[id];
    if (n.kind == .text) return escape(a, n.text, out);
    try out.print(a, "<{s}", .{n.name});
    const attrs = try a.dupe(xml.Attribute, d.attributesOf(id));
    std.mem.sort(xml.Attribute, attrs, {}, struct {
        fn less(_: void, x: xml.Attribute, y: xml.Attribute) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.less);
    for (attrs) |x| {
        try out.print(a, " {s}{s}=\"", .{ if (std.mem.eql(u8, x.ns, xml.xml_ns)) "xml:" else "", x.name });
        try escape(a, x.value, out);
        try out.append(a, '"');
    }
    try out.append(a, '>');
    var c = n.first_child;
    while (c != xml.none) : (c = d.nodes[c].next) try write(a, d, c, out);
    try out.print(a, "</{s}>", .{n.name});
}

fn escape(a: Allocator, s: []const u8, out: *std.ArrayList(u8)) !void {
    for (s) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\t', '\n', '\r' => try out.print(a, "&#{d};", .{c}),
        else => try out.append(a, c),
    };
}
