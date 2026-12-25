# zig_sat mutation record

`tools/mutate.py ZIG WORKDIR [JOBS [PATTERN]]` makes the changes of `tools/mutations.txt` to a
copy of the code, one at a time, and runs the unit tests on it.

Run on 25 December 2026 at a6478b8e with the forge's Zig 0.17.0-p2, ReleaseSafe, x86_64
Linux: **all 81 were noticed.** Earlier runs led to the tests "hard formulas in parts", "no
literal of a small core can be spared" and "a core that has to be paid for more than once",
and to the removal of a condition that never mattered.

Some changes no test can notice, because they alter how hard the solver looks and not what
it says; they are not in the list. A clause is only replaced by a shorter one that was proved,
whatever led to it. Such are: how clauses are chosen for deletion, the size of resolvents, the
ageing of scores, whether a clause may take part in its own vivification, propagating anew
after simplification, and which of several equal literals stays.

Line numbers are those of the run.

| Place | Code | Changed to | Noticed by |
|---|---|---|---|
| `Checker:166` | `if (c.falsified.items[l.index()] == c.step) return;` | `if (false) return;` | proofs that drat-trim made |
| `Checker:180` | `if (open != null and open.? != l) return` | `if (false) return` | what is not proved is refused |
| `Checker:185` | `if (f[l.not().index()] == c.step) return c.fail(id, .hint_not_unit);` | `if (false) return c.fail(id, .hint_not_unit);` | what is not proved is refused |
| `Checker:92` | `if (!try c.follow(id, u64, hints)) return c.fail(id, .no_conflict);` | `_ = try c.follow(id, u64, hints);` | what is not proved is refused |
| `Checker:104` | `if (lits.len == 0) return c.fail(id, .no_conflict);` | `if (lits.len == 0) return c.add(id, lits);` | RAT steps that leave something out; proofs that drat-trim made |
| `Checker:111` | `if (other <= before) return` | `if (false) return` | RAT steps that leave something out |
| `Checker:129` | `if (!with) return` | `if (false) return` | RAT steps that leave something out |
| `Checker:131` | `if (!holds and !try c.follow(id, i64, hints[at + 1 .. end])) return` | `if (false) return` | RAT steps that leave something out |
| `Checker:136` | `if (parts == 0) return` | `if (true) break; if (parts == 0) return` | RAT steps that leave something out; proofs that drat-trim made |
| `Checker:118` | `c.falsified.items[l.index()] = 0;` | `_ = l;` | proofs that drat-trim made |
| `Checker:154` | `for (lits) \|l\| c.falsified.items[l.index()] = c.step;` | `for (lits) \|l\| c.falsified.items[l.not().index()] = c.step;` | a ring of literals becomes one, and its memory is the solver's; RAT steps that leave something out; what is not proved is refused; proofs that drat-trim made; small formulas against all assignments; larger formulas, every answer checked; hard formulas in parts; pigeons, limits, and the same twice; a file's clauses keep their numbers in LRAT; MaxSAT: small problems against all assignments |
| `Checker:196` | `if (given.len != have.len) return` | `if (false) return` | what is not proved is refused |
| `Checker:212` | `if (a == l.not()) break;` | `if (a.v == l.v) break;` | what is not proved is refused |
| `Checker:231` | `if (lits.len == 0) c.refuted = true;` | `c.refuted = true;` | what is not proved is refused; proofs that drat-trim made |
| `Solver:676` | `c[k] = lie;` | `c[k] = other;` | a ring of literals becomes one, and its memory is the solver's; every count of up to seven, with every bound; a bound that grows, and literals named twice; no literal of a small core can be spared; small formulas against all assignments; larger formulas, every answer checked; hard formulas in parts; pigeons, limits, and the same twice; MaxSAT: small problems against all assignments |
| `Solver:808` | `if (s.levels.items[l.v] > s.levels.items[c[second].v]) second = i;` | `if (s.levels.items[l.v] < s.levels.items[c[second].v]) second = i;` | no literal of a small core can be spared; small formulas against all assignments |
| `Solver:618` | `s.next_propagate = @min(s.next_propagate, start);` | `s.next_propagate = start + 1;` | a bound that grows, and literals named twice; no literal of a small core can be spared; a core that has to be paid for more than once; small formulas against all assignments |
| `Solver:898` | `if (l == 0 or x.source or x.removable) continue;` | `if (l == 0 or x.source or x.removable or x.needed) continue;` | hard formulas in parts |
| `Solver:888` | `if (f.next == c.len) {` | `if (f.next + 1 == c.len) {` | no literal of a small core can be spared; small formulas against all assignments |
| `Solver:866` | `return p[a] > p[b];` | `return p[a] < p[b];` | small formulas against all assignments; hard formulas in parts; pigeons, limits, and the same twice; MaxSAT: small problems against all assignments |
| `Solver:915` | `for (s.used_units.items) \|v\| s.hints.appendAssumeCapacity(s.units.items[v]);` | `for (s.used_units.items) \|v\| _ = v;` | small formulas against all assignments; larger formulas, every answer checked; hard formulas in parts; pigeons, limits, and the same twice; MaxSAT: small problems against all assignments |
| `Solver:852` | `if (s.seen.items[v].removed) s.chain(v);` | `if (false) s.chain(v);` | small formulas against all assignments; hard formulas in parts; pigeons, limits, and the same twice; MaxSAT: small problems against all assignments |
| `Solver:587` | `for (s.lits(reason)) \|q\| if (q != l) try` | `for (s.lits(reason)) \|q\| if (q == l) try` | small formulas against all assignments; larger formulas, every answer checked; hard formulas in parts; pigeons, limits, and the same twice; MaxSAT: small problems against all assignments |
| `Solver:1216` | `if (!f.redundant or f.reason or` | `if (!f.redundant or` | hard formulas in parts |
| `Solver:424` | `s.reasons.items[l.v] = new;` | `s.reasons.items[l.v] = ref;` | hard formulas in parts |
| `Solver:419` | `if (is_reason) {` | `if (is_reason and false) {` | hard formulas in parts |
| `Solver:525` | `if (tautology or s.valueOf(l) > 0) {` | `if ((tautology and false) or s.valueOf(l) > 0) {` | no literal of a small core can be spared |
| `Solver:520` | `if (i != 0 and c[i - 1] == l) {` | `if (false) {` | no literal of a small core can be spared |
| `Solver:499` | `for (c) \|l\| if (s.states.items[l.v] == .eliminated) try simplify.restore(s, l.v);` | `for (c) \|l\| if (false) try simplify.restore(s, l.v);` | a bound that grows, and literals named twice |
| `Solver:1041` | `s.frozen.items[l.v] = true;` | `s.frozen.items[l.v] = false;` | every count of up to seven, with every bound; only what is needed remains; no literal of a small core can be spared; a core that has to be paid for more than once; small formulas against all assignments; larger formulas, every answer checked; hard formulas in parts; MaxSAT: small problems against all assignments |
| `Solver:1005` | `for (s.learnt.items) \|l\| try s.failed.append(gpa, l.not());` | `for (s.learnt.items[1..]) \|l\| try s.failed.append(gpa, l.not());` | a ring of literals becomes one, and its memory is the solver's; only what is needed remains; no literal of a small core can be spared; a core that has to be paid for more than once |
| `Solver:998` | `try s.failed.appendSlice(gpa, &.{ a.not(), a });` | `try s.failed.appendSlice(gpa, &.{a});` | small formulas against all assignments; MaxSAT: small problems against all assignments |
| `Solver:1077` | `if (s.exhausted()) \|why\| return .{ .unknown = why }; continue;` | `continue;` | pigeons, limits, and the same twice |
| `order:73` | `s.step *= 1e-150;` | ` ` | scores keep their order over any number of conflicts |
| `order:161` | `if (q.search == v) q.search = if (l.prev != none) l.prev else l.next;` | ` ` | small formulas against all assignments |
| `Limited:19` | `new - old <= self.max -\| self.used` | `new - old <= self.max` | never more than the limit |
| `simplify:97` | `model[r.v] = while` | `model[r.v] = !while` | a ring of literals becomes one, and its memory is the solver's; every count of up to seven, with every bound; a bound that grows, and literals named twice; only what is needed remains; small formulas against all assignments; larger formulas, every answer checked; hard formulas in parts; MaxSAT: small problems against all assignments |
| `simplify:89` | `var i = e.records.items.len; while (i > 0) { i -= 1; const r = e.records.items[i];` | `var i: usize = 0; while (i < e.records.items.len) { defer i += 1; const r = e.records.items[i];` | every count of up to seven, with every bound; a bound that grows, and literals named twice; small formulas against all assignments; larger formulas, every answer checked; hard formulas in parts; MaxSAT: small problems against all assignments |
| `simplify:93` | `if (!r.live) continue;` | ` ` | a bound that grows, and literals named twice; small formulas against all assignments; larger formulas, every answer checked; hard formulas in parts; MaxSAT: small problems against all assignments |
| `simplify:416` | `if (p.marks.items[l.not().index()]) return;` | ` ` | small formulas against all assignments; larger formulas, every answer checked |
| `simplify:373` | `try s.discard(ref, s.options.single_shot);` | `try s.discard(ref, true);` | small formulas against all assignments; larger formulas, every answer checked; hard formulas in parts; MaxSAT: small problems against all assignments |
| `simplify:371` | `if (i == 0 or !s.options.single_shot) try x.save` | `if (i == 0) try x.save` | a bound that grows, and literals named twice; small formulas against all assignments; larger formulas, every answer checked; hard formulas in parts; MaxSAT: small problems against all assignments |
| `simplify:314` | `if (same == c.len) {` | `if (same + 1 >= c.len) {` | a bound that grows, and literals named twice; no literal of a small core can be spared; small formulas against all assignments; larger formulas, every answer checked; hard formulas in parts; MaxSAT: small problems against all assignments |
| `simplify:468` | `if (extra != null and s.valueOf(extra.?) == 0) try s.hint(because);` | `if (extra != null and s.valueOf(extra.?) > 0) try s.hint(because);` | small formulas against all assignments; larger formulas, every answer checked; hard formulas in parts; MaxSAT: small problems against all assignments |
| `simplify:334` | `or s.frozen.items[v] or` | `or` | every count of up to seven, with every bound; only what is needed remains; no literal of a small core can be spared; a core that has to be paid for more than once; small formulas against all assignments; larger formulas, every answer checked; hard formulas in parts; MaxSAT: small problems against all assignments |
| `simplify:543` | `if (s.states.items[l.v] == .eliminated) { try s.discard(ref, true);` | `if (s.states.items[l.v] == .eliminated and false) { try s.discard(ref, true);` | hard formulas in parts |
| `simplify:121` | `s.queue.append(v);` | ` ` | a bound that grows, and literals named twice |
| `simplify:123` | `s.n_eliminated -= 1;` | ` ` | a ring of literals becomes one, and its memory is the solver's |
| `equivalence:48` | `p.low[l.index()] = @min(p.low[l.index()], p.met[b.index()]);` | `p.low[l.index()] = p.met[b.index()] + 1;` | a ring of literals becomes one, and its memory is the solver's; small formulas against all assignments; larger formulas, every answer checked; MaxSAT: small problems against all assignments |
| `equivalence:67` | `p.met[x.index()] = closed;` | `p.met[x.index()] = 1;` | small formulas against all assignments |
| `equivalence:134` | `if (s.frozen.items[l.v]) {` | `if (s.frozen.items[l.v] and false) {` | every count of up to seven, with every bound; small formulas against all assignments |
| `equivalence:123` | `if (y == r.not()) {` | `if (y == r.not() and false) {` | small formulas against all assignments; larger formulas, every answer checked; MaxSAT: small problems against all assignments |
| `equivalence:140` | `p.to[l.not().index()] = r.not();` | `p.to[l.not().index()] = r;` | a ring of literals becomes one, and its memory is the solver's; small formulas against all assignments; larger formulas, every answer checked; MaxSAT: small problems against all assignments |
| `equivalence:170` | `if (p.to[l.index()] != l) try s.hint(p.because[l.index()]);` | ` ` | a ring of literals becomes one, and its memory is the solver's; small formulas against all assignments; larger formulas, every answer checked; MaxSAT: small problems against all assignments |
| `equivalence:177` | `if (i != 0 and new[n - 1] == l) continue;` | ` ` | small formulas against all assignments |
| `equivalence:178` | `if (i != 0 and new[n - 1] == l.not()) return s.discard(ref, true);` | ` ` | small formulas against all assignments |
| `equivalence:190` | `s.setId(ref, id);` | ` ` | a ring of literals becomes one, and its memory is the solver's; small formulas against all assignments; larger formulas, every answer checked; MaxSAT: small problems against all assignments |
| `equivalence:238` | `.lits = &.{ l.not(), r } },` | `.lits = &.{ l.not(), r.not() } },` | a ring of literals becomes one, and its memory is the solver's; small formulas against all assignments; larger formulas, every answer checked; MaxSAT: small problems against all assignments |
| `equivalence:169` | `try s.scratch.append(s.gpaOf(),` | `try s.scratch.append(p.gpa,` | a ring of literals becomes one, and its memory is the solver's |
| `vivify:109` | `if (s.trail.items[s.control.items[keep]] != sorted[keep].not()) break;` | ` ` | small formulas against all assignments |
| `vivify:147` | `s.detach(ref);` | ` ` | small formulas against all assignments; larger formulas, every answer checked; hard formulas in parts; pigeons, limits, and the same twice |
| `vivify:47` | `s.setUnit(l.not(), id);` | `s.setUnit(l, id);` | small formulas against all assignments; larger formulas, every answer checked |
| `proof:157` | `var n = l.index() + 2;` | `var n = l.index();` | binary DRAT: the example of the format's description |
| `proof:158` | `n & 0x7f \| 0x80` | `n & 0x7f` | binary DRAT: the example of the format's description |
| `dimacs:144` | `if (c.read < c.clauses) return` | `if (false) return` | headers and clauses |
| `dimacs:155` | `if (c.read == c.clauses) return i.bad` | `if (false) return i.bad` | headers and clauses |
| `dimacs:157` | `if (l.v >= c.vars) return` | `if (l.v >= c.vars and false) return` | headers and clauses |
| `dimacs:72` | `n = std.math.mul(u63, n, 10) catch return i.bad("the number is too large");` | `n = n *% 10;` | weighted clauses in both forms |
| `dimacs:210` | `if (weight.? >= h.top)` | `if (weight.? > h.top)` | weighted clauses in both forms |
| `types:35` | `if (n == 0 or @abs(n) > max_vars) return null;` | `if (n == 0) return null;` | literals and DIMACS numbers |
| `cardinality:15` | `if (k == 1 and lits.len <= 5) {` | `if (k <= 2 and lits.len <= 5) {` | every count of up to seven, with every bound |
| `cardinality:89` | `const new = @min(n.inputs, k + 1);` | `const new = @min(n.inputs, k);` | every count of up to seven, with every bound |
| `cardinality:103` | `var j = (old + 1) -\| i;` | `var j = (old + 2) -\| i;` | every count of up to seven, with every bound; a bound that grows, and literals named twice; a core that has to be paid for more than once |
| `cardinality:31` | `try atMost(s, gpa, others, lits.len - k);` | `try atMost(s, gpa, others, lits.len - k + 1);` | every count of up to seven, with every bound |
| `cores:57` | `if (i < fixed.*) still += 1;` | `if (i <= fixed.*) still += 1;` | no literal of a small core can be spared |
| `cores:27` | `core.insertAssumeCapacity(0, l);` | `core.insertAssumeCapacity(0, l.not());` | only what is needed remains |
| `MaxSat:179` | `m.lower += least;` | `m.lower += 1;` | a core that has to be paid for more than once |
| `MaxSat:184` | `try m.wish(b.counter, b.k + 1, least);` | `try m.wish(b.counter, b.k + 2, least);` | a core that has to be paid for more than once |
| `MaxSat:193` | `try m.wish(m.counters.items.len - 1, 1, least);` | ` ` | a core that has to be paid for more than once |
| `MaxSat:214` | `if (m.upper != null and m.upper.? <= cost) return;` | `if (m.upper != null) return;` | MaxSAT: small problems against all assignments |
| `MaxSat:93` | `m.weights.items[l.index()] += weight;` | `m.weights.items[l.index()] = weight;` | MaxSAT: small problems against all assignments |
