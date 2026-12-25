# zig_sat

Decides whether a propositional formula in CNF can be satisfied, and proves it when it
cannot: a CDCL solver with DRAT and LRAT proofs, a separate LRAT checker, cardinality
constraints and MaxSAT, in Zig without C or other packages. A library, and the command
line tools `zsat` and `zsat-check`.

The core has no input or output, clock or randomness of its own, takes the caller's
allocator, and compiles for freestanding targets. The same input gives the same answer.

## Library

```zig
const sat = @import("zig_sat");

var checker: sat.Checker = .init(gpa);
defer checker.deinit();
var s: sat.Solver = .init(gpa, .{ .proof = checker.sink(), .memory_max = 1 << 30 });
defer s.deinit();

try s.addClause(&.{ .pos(0), .pos(1) }); // 0 or 1
try s.addClause(&.{ .neg(0), .pos(2) }); // 0 implies 2

switch (try s.solve(&.{ .neg(1), .neg(2) }, .{ .conflicts = 100_000 })) {
    .sat => _ = s.value(.pos(0)),
    // s.core(): the assumptions that cannot all be true.
    .unsat => std.debug.assert(checker.refutes(s.coreId(), s.core())),
    .unknown => |limit| _ = limit, // conflicts, steps or memory
}
```

- `Solver`: two watched literals, VSIDS and VMTF in turn, restarts, saved, target and best
  phases, minimised clauses, deletion by glue. Between searches: subsumption, bounded
  variable elimination, equivalent literals, vivification, failed literals. Clauses can be
  added after `solve`, and what was eliminated comes back when they need it.
- Every model is tried on all clauses before `solve` returns it.
- Every learnt clause is a proof step with its LRAT hints, given to a `proof.Sink`: a
  `Checker` that follows as it goes, a file (LRAT, DRAT, binary DRAT), or both.
- `Checker` shares nothing with the solver but the type of a literal. It takes LRAT with RUP
  and RAT steps, from other solvers too.
- `cardinality`: at most, at least or exactly k of n; `Totalizer`, a counter that grows.
- `cores.shrink`: a core of which no literal can be spared, as far as limits allow.
- `MaxSat`: hard clauses and weighted soft ones, guided by cores (OLL).
- `Limits` on conflicts and on steps (about one for each cache line of clauses read), and
  `memory_max`. After a limit on conflicts or steps `solve` can be called again.

## Tools

```
zsat [options] [FILE.cnf]              exit status 10, 20, or 0 for unknown
zsat --maxsat [options] [FILE.wcnf]    30 when the optimum was found
zsat-check FILE.cnf PROOF.lrat         0 when the proof holds
```

`zsat` checks its own refutations unless told `--no-check`, writes proofs with `--lrat`,
`--drat` and `--drat-binary`, and gives up beyond 8192 MiB unless `--memory` says otherwise.
It reads DIMACS CNF, and WCNF with or without a header.

## Examples

Both use the code of another program as it is; neither program was changed.

- `examples/versions.zig` chooses package versions by the rules and in the order of
  preference of zpkg, and compares. In five seconds, on small random problems without
  pre-releases, all 15,558 answers were the same. With pre-releases 44 of 13,412 were
  refused by zpkg though there is a solution, and 54 got another choice: zpkg does not
  consider a pre-release for a need without a version, even when another need names it.
  A test has a conflict of nine wants on which zpkg gives up as too complex; here the one
  want to blame is found.
- `examples/shadowed.zig` finds rules of a zfirewall table that can never decide, also when
  only several earlier ones together take their packets, and shows a packet for each of the
  others, tried on zfirewall's own `match`.

## Checks

`zig build test`:

| What | Against |
|---|---|
| Checker, LRAT | four proofs by drat-trim, with RAT steps; none holds when cut short |
| Solver | 4000 small formulas against all assignments, clauses and assumptions added in between; larger ones by model and proof |
| Cardinality, MaxSAT | all assignments: up to 7 literals, and 1500 weighted problems |
| Limits | allocation failing at each place, memory and conflict limits, the same run twice |

The proofs are from `examples/` of [drat-trim](https://github.com/marijnheule/drat-trim) at
2e3b2dc0ecf938addbd779d42877b6ed69d9a985 (MIT, `src/testdata/LICENSE.drat-trim`). sha256:

```
db5e33941144b193ffe718356a57269642e525748415fc2c6deab59b1be07b55  example-4-vars.cnf
28371efc4fc33d2002311ffd1684b8b78025d467d6c0d7a854c439a135091f30  example-4-vars.lrat
a0c0c75ede00f8577045211e1c99eb873f110000a5b7606a1ba3bf983ca31282  example-5-vars.cnf
a49293c89b9f4311bbb1ebf761c54a5778479aa56f87ace34af6526a4b05c4c8  example-5-vars.lrat
f5c388acb782885b8682dc902200e3b099f4d2373b7b20bf4006e73b6a1d1b75  uuf-30-1.cnf
ae6f3069a6c75d6d5d3f13bc83255b485554bce9d4b67305a8941b5f33a0635e  uuf-30-1.lrat
f6cfe54cd505f466e555b5194c93c56d1ec1b4b39695dbf9bb30211292ad5ef0  uuf-50-2.cnf
9bbfbde060beb58d7d5cf81649fa3717cbfffded06ad502352318ec308bd50ff  uuf-50-2.lrat
```

`tools/compare.py` compares the answers with CaDiCaL's and gives every refutation to
cake_lpr, whose code is verified, and if wanted to lrat-check and drat-trim.
`tools/compare_maxsat.py` compares optima with RC2 of PySAT 1.9.dev27: the same on 300 random
problems of up to 40 variables, and each printed model costs what it should. `zig build fuzz`
builds the fuzzer; part of its runs have a page that faults around every allocation. On 25 December
2026 it ran for an hour, half of it built without safety checks: 846,498 seeds, no failure.
[MUTATIONS.md](MUTATIONS.md) records which faults in the code the tests notice.

## Speed

Measured on 25 December 2026, ReleaseFast, with `tools/compare.py ./zsat DIR --reference
cadical --cake cake_lpr --timeout 60 --jobs 2`; CaDiCaL is 3.1.1. The time of `zsat` includes
checking its own proof. No answer differed, and cake_lpr accepted every refutation. The
machine was a rented e2-standard-4 (AMD EPYC 7B12, Debian 12) with nothing else running; the
first row is from an i7-11800H, `--jobs 2 --timeout 30`, with other work on it.

| Formulas | zsat solved | zsat | CaDiCaL solved | CaDiCaL |
|---|---|---|---|---|
| [SATLIB](https://www.cs.ubc.ca/~hoos/SATLIB/benchm.html) bf, bmc, logistics, parity without par32 | 41 of 41 | 6.8 s | 41 | 7.6 s |
| SATLIB uf250, random, satisfiable | 100 of 100 | 154.2 s | 100 | 39.4 s |
| SATLIB uuf250, random, unsatisfiable | 100 of 100 | 1083.9 s | 100 | 529.3 s |
| [SAT Competition 2023](https://benchmark-database.de/getinstances?query=track%3Dmain_2023&context=cnf), 39 of the smaller files of the main track | 10 of 39 | 1870.3 s | 13 | 1716.1 s |

## Not supported

- MaxSAT writes no proof file. Its cores are proved like every refusal, that they add up to
  the bound is only tested.
- Proofs of the solver have no RAT steps, so there is no symmetry breaking and the like.
- XOR reasoning, congruence closure, local search, more than one thread.
- Asking about assumptions keeps eliminated clauses in the proof, so that it grows; with
  `single_shot` they go, and `solve` works once.
- `zsat-check` needs memory for the largest variable, up to 2 GB, however small the file.
- Compressed files.
