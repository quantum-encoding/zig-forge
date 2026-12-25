#!/usr/bin/env python3
"""Break one rule at a time, run the suite, record what turned red.

    python3 -I tools/mutate.py <zig> <work-dir> [mutation-id ...]

Run from anywhere. Each worker owns a private copy of this program (and the siblings its build
reads) under <work-dir>, so the tree you edit is never touched. Each mutation replaces one exact
snippet (it must occur exactly once), runs `zig build test-unicode` or `test-shape test-limits`, and
records the tests that failed. WORKERS in the environment sets how many run at once (2).
A mutation that does not compile is an error in the list, not a catch. Prints a Markdown table
for MUTATIONS.md; exit 1 if any mutation left the suite green or did not compile.
"""
import os
import queue
import re
import shutil
import signal
import subprocess
import sys
import threading

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROGRAMS = os.path.dirname(HERE)
SIBLINGS = ["zfont", "zraster", "zig_tui"]
WORKERS = int(os.environ.get("WORKERS", "2"))

B, S, I = "src/bidi.zig", "src/segment.zig", "src/script.zig"
A, L, P, N, F = "src/apply.zig", "src/layout.zig", "src/plan.zig", "src/normalize.zig", "src/face.zig"
AR, IN, HE, TH, SY, SH, U = ("src/arabic.zig", "src/indic.zig", "src/hebrew.zig", "src/thai.zig", "src/syllabic.zig",
                             "src/shape.zig", "src/buffer.zig")
V, K = "src/variations.zig", "src/kern.zig"
UNICODE = {B, S, I}  # tested by `zig build test-unicode`; the rest by `zig build test-shape`
MUTATIONS = [
    # ---- bidi ----
    ("bidi-depth", B, "one embedding level too few", "pub const max_depth = 125;", "pub const max_depth = 124;"),
    ("bidi-fsi", B, "FSI with no strong character is RTL", "firstStrong(classes, matching, i + 1, true) orelse 0)", "firstStrong(classes, matching, i + 1, true) orelse 1)"),
    ("bidi-overflow", B, "a PDI inside an overflowed isolate closes a valid one", "                if (overflow_isolates > 0) {\n                    overflow_isolates -= 1;\n                } else if (valid", "                if (valid"),
    ("bidi-w1", B, "marks are neutral, not like the character before", "w[i] = if (isIsolateInitiator(prev) or prev == .pdi) .on else prev;", "w[i] = .on;"),
    ("bidi-w2", B, "W2 dropped", ".en => if (strong == .al) {\n                w[i] = .an;", ".en => if (strong == .al) {\n                w[i] = .en;"),
    ("bidi-w4", B, "ES joins Arabic numbers", "(a == .an and c == .cs)", "(a == .an)"),
    ("bidi-w5", B, "terminators only before numbers", "const en = (k > 0 and w[s[k - 1]] == .en) or ", "const en = "),
    ("bidi-w7", B, "W7 dropped", ".en => if (strong == .l) {\n                w[i] = .l;", ".en => if (strong == .l) {\n                w[i] = .en;"),
    ("bidi-n0-stack", B, "the bracket stack holds 62", "var stack: [63]struct", "var stack: [62]struct"),
    ("bidi-n0-canon", B, "U+232A does not close U+3008", "0x232A => 0x3009,", "0x232A => 0x232A,"),
    ("bidi-n0-nsm", B, "marks after a bracket do not follow it", "if (classes[i] != .nsm) break;", "if (classes[i] != .bn) break;"),
    ("bidi-n0-context", B, "N0c ignores the context before", "(if (before != embedding) before else embedding)", "embedding"),
    ("bidi-x10", B, "sos ignores the run before", ".sos = dirOf(@max(level, before)),", ".sos = dirOf(level + (before & 0)),"),
    ("bidi-link", B, "isolating runs are not joined", "        run.next = next;\n        runs[next].continues = true;", "        if (next < ri) runs[next].continues = true;"),
    ("bidi-l1", B, "trailing white space keeps its level", ".ws, .fsi, .lri, .rli, .pdi => if (trailing) {", ".ws, .fsi, .lri, .rli, .pdi => if (trailing and para > 1) {"),
    ("bidi-l2", B, "runs at the lowest odd level are not reversed", "    while (level >= lowest_odd and level > 0) : (level -= 1) {\n        var i: usize = 0;\n        while (i < order.len)", "    while (level > lowest_odd and level > 0) : (level -= 1) {\n        var i: usize = 0;\n        while (i < order.len)"),
    # ---- boundaries ----
    ("gb9c", S, "conjuncts are cut", "if (s.linked and p.incb", "if (s.linked and s.ri_odd and p.incb"),
    ("gb11", S, "emoji ZWJ sequences are cut", "if (s.pict == .joined and p.pict) return false;", "if (s.pict == .joined and p.pict) return true;"),
    ("gb12", S, "three flags join", "s.ri_odd = g == .regional_indicator and !s.ri_odd;", "s.ri_odd = g == .regional_indicator;"),
    ("wb4", S, "marks break words", "!ignored(b) and // WB4", "(!ignored(b) or b == .format) and // WB4"),
    ("wb6", S, "WB6 does not look ahead", "if (midLetter(b) and letter(self.ahead(i + 1))) return false;", "if (midLetter(b)) return false;"),
    ("wb7c", S, "WB7c takes any letter", "before == .hebrew_letter) return false; // WB7c", "before == .aletter) return false; // WB7c"),
    ("wb12", S, "WB12 dropped", "if (midNum(b) and self.ahead(i + 1) == .numeric) return false;", "if (midNum(b) and self.ahead(i + 1) == .katakana) return false;"),
    ("lb8a", S, "a break after ZWJ", "if (a.zwj_last) return true;", "if (a.zwj_last and a.wide) return true;"),
    ("lb15a", S, "LB15a at any quote", "s.opening_quote = it.quote(pi) and (", "s.opening_quote = it.quote(pi) and (true or "),
    ("lb15b", S, "LB15b dropped", "if (b.quote(pf)) {", "if (b.quote(pf) and b.dotted) {"),
    ("lb15c", S, "LB15c dropped", "if (c.class == .nu) return false;", "if (c.class == .zw) return false;"),
    ("lb19a", S, "East Asian quotes glue", "if (!a.wide) return true;\n", "if (!a.wide or a.wide) return true;\n"),
    ("lb20a", S, "word-initial hyphens break", ".bk, .cr, .lf, .nl, .sp, .zw, .cb, .gl => return true,", ".bk, .cr, .lf, .nl, .zw, .cb, .gl => return true,"),
    ("lb21a", S, "LB21a joins Hebrew too", "(x == .hy or x == .hh) and y != .hl)", "(x == .hy or x == .hh))"),
    ("lb25", S, "brackets end a number", ".cl, .cp => if (s.number == .digits) .closed else .no,", ".cl, .cp => .no,"),
    ("lb28a", S, "LB28a's lookahead dropped", "if (c.class == .vf) return true;", "if (c.class == .zw) return true;"),
    ("lb30", S, "LB30 for wide brackets", "y == .op and !b.wide) return true;", "y == .op) return true;"),
    ("lb30a", S, "flags break anywhere", "if (x == .ri and y == .ri and s.ri_odd)", "if (x == .ri and y == .ri and !s.ri_odd)"),
    # ---- scripts ----
    ("script-bracket", I, "a closing bracket stays where it is", "if (!candidates.isSet(@backingInt(s))) break;", "if (!candidates.isSet(@backingInt(s))) continue;"),
    ("script-mark", I, "a mark can start a run", "if (i > start and extends(cp)) continue;", "if (i > start and extends(cp) and sc == .zyyy) continue;"),
    ("script-ext", I, "Script_Extensions ignored", "if (ext.len > 0) {\n", "if (ext.len > 200) {\n"),
    # ---- lookups ----
    ("flag-ignore", A, "LookupFlag ignores nothing", "if (g & props & LookupFlag.ignore != 0) return false;", "if (g & props & LookupFlag.ignore == 0xFFFF) return false;"),
    ("flag-attachment", A, "MarkAttachmentType ignored", "return props & 0xFF00 == g & 0xFF00;", "return props & 0xFF00 != 0;"),
    ("flag-filter-set", A, "mark filtering sets let everything through", "return c.gdef.markSetCovers(props >> 16, i.glyph);", "return c.gdef.markSetCovers(props >> 16, i.glyph) or true;"),
    ("coverage-range", L, "coverage ranges lose their last glyph", "else if (gid > std.mem.readInt(u16, rec[2..4], .big)) lo", "else if (gid >= std.mem.readInt(u16, rec[2..4], .big)) lo"),
    ("class-default", L, "a glyph past format 1 classes has the last class", "gid - start >= t.u16At(4)) return 0;", "gid - start > t.u16At(4)) return 0;"),
    ("gsub1-modulo", A, "SingleSubst does not wrap at 65536", "1 => (gid +% t.u16At(4)) & 0xFFFF,", "1 => gid +% t.u16At(4),"),
    ("gsub4-order", A, "ligature components start one late", "const n: usize = t.u16At(2);\n        if (!b.ok or n == 0) return false;", "const n: usize = t.u16At(2) -| 1;\n        if (!b.ok or n == 0) return false;"),
    ("context-records", A, "nested lookups run at the first glyph", "if (!b.moveTo(in.at[seq])) break;", "if (!b.moveTo(in.at[0])) break;"),
    ("context-growth", A, "positions are not moved when a nested lookup grows the text", "                next += n;\n                count += n;\n", "                next += 0;\n                count += 0;\n"),
    ("chain-backtrack", A, "backtrack is not matched", "for (0..count) |i| if (!s.prev(values.at(i), start)) return false;", "for (0..count) |i| if (!s.prev(values.at(i), start)) break;"),
    ("chain-lookahead", A, "lookahead is not matched", "for (0..count) |i| if (!s.next(values.at(i), end)) return false;", "for (0..count) |i| if (!s.next(values.at(i), end)) break;"),
    ("reverse-chain", L, "GSUB 8 runs forwards", "l.subtable(0).kind == 8;", "l.subtable(0).kind == 88;"),
    ("extension", L, "extension lookups are not followed", "return .{ .kind = inner, .d = t.at32(4) };", "return .{ .kind = inner, .d = t.at16(4) };"),
    ("gpos1-format2", A, "SinglePos format 2 always takes the first value", "8 + @as(usize, i) * valueSize(format)", "8 + @as(usize, i & 0) * valueSize(format)"),
    ("gpos2-second", A, "a pair with a second value does not skip it", "b.idx = j + 1;\n        } else b.idx = j;", "b.idx = j;\n        } else b.idx = j;"),
    ("gpos2-classes", A, "PairPos classes swapped", "(@as(usize, k1) * c2 + k2)", "(@as(usize, k2) * c2 + k1)"),
    ("gpos3-rtl", A, "cursive attachment ignores RightToLeft", "if (c.props & LookupFlag.right_to_left == 0) {", "if (c.props & LookupFlag.right_to_left == 0 or true) {"),
    ("gpos5-component", A, "marks go on the last component", "if (id != 0 and id == m.ligId() and m.ligComp() > 0)", "if (id != 0 and id == m.ligId() and m.ligComp() > 99)"),
    ("gpos6-component", A, "marks on different components attach to each other", "m.ligId() == 0 or m.ligComp() == g.ligComp()", "m.ligId() == 0 or m.ligComp() <= 99"),
    ("mark-advance", A, "marks forget the advance between", "p.x_offset -|= q.x_advance;\n                p.y_offset -|= q.y_advance;\n            }\n        } else for (pos[j + 1", "p.x_offset -|= 0 & q.x_advance;\n                p.y_offset -|= q.y_advance;\n            }\n        } else for (pos[j + 1"),
    ("nesting", A, "nested lookups may go one deeper than allowed, for ever", "if (c.nesting == 0) {", "if (c.nesting == 0 and c.b.len == 0) {"),
    # ---- plan, characters ----
    ("plan-order", P, "lookups run in feature order", "return x.index < y.index;", "return x.index < y.index and false;"),
    ("plan-stage", P, "a feature off by the caller stays on", "f[j].max_value = i.max_value;\n", "f[j].max_value = @max(1, i.max_value);\n"),
    ("script-tag", "src/tags.zig", "only first-version Indic tags", "l.add(second);\n", "if (s == .mymr) l.add(second);\n"),
    ("cmap-delta", F, "cmap 4 ignores idDelta", "if (range == 0) return c +% delta;", "if (range == 0) return c;"),
    ("round", F, "positions round half away from zero", "return toInt(@floor(v + 0.5));", "return toInt(@trunc(v));"),
    ("normalize-order", N, "marks are not sorted", "b.sort(i, end, classKey);", "if (end == 0) b.sort(i, end, classKey);"),
    ("normalize-compose", N, "nothing is composed", "if (font.glyph(whole)) |g| {", "if (if (whole == 0) font.glyph(whole) else null) |g| {"),
    ("ignorables", SH, "ZWJ and its like stay visible", "i.glyph = invisible.?;", "i.glyph = i.glyph;"),
    ("cluster-merge", U, "clusters keep the later value", "cluster = @min(cluster, i.cluster);\n        if (cluster != info[end - 1].cluster) {", "cluster = @max(cluster, i.cluster);\n        if (cluster != info[end - 1].cluster) {"),
    # ---- scripts ----
    ("arabic-medial", AR, "medial forms are initial", ".{ s(n, n, 0), s(n, .isol, 2), s(.medi, .fina, 1), s(.medi, .fina, 3),", ".{ s(n, n, 0), s(n, .isol, 2), s(.init, .fina, 1), s(.init, .fina, 3),"),
    ("arabic-marks", AR, "hamza marks are not moved forward", "0x0654, 0x0655, 0x0658,", "0x0658,"),
    ("indic-reph", IN, "the reph stays where Ra was", "        const at = rephTarget(d, info, start, end, base);\n", "        const at = @min(start, rephTarget(d, info, start, end, base));\n"),
    ("indic-matra", IN, "left vowel signs stay at the start of the syllable", "if (start < at and info[at].aux != Pos.PRE_M) {", "if (start < at and info[at].aux == 200) {"),
    ("indic-zwj", IN, "halant and ZWJ do not ask for a half form", "} else if (start < i and info[i].category == Cat.ZWJ and", "} else if (start < i and info[i].category == Cat.ZWNJ and"),
    ("indic-circle", SY, "no dotted circle in broken syllables", "if (last == g.syllable or g.syllable & 0x0F != c.broken) {", "if (last == g.syllable or g.syllable & 0x0F != 77) {"),
    ("vowel-constraint", SY, "imitated vowels pass", "if (list[lo].c == 0) return 1;", "if (list[lo].c == 0) return 0;"),
    ("hebrew-meteg", HE, "meteg stays after the second vowel", "b.rotateRight(i - 1, i);", "b.rotateRight(i, i);"),
    ("thai-sara-am", TH, "NIKHAHIT stays above the tone mark", "while (start > 0 and isAboveBase(o[start - 1].glyph)) start -= 1;", "while (start > 0 and isAboveBase(o[start - 1].glyph) and start > end) start -= 1;"),
    # ---- audit of 25 Dec 2026: rules the list above leaves out ----
    ("audit-skip-zwj", A, "a context does not see past ZWJ", ".ignore_zwj = context or c.auto_zwj,", ".ignore_zwj = c.auto_zwj,"),
    ("audit-skip-hidden", A, "positioning stops at hidden characters", ".ignore_hidden = gpos,", ".ignore_hidden = false,"),
    ("audit-context-mask", A, "a context sees only glyphs the feature is on for", ".mask = if (context) std.math.maxInt(u32) else c.mask,", ".mask = c.mask,"),
    ("audit-syllable", A, "matches run across syllables", "if (s.syllable != 0 and s.syllable != i.syllable) return .no_match;", "if (s.syllable == 255 and s.syllable != i.syllable) return .no_match;"),
    ("audit-record-seq", A, "a nested lookup may aim one past the match", "if (seq >= count or in.at[seq] >= orig) {", "if (seq > count or in.at[seq] >= orig) {"),
    ("audit-match-max", A, "a ligature may have more components than a match holds", "if (count == 0 or count > max_context) return false;", "if (count == 0) return false;"),
    ("audit-lig-attached", A, "a loose glyph ligates with one attached to a component", "} else if (g.ligId() != 0 and g.ligComp() != 0 and g.ligId() != id) return false;", "} else if (g.ligId() == 255) return false;"),
    ("audit-components", A, "every glyph counts as one component", "r.components += g.ligCountInLigation();", "r.components += 1;"),
    ("audit-shrink", A, "a match may end before its nested lookup", "if (e < here) {", "if (e < here - 100) {"),
    ("audit-grow-max", A, "a match may grow past what it holds", "if (n + count > max_context) break;", "if (n + count > max_context * 2) break;"),
    ("audit-multiple-class", A, "a decomposed ligature stays a ligature", "const class: u16 = if (b.cur().isLigature()) Props.base else 0;", "const class: u16 = 0;"),
    ("audit-multiple-comp", A, "the parts of a decomposition are not numbered", "if (id == 0) b.cur().setLigMark", "if (id == 255) b.cur().setLigMark"),
    ("audit-alternate", A, "an alternate that is not there picks the last", "if (k > n or k == 0) return false;", "if (k == 0) return false;\n        k = @min(k, n);"),
    ("audit-ligate-base", A, "a base and marks become a ligature", "const is_ligature = !(marks_follow and (first.isBase() or first.isMark()));", "const is_ligature = !(marks_follow and first.isMark());"),
    ("audit-ligate-after", A, "marks after the last component keep their number", "if (!is_mark and last_id != 0) {", "if (is_mark and last_id != 0) {"),
    ("audit-reverse-nested", A, "reverse chaining runs as a nested lookup", "c.nesting != max_nesting) return false;", "c.nesting > max_nesting) return false;"),
    ("audit-vertical-advance", A, "vertical advances grow the wrong way", "p.y_advance -|= f.scaleY(v);", "p.y_advance +|= f.scaleY(v);"),
    ("audit-pair-flags", A, "a pair of zeros is unsafe to break", "if (a or z) b.unsafeToBreak(b.idx, j + 1) else b.unsafeToConcat(b.idx, j + 1);", "if (a or z or j > 0) b.unsafeToBreak(b.idx, j + 1);"),
    ("audit-pair-next", A, "a pair with a second value does not reach the glyph after", "b.unsafeToBreak(b.idx, j + 2);", "b.unsafeToBreak(b.idx, j + 1);"),
    ("audit-cursive-down", A, "downward cursive entries forget the offset", "const d = round(en[1]) +| pos[j].y_offset;", "const d = round(en[1]);"),
    ("audit-cursive-pair", A, "two glyphs may hang from each other", "if (pos[parent].chain == 0 -| pos[child].chain) {", "if (pos[parent].chain == 0x7000) {"),
    ("audit-cursive-parent", A, "re-parenting runs through the new parent", "if (j < 0 or j >= pos.len or j == new_parent or", "if (j < 0 or j >= pos.len or (j == new_parent and j > 1 << 40) or"),
    ("audit-props-restored", A, "a nested lookup's flags stay on", "        c.props = saved;\n        c.nesting += 1;", "        if (saved == 0x10000000) c.props = saved;\n        c.nesting += 1;"),
    ("audit-mark-set-missing", A, "a mark filtering set that is not there filters all", "and props >> 16 >= c.gdef.markSetCount())", "and props >> 16 >= 77 + c.gdef.markSetCount())"),
    ("audit-peek-second", A, "a rule that fails on the second glyph reports the first", "unsafe = second + 1;", "unsafe = first + 1;"),
    ("audit-charge-delta", A, "variation data in value records is free", "            c.b.charge(work / variations.work_per_unit);\n", ""),
    ("audit-charge-ahead", A, "lookahead is free", "        defer c.b.charge((s.idx + 1 - from) / steps_per_unit);\n", ""),
    ("audit-charge-back", A, "backtrack is free", "defer c.b.charge((from - s.idx) / steps_per_unit);", "_ = from;"),
    ("audit-uniform-nested", A, "a nested extension lookup may mix kinds", "if (!c.b.ok or !l.uniform()) return false;", "if (!c.b.ok) return false;"),
    ("audit-uniform", P, "an extension lookup may mix kinds", "if (budget > 0 and !l.lookup.uniform()) l.lookup = .empty;", ""),
    ("audit-digest-wrap", L, "a coverage range that wraps in the digest loses a bit", "(hi +% (hi -% lo)) -% @intFromBool(hi < lo)", "(hi +% (hi -% lo))"),
    ("audit-scale-x", F, "horizontal positions wrap", "(v *| f.mult(f.x_scale) +| 32768)", "(v *% f.mult(f.x_scale) +% 32768)"),
    ("audit-scale-y", F, "vertical positions wrap", "(v *| f.mult(f.y_scale) +| 32768)", "(v *% f.mult(f.y_scale) +% 32768)"),
    ("audit-condition-budget", V, "variation data read by conditions is free", "            budget.* -|= @intCast(work / work_per_unit);\n", ""),
    ("audit-condition-range", V, "a condition's range loses its end", "v <= @as(i32, c.i16At(6)) << 2;", "v < @as(i32, c.i16At(6)) << 2;"),
    ("audit-condition-first", V, "a later record adds to the first that holds", "        return null;\n    }\n    return null;\n}\n\nfn allHold", "    }\n    return null;\n}\n\nfn allHold"),
    ("audit-hvar-map", V, "glyphs past the advance map are read past its end", "@as(usize, @min(gid, count - 1)) * width", "@as(usize, gid) * width"),
    ("audit-tent-invalid", V, "a region through zero scales", "    if (start < 0 and end > 0) return 1;\n", ""),
    ("audit-kern-concat", K, "a run with kerning off is safe to join", "        b.unsafeToConcat(0, std.math.maxInt(usize));\n", ""),
    ("audit-kern-gpos", K, "cross-stream kerning joins GPOS", "            if (s.cross_stream and with_gpos) continue;\n", "            if (s.cross_stream and with_gpos and s.format == 9) continue;\n"),
    ("audit-kern-half", K, "half a kern rounds to zero", "const d1 = d >> 1;", "const d1 = @divTrunc(d, 2);"),
    ("audit-kern-marks", K, "marks come between a pair", "                if (info[j].glyph_props & Props.mark != 0) continue;\n", ""),
    ("audit-default-axes", A, "a font at its default position still reads variations", ".varies = variations.active(font.coords)", ".varies = font.coords.len > 0"),
    ("audit-spent-widths", SH, "a run that failed early has default widths", "if (b.ops < 0) sized.coords = &.{};", "if (!b.ok) sized.coords = &.{};"),
    ("audit-spent-varied", SH, "a run past its budget goes on reading variations", "if (b.ops < 0) sized.coords = &.{};", ""),
    ("audit-advance-charge", SH, "variation data in advances is free", "defer b.charge(work / variations.work_per_unit);", ""),
    ("audit-ready-charge", A, "a subtable passed over is free", "            c.b.charge(1);\n            if (!c.b.ok) return false;\n            if (!r.digest", "            if (!r.digest"),
    ("audit-ready-offset", P, "every lookup has the first one's subtables", "l.ready = @intCast(from);", "l.ready = 0;"),
    ("audit-ready-union", P, "a lookup's digest misses its subtables", "                        for (&d.m, s.digest.m) |*m, v| m.* |= v;\n", "                        for (&d.m, s.digest.m) |*m, v| m.* &= v;\n"),
    ("audit-ready-digest", A, "subtables that may apply are passed over", "if (!r.digest.mayHave(gid)) continue;", "if (r.digest.mayHave(gid)) continue;"),
    ("audit-length", U, "the text may grow without end", "if (n > b.max_len) {", "if (n > b.max_len *| 1000) {"),
]


def limited(cmd, cwd, seconds):
    p = subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                         encoding="utf-8", errors="replace", start_new_session=True)
    try:
        return p.communicate(timeout=seconds)[0], p.returncode
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        p.communicate()
        return "error: 'the suite' failed (hangs)", 1


def steps_of(path):
    return ["test-unicode"] if path in UNICODE else ["test-shape", "test-limits"]


def copy_tree(work, n):
    # A new directory (and cache) per run: some machines refuse to replace existing cache entries.
    root = os.path.join(work, f"w-{os.getpid()}-{n}")
    for d in [os.path.basename(HERE)] + SIBLINGS:
        shutil.copytree(os.path.join(PROGRAMS, d), os.path.join(root, d),
                        ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
    return os.path.join(root, os.path.basename(HERE))


def main():
    zig, work, only = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2]), set(sys.argv[3:])
    todo = [m for m in MUTATIONS if not only or m[0] in only]
    bad = 0
    for mid, path, _, find, _ in todo:
        n = open(os.path.join(HERE, path), encoding="utf-8").read().count(find)
        if n != 1:
            print(f"{mid}: snippet occurs {n} times in {path}", file=sys.stderr)
            bad += 1
    if bad:
        sys.exit("fix the snippets first")
    jobs, rows, lock = queue.Queue(), {}, threading.Lock()
    for m in todo:
        jobs.put(m)

    def worker(n):
        tree = copy_tree(work, n)
        base = [zig, "build", "-j1", "--cache-dir", os.path.join(work, f"cache-{os.getpid()}-{n}")]
        steps = sorted({s for m in todo for s in steps_of(m[1])})
        out, rc = limited(base + steps, tree, 900)
        if rc != 0:
            print(out[-3000:], file=sys.stderr)
            rows["not green before mutating"] = None
            return
        while True:
            try:
                mid, path, _, find, repl = jobs.get_nowait()
            except queue.Empty:
                return
            full = os.path.join(tree, path)
            src = open(full, encoding="utf-8").read()
            open(full, "w", encoding="utf-8").write(src.replace(find, repl))
            out, rc = limited(base + steps_of(path), tree, 900)
            open(full, "w", encoding="utf-8").write(src)
            tests = sorted({t.split("test.", 1)[-1] for t in re.findall(r"^error: '(.+)' (?:failed|terminated)", out, flags=re.M)})
            invalid = rc != 0 and not tests
            with lock:
                rows[mid] = "**invalid**" if invalid else "red" if rc else "**survived**", tests
                print(f"{mid}: {rows[mid][0]} ({len(tests)})", file=sys.stderr, flush=True)
                if invalid:
                    print(out[-1500:], file=sys.stderr)

    threads = [threading.Thread(target=worker, args=(n,)) for n in range(min(WORKERS, len(todo)))]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    print("| mutation | file | result | tests red |\n|---|---|---|---|")
    ok = "not green before mutating" not in rows
    for mid, path, what, _, _ in todo:
        res, tests = rows.get(mid, ("**not run**", []))
        ok &= res == "red"
        shown = "; ".join(tests[:3]) + (f"; and {len(tests) - 3} more" if len(tests) > 3 else "")
        print(f"| `{mid}`: {what} | `{path}` | {res} | {len(tests)}: {shown or '-'} |")
    sys.exit(0 if ok else 1)


main()
