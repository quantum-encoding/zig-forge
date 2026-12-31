# Speed of zig_js

User time against QuickJS 2026-06-04 (its own Makefile, `-O2 -flto`), both without a JIT: on
average 1.30 times QuickJS's over 26 small kernels and 1.43 times over 8 Octane programs
(geometric means; below 1 is faster than QuickJS). Before inline caches and the fast loop it was
4.5 and 3.5. Slowest: `bigint`, `prop_poly` (a site that sees several shapes) and typed arrays.

Recorded 25 Dec 2026 on a rented 8-core x86_64 machine (AMD EPYC 7B12), ReleaseFast, the best of
5 runs. Times on such a machine vary by some 10% from run to run.

```sh
zig build -Doptimize=ReleaseFast
python3 -I tools/bench/bench.py --runs 5 --octane <octane dir> zig-out/bin/zig-js-run <qjs>
```

<details><summary>Per script</summary>

| script | zig_js ms | QuickJS ms | ratio |
|---|---:|---:|---:|
| loop | 418 | 273 | 1.53 |
| float | 237 | 201 | 1.18 |
| call | 182 | 180 | 1.01 |
| fib | 135 | 145 | 0.93 |
| closure | 160 | 170 | 0.94 |
| prop_get | 168 | 120 | 1.40 |
| prop_set | 139 | 121 | 1.15 |
| prop_poly | 340 | 129 | 2.63 |
| method | 268 | 300 | 0.89 |
| global | 88 | 68 | 1.28 |
| alloc | 195 | 304 | 0.64 |
| construct | 289 | 345 | 0.84 |
| array_get | 200 | 102 | 1.96 |
| array_push | 232 | 125 | 1.86 |
| array_hof | 97 | 67 | 1.45 |
| typed | 240 | 104 | 2.31 |
| sort | 287 | 152 | 1.89 |
| concat | 118 | 137 | 0.86 |
| chars | 282 | 154 | 1.83 |
| regexp | 15 | 16 | 0.91 |
| map | 125 | 75 | 1.67 |
| json | 350 | 571 | 0.61 |
| forof | 64 | 49 | 1.30 |
| generator | 88 | 66 | 1.33 |
| exceptions | 24 | 18 | 1.31 |
| Octane richards | 288 | 253 | 1.14 |
| Octane deltablue | 378 | 335 | 1.13 |
| Octane crypto | 171 | 129 | 1.32 |
| Octane raytrace | 731 | 344 | 2.13 |
| Octane earley-boyer | 169 | 140 | 1.21 |
| Octane regexp | 774 | 494 | 1.57 |
| Octane splay | 1665 | 985 | 1.69 |
| Octane navier-stokes | 231 | 151 | 1.53 |
| bigint | 32 | 11 | 2.97 |

</details>
