#!/usr/bin/env python3
"""Index a BEIR collection as it is, time it, and judge the ranking with trec_eval's measures.

    python3 tools/beir.py ZSEARCH COLLECTION_DIR WORK_DIR [QUERIES]

COLLECTION_DIR is an unpacked archive of
https://public.ukp.informatik.tu-darmstadt.de/thakur/BEIR/datasets/ (sha256: scifact 536e1444...,
fiqa 32c7df99...). Needs pytrec_eval and tantivy, which gets the words of zsearch's own kind as far as a
regular expression finds them. One thread each; Tantivy's timings include the Python binding.
"""
import json
import os
import re
import subprocess
import sys
import time

import pytrec_eval
import tantivy

zsearch, src, work = sys.argv[1:4]
limit = int(sys.argv[4]) if len(sys.argv) > 4 else 10**9
name = os.path.basename(src.rstrip("/"))
qrels = {}
for ln in list(open(os.path.join(src, "qrels", "test.tsv")))[1:]:
    q, d, g = ln.split("\t")
    qrels.setdefault(q, {})[d] = int(g)
queries = {}
for ln in open(os.path.join(src, "queries.jsonl")):
    q = json.loads(ln)
    if q["_id"] in qrels and len(queries) < limit:
        queries[q["_id"]] = re.sub(r"\s+", " ", q["text"])
db, lines, tsv = (os.path.join(work, name + x) for x in (".db", ".jsonl", ".tsv"))
for f in (db, db + "-lock"):
    if os.path.exists(f):
        os.remove(f)
text = 0
docs = []
with open(lines, "w") as f:
    for ln in open(os.path.join(src, "corpus.jsonl")):
        d = json.loads(ln)
        docs.append((d["_id"], (d["title"] + " " + d["text"]).strip()))
        text += len(docs[-1][1].encode())
        f.write(json.dumps({"key": docs[-1][0], "text": docs[-1][1]}) + "\n")
with open(tsv, "w") as f:
    for q, t in queries.items():
        f.write(f"{q}\t{t}\n")
subprocess.run([zsearch, "create", db], check=True)
t = time.time()
subprocess.run([zsearch, "add", db, "--jsonl", lines], check=True)
print(f"{name}: {len(docs)} documents, {text / 1e6:.1f} MB of text, indexed in {time.time() - t:.2f} s, file {os.path.getsize(db) / 1e6:.1f} MB")
subprocess.run([zsearch, "check", db], check=True)


def judge(label, run):
    r = pytrec_eval.RelevanceEvaluator({q: qrels[q] for q in queries}, {"map", "ndcg_cut_10", "recall_100"}).evaluate(run)
    mean = {m: sum(v[m] for v in r.values()) / len(r) for m in ("map", "ndcg_cut_10", "recall_100")}
    print(f"  {label:34s}", "  ".join(f"{m} {x:.4f}" for m, x in mean.items()))


outs = {}
for label, extra in (("best 10", ["-n", "10"]), ("best 10, every match scored", ["-n", "10", "--exhaustive"]), ("best 100", ["-n", "100"])):
    p = subprocess.run([zsearch, "run", db, tsv, "--plain", *extra], check=True, capture_output=True, text=True)
    outs[label] = p.stdout
    print(f"  {label}: {p.stderr.strip()}")
assert outs["best 10"] == outs["best 10, every match scored"]
run = {}
for ln in outs["best 100"].splitlines():
    q, _, d, _, s, _ = ln.split()
    run.setdefault(q, {})[d] = float(s)
judge("zsearch", run)

schema = tantivy.SchemaBuilder().add_text_field("id", stored=True, tokenizer_name="raw").add_text_field("text", tokenizer_name="whitespace").build()
ix = tantivy.Index(schema)
w = ix.writer(heap_size=500_000_000, num_threads=1)
find = re.compile(r"\w+(?:['.:]\w+)*")
split = {i: " ".join(find.findall(t.lower())) for i, t in docs}
t = time.time()
for i, x in split.items():
    w.add_document(tantivy.Document(id=i, text=x))
w.commit()
w.wait_merging_threads()
print(f"  Tantivy: indexed in {time.time() - t:.2f} s")
ix.reload()
s = ix.searcher()
for n in (10, 100):
    run, busy = {}, 0
    for q, t in queries.items():
        parsed = ix.parse_query(" ".join('"%s"' % x for x in dict.fromkeys(find.findall(t.lower()))), ["text"])
        t0 = time.perf_counter()
        hits = s.search(parsed, n, count=False).hits
        busy += time.perf_counter() - t0
        run[q] = {s.doc(a)["id"][0]: sc for sc, a in hits}
    print(f"  Tantivy, best {n}: {busy / len(queries) * 1e6:.1f} us each")
judge("Tantivy", run)
