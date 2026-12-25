//! The variables and rules that every makefile starts with. They are those that
//! `make -p -f /dev/null` of GNU make 4.4.1 prints, so that makefiles mean the same.
const std = @import("std");
const make = @import("make.zig");
const vars = @import("vars.zig");
const files = @import("files.zig");
const rules = @import("rules.zig");
const text = @import("text.zig");
const Make = make.Make;
const Error = make.Error;

pub const features = "target-specific order-only second-expansion else-if shortest-stem undefine oneshell nocomment grouped-target extra-prereqs notintermediate shell-export archives jobserver jobserver-fifo output-sync check-symlink";

const suffixes = ".out .a .ln .o .c .cc .C .cpp .p .f .F .m .r .y .l .ym .yl .s .S .mod .sym .def .h .info .dvi .tex .texinfo .texi .txinfo .w .ch .web .sh .elc .el";

const variables = [_][2][]const u8{
    .{ "PREPROCESS.S", "$(CPP) $(CPPFLAGS)" },
    .{ "COMPILE.m", "$(OBJC) $(OBJCFLAGS) $(CPPFLAGS) $(TARGET_ARCH) -c" },
    .{ "ARFLAGS", "-rv" },
    .{ "AS", "as" },
    .{ "AR", "ar" },
    .{ "OBJC", "cc" },
    .{ "LINK.S", "$(CC) $(ASFLAGS) $(CPPFLAGS) $(LDFLAGS) $(TARGET_MACH)" },
    .{ "LINK.s", "$(CC) $(ASFLAGS) $(LDFLAGS) $(TARGET_MACH)" },
    .{ "COFLAGS", "" },
    .{ "COMPILE.mod", "$(M2C) $(M2FLAGS) $(MODFLAGS) $(TARGET_ARCH)" },
    .{ "LINK.o", "$(CC) $(LDFLAGS) $(TARGET_ARCH)" },
    .{ "TEXI2DVI", "texi2dvi" },
    .{ "LEX.l", "$(LEX) $(LFLAGS) -t" },
    .{ "COMPILE.c", "$(CC) $(CFLAGS) $(CPPFLAGS) $(TARGET_ARCH) -c" },
    .{ "LINK.f", "$(FC) $(FFLAGS) $(LDFLAGS) $(TARGET_ARCH)" },
    .{ "TANGLE", "tangle" },
    .{ "PREPROCESS.F", "$(FC) $(FFLAGS) $(CPPFLAGS) $(TARGET_ARCH) -F" },
    .{ "COMPILE.p", "$(PC) $(PFLAGS) $(CPPFLAGS) $(TARGET_ARCH) -c" },
    .{ "M2C", "m2c" },
    .{ "COMPILE.cpp", "$(COMPILE.cc)" },
    .{ "TEX", "tex" },
    .{ "F77FLAGS", "$(FFLAGS)" },
    .{ "COMPILE.def", "$(M2C) $(M2FLAGS) $(DEFFLAGS) $(TARGET_ARCH)" },
    .{ "CTANGLE", "ctangle" },
    .{ "COMPILE.C", "$(COMPILE.cc)" },
    .{ "YACC.m", "$(YACC) $(YFLAGS)" },
    .{ "LINK.C", "$(LINK.cc)" },
    .{ "LINK.c", "$(CC) $(CFLAGS) $(CPPFLAGS) $(LDFLAGS) $(TARGET_ARCH)" },
    .{ "LINK.F", "$(FC) $(FFLAGS) $(CPPFLAGS) $(LDFLAGS) $(TARGET_ARCH)" },
    .{ "FC", "f77" },
    .{ "LINT", "lint" },
    .{ "PC", "pc" },
    .{ "LEX.m", "$(LEX) $(LFLAGS) -t" },
    .{ "CPP", "$(CC) -E" },
    .{ "LINK.cc", "$(CXX) $(CXXFLAGS) $(CPPFLAGS) $(LDFLAGS) $(TARGET_ARCH)" },
    .{ "CHECKOUT,v", "+$(if $(wildcard $@),,$(CO) $(COFLAGS) $< $@)" },
    .{ "COMPILE.f", "$(FC) $(FFLAGS) $(TARGET_ARCH) -c" },
    .{ "COMPILE.r", "$(FC) $(FFLAGS) $(RFLAGS) $(TARGET_ARCH) -c" },
    .{ "COMPILE.S", "$(CC) $(ASFLAGS) $(CPPFLAGS) $(TARGET_MACH) -c" },
    .{ "GET", "get" },
    .{ "LINK.r", "$(FC) $(FFLAGS) $(RFLAGS) $(LDFLAGS) $(TARGET_ARCH)" },
    .{ "MAKEINFO", "makeinfo" },
    .{ "PREPROCESS.r", "$(FC) $(FFLAGS) $(RFLAGS) $(TARGET_ARCH) -F" },
    .{ "LINK.m", "$(OBJC) $(OBJCFLAGS) $(CPPFLAGS) $(LDFLAGS) $(TARGET_ARCH)" },
    .{ "LINK.p", "$(PC) $(PFLAGS) $(CPPFLAGS) $(LDFLAGS) $(TARGET_ARCH)" },
    .{ "YACC", "yacc" },
    .{ "RM", "rm -f" },
    .{ "WEAVE", "weave" },
    .{ "F77", "$(FC)" },
    .{ "CWEAVE", "cweave" },
    .{ "YACC.y", "$(YACC) $(YFLAGS)" },
    .{ "LINK.cpp", "$(LINK.cc)" },
    .{ "CO", "co" },
    .{ "OUTPUT_OPTION", "-o $@" },
    .{ "COMPILE.s", "$(AS) $(ASFLAGS) $(TARGET_MACH)" },
    .{ "LEX", "lex" },
    .{ "LINT.c", "$(LINT) $(LINTFLAGS) $(CPPFLAGS) $(TARGET_ARCH)" },
    .{ "COMPILE.F", "$(FC) $(FFLAGS) $(CPPFLAGS) $(TARGET_ARCH) -c" },
    .{ "LD", "ld" },
    .{ "CXX", "g++" },
    .{ "CC", "cc" },
    .{ "COMPILE.cc", "$(CXX) $(CXXFLAGS) $(CPPFLAGS) $(TARGET_ARCH) -c" },
};

const link_tail = " $^ $(LOADLIBES) $(LDLIBS) -o $@";
const suffix_rules = [_][2][]const u8{
    .{ ".o", "$(LINK.o)" ++ link_tail },
    .{ ".s", "$(LINK.s)" ++ link_tail },
    .{ ".S", "$(LINK.S)" ++ link_tail },
    .{ ".c", "$(LINK.c)" ++ link_tail },
    .{ ".cc", "$(LINK.cc)" ++ link_tail },
    .{ ".C", "$(LINK.C)" ++ link_tail },
    .{ ".cpp", "$(LINK.cpp)" ++ link_tail },
    .{ ".f", "$(LINK.f)" ++ link_tail },
    .{ ".m", "$(LINK.m)" ++ link_tail },
    .{ ".p", "$(LINK.p)" ++ link_tail },
    .{ ".F", "$(LINK.F)" ++ link_tail },
    .{ ".r", "$(LINK.r)" ++ link_tail },
    .{ ".mod", "$(COMPILE.mod) -o $@ -e $@ $^" },
    .{ ".def.sym", "$(COMPILE.def) -o $@ $<" },
    .{ ".sh", "cat $< >$@ \n chmod a+x $@" },
    .{ ".s.o", "$(COMPILE.s) -o $@ $<" },
    .{ ".S.o", "$(COMPILE.S) -o $@ $<" },
    .{ ".c.o", "$(COMPILE.c) $(OUTPUT_OPTION) $<" },
    .{ ".cc.o", "$(COMPILE.cc) $(OUTPUT_OPTION) $<" },
    .{ ".C.o", "$(COMPILE.C) $(OUTPUT_OPTION) $<" },
    .{ ".cpp.o", "$(COMPILE.cpp) $(OUTPUT_OPTION) $<" },
    .{ ".f.o", "$(COMPILE.f) $(OUTPUT_OPTION) $<" },
    .{ ".m.o", "$(COMPILE.m) $(OUTPUT_OPTION) $<" },
    .{ ".p.o", "$(COMPILE.p) $(OUTPUT_OPTION) $<" },
    .{ ".F.o", "$(COMPILE.F) $(OUTPUT_OPTION) $<" },
    .{ ".r.o", "$(COMPILE.r) $(OUTPUT_OPTION) $<" },
    .{ ".mod.o", "$(COMPILE.mod) -o $@ $<" },
    .{ ".c.ln", "$(LINT.c) -C$* $<" },
    .{ ".y.ln", "$(YACC.y) $< \n $(LINT.c) -C$* y.tab.c \n $(RM) y.tab.c" },
    .{ ".l.ln", "@$(RM) $*.c\n $(LEX.l) $< > $*.c\n$(LINT.c) -i $*.c -o $@\n $(RM) $*.c" },
    .{ ".y.c", "$(YACC.y) $< \n mv -f y.tab.c $@" },
    .{ ".l.c", "@$(RM) $@ \n $(LEX.l) $< > $@" },
    .{ ".ym.m", "$(YACC.m) $< \n mv -f y.tab.c $@" },
    .{ ".lm.m", "@$(RM) $@ \n $(LEX.m) $< > $@" },
    .{ ".F.f", "$(PREPROCESS.F) $(OUTPUT_OPTION) $<" },
    .{ ".r.f", "$(PREPROCESS.r) $(OUTPUT_OPTION) $<" },
    .{ ".l.r", "$(LEX.l) $< > $@ \n mv -f lex.yy.r $@" },
    .{ ".S.s", "$(PREPROCESS.S) $< > $@" },
    .{ ".texinfo.info", "$(MAKEINFO) $(MAKEINFO_FLAGS) $< -o $@" },
    .{ ".texi.info", "$(MAKEINFO) $(MAKEINFO_FLAGS) $< -o $@" },
    .{ ".txinfo.info", "$(MAKEINFO) $(MAKEINFO_FLAGS) $< -o $@" },
    .{ ".tex.dvi", "$(TEX) $<" },
    .{ ".texinfo.dvi", "$(TEXI2DVI) $(TEXI2DVI_FLAGS) $<" },
    .{ ".texi.dvi", "$(TEXI2DVI) $(TEXI2DVI_FLAGS) $<" },
    .{ ".txinfo.dvi", "$(TEXI2DVI) $(TEXI2DVI_FLAGS) $<" },
    .{ ".w.c", "$(CTANGLE) $< - $@" },
    .{ ".web.p", "$(TANGLE) $<" },
    .{ ".w.tex", "$(CWEAVE) $< - $@" },
    .{ ".web.tex", "$(WEAVE) $<" },
};

const PatternRule = struct { []const u8, []const []const u8, bool, []const u8 };
const pattern_rules = [_]PatternRule{
    .{ "(%)", &.{"%"}, false, "$(AR) $(ARFLAGS) $@ $<" },
    .{ "%.out", &.{"%"}, false, "@rm -f $@ \n cp $< $@" },
    .{ "%.c", &.{ "%.w", "%.ch" }, false, "$(CTANGLE) $^ $@" },
    .{ "%.tex", &.{ "%.w", "%.ch" }, false, "$(CWEAVE) $^ $@" },
    .{ "%", &.{"%,v"}, true, "$(CHECKOUT,v)" },
    .{ "%", &.{"RCS/%,v"}, true, "$(CHECKOUT,v)" },
    .{ "%", &.{"RCS/%"}, true, "$(CHECKOUT,v)" },
    .{ "%", &.{"s.%"}, true, "$(GET) $(GFLAGS) $(SCCS_OUTPUT_OPTION) $<" },
    .{ "%", &.{"SCCS/s.%"}, true, "$(GET) $(GFLAGS) $(SCCS_OUTPUT_OPTION) $<" },
};

fn commands(m: *Make, s: []const u8) Error!*files.Commands {
    const c = try m.arena().create(files.Commands);
    c.* = .{ .text = s, .loc = .builtin };
    return c;
}

/// Before the makefiles are read.
pub fn defineVariables(m: *Make) Error!void {
    const own = [_][2][]const u8{
        .{ "MAKE_VERSION", make.version },
        .{ "MAKE_HOST", m.sys.host },
        .{ ".FEATURES", features },
        .{ ".LOADED", "" },
        .{ ".VARIABLES", "" },
        .{ ".RECIPEPREFIX", "" },
        .{ ".SHELLFLAGS", "-c" },
    };
    for (own) |v| _ = try vars.defineGlobal(m, v[0], v[1], .default, false);
    _ = try vars.defineGlobal(m, ".LIBPATTERNS", "lib%.so lib%.a", .default, true);
    if (m.opt.no_vars) return;
    for (variables) |v| {
        const x = m.global.set.get(v[0]);
        if (x == null) _ = try vars.defineGlobal(m, v[0], v[1], .default, true);
    }
}

/// `-R` came with a makefile.
pub fn removeVariables(m: *Make) Error!void {
    for (variables) |v| if (m.global.set.get(v[0])) |x| if (x.origin == .default) try vars.undefine(m, &m.global.set, v[0], .default);
}

/// Before the makefiles are read, which may change the list.
pub fn defineSuffixes(m: *Make) Error!void {
    const f = try files.enter(m, ".SUFFIXES");
    f.is_target = true;
    f.builtin = true;
    if (!m.opt.no_rules) {
        var it: text.Words = .init(suffixes);
        while (it.next()) |s| {
            const d = try files.enter(m, s);
            d.builtin = true;
            try f.deps.append(m.arena(), .{ .name = s, .file = d });
        }
    }
    _ = try vars.defineGlobal(m, "SUFFIXES", if (m.opt.no_rules) "" else suffixes, .default, false);
}

/// When the makefiles are read: their rules come first.
pub fn addRules(m: *Make) Error!void {
    if (m.opt.no_rules) {
        // -r may have come with a makefile, after the built-in suffixes were set.
        if (files.lookup(m, ".SUFFIXES")) |f| {
            var n: usize = 0;
            for (f.deps.items) |d| if (!(d.file != null and d.file.?.builtin and !d.explicit)) {
                f.deps.items[n] = d;
                n += 1;
            };
            f.deps.shrinkRetainingCapacity(n);
        }
        return rules.convertSuffixes(m);
    }
    for (suffix_rules) |r| {
        const f = try files.enter(m, r[0]);
        if (f.cmds != null) continue;
        f.builtin = true;
        f.cmds = try commands(m, r[1]);
    }
    try rules.convertSuffixes(m);
    const a = m.arena();
    for (pattern_rules) |r| {
        const t = try a.alloc(text.Pattern, 1);
        t[0] = try .parse(a, r[0]);
        const deps = try a.alloc(files.RuleDep, r[1].len);
        for (r[1], deps) |d, *x| x.* = .{ .name = d };
        const x = try a.create(files.Rule);
        x.* = .{ .targets = t, .deps = deps, .cmds = try commands(m, r[3]), .terminal = r[2], .builtin = true };
        try rules.addRule(m, x, false);
    }
}
