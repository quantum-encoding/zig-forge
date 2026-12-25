#!/usr/bin/env python3
"""Rank the Cranfield collection and judge the result with trec_eval's measures.

    python3 tools/cranfield.py ZSEARCH CRAN_DIR WORK_DIR

CRAN_DIR holds the files of http://ir.dcs.gla.ac.uk/resources/test_collections/cran/cran.tar.gz
(sha256 8c48a8412e4a7e6e0dd5af99c959f8d75fdf88135602adc1a56aa22770652d64): 1,400 abstracts, 225
queries, judgements by the queries' authors. Needs pytrec_eval, bm25s and tantivy. All of them get the
same words (runs of letters and digits, lower case), so that only the ranking differs.
Fails if zsearch and bm25s disagree on a score.
"""
import json
import os
import re
import subprocess
import sys

import bm25s
import numpy
import pytrec_eval
import tantivy

zsearch, cran, work = sys.argv[1:4]


def records(name):
    out, cur, tag = [], None, None
    for ln in open(os.path.join(cran, name), encoding="latin-1"):
        if ln.startswith(".I "):
            cur = {"I": ln[3:].strip()}
            out.append(cur)
        elif re.match(r"\.[TABW]\s*$", ln):
            tag = ln[1]
            cur.setdefault(tag, "")
        else:
            cur[tag] += ln
    return out


def words(s):
    return re.findall(r"[a-z0-9]+", s.lower())


docs = {d["I"]: words(d["W"]) for d in records("cran.all.1400")}
# The judgements number the queries by their place in the file, not by their .I line.
queries = {str(i): words(q["W"]) for i, q in enumerate(records("cran.qry"), 1)}
qrels = {}
for ln in open(os.path.join(cran, "cranqrel")):
    q, d, grade = ln.split()
    # 1 (a complete answer) to 4 (of minimum interest); -1 and 5 are of no interest.
    qrels.setdefault(q, {})[d] = int(1 <= int(grade) <= 4)
print(f"{len(docs)} documents, {len(queries)} queries, {sum(sum(v.values()) for v in qrels.values())} relevant pairs")

runs = {}
ids = list(docs)
db = os.path.join(work, "cran.db")
for f in (db, db + "-lock"):
    if os.path.exists(f):
        os.remove(f)
with open(os.path.join(work, "cran.jsonl"), "w") as f:
    for k, v in docs.items():
        f.write(json.dumps({"key": k, "text": " ".join(v)}) + "\n")
with open(os.path.join(work, "cran.tsv"), "w") as f:
    for k, v in queries.items():
        f.write(k + "\t" + " ".join(v) + "\n")
subprocess.run([zsearch, "create", db], check=True)
subprocess.run([zsearch, "add", db, "--jsonl", os.path.join(work, "cran.jsonl")], check=True)
subprocess.run([zsearch, "check", db], check=True)
for name, extra in (("zsearch", []), ("zsearch, every match scored", ["--exhaustive"])):
    out = subprocess.run([zsearch, "run", db, os.path.join(work, "cran.tsv"), "--plain", "-n", "1000", *extra], check=True, capture_output=True, text=True).stdout
    run = {}
    for ln in out.splitlines():
        q, _, d, _, s, _ = ln.split()
        run.setdefault(q, {})[d] = float(s)
    runs[name] = run
assert runs["zsearch"] == runs["zsearch, every match scored"]

vocab = {}
tokens = [[vocab.setdefault(w, len(vocab)) for w in docs[d]] for d in ids]
judge = bm25s.BM25(method="lucene", k1=1.2, b=0.75, dtype="float64")
judge.index((tokens, vocab), show_progress=False)
run, worst, compared = {}, 0.0, 0
for q, ws in queries.items():
    # Each word once, as `zsearch --plain` does.
    known = [vocab[w] for w in dict.fromkeys(ws) if w in vocab]
    scores = judge.get_scores(known)
    run[q] = {ids[i]: float(scores[i]) for i in numpy.argsort(-scores, kind="stable")[:1000] if scores[i] > 0}
    for d, s in runs["zsearch"][q].items():
        # bm25s leaves out the constant factor k1 + 1.
        want = float(scores[ids.index(d)]) * 2.2
        worst = max(worst, abs(s - want) / want)
        compared += 1
runs["bm25s, method lucene"] = run

schema = tantivy.SchemaBuilder().add_text_field("id", stored=True, tokenizer_name="raw").add_text_field("text", tokenizer_name="whitespace").build()
ix = tantivy.Index(schema)
w = ix.writer(heap_size=50_000_000, num_threads=1)
for d in ids:
    w.add_document(tantivy.Document(id=d, text=" ".join(docs[d])))
w.commit()
ix.reload()
s = ix.searcher()
run = {}
for q, ws in queries.items():
    parsed = ix.parse_query(" ".join(dict.fromkeys(ws)), ["text"])
    run[q] = {s.doc(a)["id"][0]: sc for sc, a in s.search(parsed, 1000).hits}
runs["Tantivy"] = run

for name, run in runs.items():
    r = pytrec_eval.RelevanceEvaluator(qrels, {"map", "P_10", "ndcg_cut_10", "recall_1000"}).evaluate(run)
    mean = {m: sum(v[m] for v in r.values()) / len(r) for m in ("map", "P_10", "ndcg_cut_10", "recall_1000")}
    print(f"{name:30s} " + "  ".join(f"{m} {x:.4f}" for m, x in mean.items()))
print(f"{compared} scores compared with bm25s, largest relative difference {worst:.1e}")
assert worst < 1e-6
