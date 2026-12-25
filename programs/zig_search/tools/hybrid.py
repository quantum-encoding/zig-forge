#!/usr/bin/env python3
"""Words, vectors and both on a BEIR dataset: python3 -I tools/hybrid.py ZSEARCH DIR WORKDIR

DIR holds the dataset and tools/embed.py's emb.npz. Needs numpy and pytrec_eval.
"""
import json
import os
import subprocess
import sys

import numpy as np
import pytrec_eval

exe, top, work = os.path.abspath(sys.argv[1]), sys.argv[2], sys.argv[3]
emb = np.load(os.path.join(top, "emb.npz"))
vectors = dict(zip(emb["doc_ids"].tolist(), emb["docs"].tolist()))
asked = dict(zip(emb["query_ids"].tolist(), emb["queries"].tolist()))
qrels = {}
for line in list(open(os.path.join(top, "qrels", "test.tsv")))[1:]:
    q, d, rel = line.split("\t")
    qrels.setdefault(q, {})[d] = int(rel)
lines = os.path.join(work, "hybrid.jsonl")
with open(lines, "w", encoding="utf-8") as f:
    for x in open(os.path.join(top, "corpus.jsonl"), encoding="utf-8"):
        d = json.loads(x)
        f.write(json.dumps({"key": d["_id"], "text": (d.get("title", "") + " " + d["text"]).strip(), "vector": vectors[d["_id"]]}) + "\n")
texts = {}
for x in open(os.path.join(top, "queries.jsonl"), encoding="utf-8"):
    q = json.loads(x)
    texts[q["_id"]] = " ".join(q["text"].split())
db = os.path.join(work, "hybrid.db")
for x in (db, db + "-lock"):
    if os.path.exists(x):
        os.remove(x)


def run(*args):
    p = subprocess.run([exe, *args], capture_output=True, text=True)
    if p.returncode:
        sys.exit(f"{args}: {p.stderr}")
    return p


run("create", db, "--vectors", "384")
run("add", db, "--jsonl", lines)
print(run("check", db).stdout.strip())
# numpy's cosine, with the same judge.
a, b = emb["docs"].astype(np.float64), emb["queries"].astype(np.float64)
cos = (b / np.linalg.norm(b, axis=1)[:, None]) @ (a / np.linalg.norm(a, axis=1)[:, None]).T
ids = emb["doc_ids"].tolist()
reference = {q: {ids[j]: float(cos[i, j]) for j in np.argsort(-cos[i], kind="stable")[:100]} for i, q in enumerate(asked)}


def judge(name, result):
    measured = pytrec_eval.RelevanceEvaluator(qrels, {"ndcg_cut_10", "recall_100", "map"}).evaluate(result)
    means = {m: np.mean([x[m] for x in measured.values()]) for m in ("ndcg_cut_10", "recall_100", "map")}
    print(f"{name:32}" + "  ".join(f"{m} {v:.4f}" for m, v in means.items()))


for name, line in (
    ("words", lambda q: f"{q}\t{texts[q]}"),
    ("vectors", lambda q: f"{q}\t\t{json.dumps(asked[q])}"),
    ("both", lambda q: f"{q}\t{texts[q]}\t{json.dumps(asked[q])}"),
):
    path = os.path.join(work, "hybrid.tsv")
    with open(path, "w", encoding="utf-8") as f:
        f.writelines(line(q) + "\n" for q in asked)
    p = run("run", db, path, "-n", "100", "--plain")
    result = {}
    for x in p.stdout.splitlines():
        q, _, key, _, score, _ = x.split()
        result.setdefault(q, {})[key] = float(score)
    judge(name, result)
    print(" " * 32 + p.stderr.strip())
judge("numpy's cosine", reference)
