# Where the test data comes from

## slt/

Unchanged from the sqllogictest corpus, https://github.com/gregrahn/sqllogictest at commit
`c93ac416f05635ff5cc490009add936d9753d01d`, a mirror of https://sqlite.org/sqllogictest/.
Copyright 2008 D. Richard Hipp; offered under CC0, MIT, BSD or GPL (its COPYRIGHT.md). Used here
under CC0.

| file | from | sha256 |
|---|---|---|
| `in1.test` | `test/evidence/in1.test` | `83d8958a4f86de196a0756e548f24c71db6edf2679d70393d546d542c84fc2fd` |
| `in2.test` | `test/evidence/in2.test` | `2002fcdee665882916dea3de6172ba0ae9b5aae704d661d8f7daa810e1222383` |
| `select1.test` | `test/select1.test` | `e93b83d64d06f78aee0e690455b6c604e86ad9a339f77d927a782cefb6b0e1d5` |
| `slt_lang_dropindex.test` | `test/evidence/slt_lang_dropindex.test` | `a593521aabf323073d3c82d073ab4d0b3927f1d5eb3d6557831278737b6be44a` |
| `slt_lang_droptable.test` | `test/evidence/slt_lang_droptable.test` | `4f4ecbc72c6a6d82b5cf54b2905431256ca8a901ff861c82d8d8b6a58ffef04b` |
| `slt_lang_dropview.test` | `test/evidence/slt_lang_dropview.test` | `b57fde4c9d87bda2aa71c52c0fc45c0484e6fea68aae112dafc213feaecdf087` |
| `slt_lang_replace.test` | `test/evidence/slt_lang_replace.test` | `4c385d89f22e3e168a3f2e173d2fcd69faf13ca51942e9687e0d0207d0052ed9` |
| `slt_lang_update.test` | `test/evidence/slt_lang_update.test` | `75c0dd5cc3ea56d33f584b7a8fdaa1fc362bb004deca9b0a519422decf5e2de2` |

The whole corpus (622 scripts, 1.1 GB) is not kept here: `tools/slt.sh` runs it from a clone.

## golden/

The answers of the sqlite3 program, version 3.55.0 (2026-12-07, source id
`c63252be05c68d554991a6c822b67595ea358916c16f2c27d1c611000e56alt1`), to statements of ours.

- `foreign_keys`, `constraints`, `transactions`, `queries`, `values`: hand-written in `scripts/`,
  recorded with `python3 -I tools/golden.py`.
- `generated`: `python3 -I tools/diff.py --zig zig-out/bin/zig-sql --seed SEED --scripts 12 --save
  src/testdata/golden/generated.txt`; it is written only when both engines agree, so its worth is
  as a regression test. New seeds are what looks for new differences.
